import Foundation
import Observation
import ReaderAIKit
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(Translation)
import Translation
#endif

/// What a reader hands the translation sheet: which book, and its paragraphs at the reading position.
struct BookTranslationSource {
    let bookID: UUID
    /// Secret vault books never write translations or glossaries to disk.
    let isSecretVault: Bool
    let title: String
    /// Paragraphs from the reading position on, about `maxCharacters` long in total.
    let load: @MainActor (_ maxCharacters: Int) async -> [String]
}

/// The translation engine this device can use, best first.
enum BookTranslationEngine: Equatable, Sendable {
    /// iOS 26+ on-device language model with `[n]` batches and the book glossary.
    case foundationModels
    /// iOS 18+ Apple Translation (downloaded language packs).
    case appleTranslation
    case unavailable

    static var preferred: BookTranslationEngine {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), FoundationModelsTranslator.isAvailable { return .foundationModels }
        #endif
        return fallback
    }

    /// Apple Translation when the system has it.
    static var fallback: BookTranslationEngine {
        #if canImport(Translation)
        if #available(iOS 18.0, *) { return .appleTranslation }
        #endif
        return .unavailable
    }

    var engineID: TranslationEngineID? {
        switch self {
        case .foundationModels: return .foundationModels
        case .appleTranslation: return .appleTranslation
        case .unavailable: return nil
        }
    }

    var title: String {
        switch self {
        case .foundationModels: return String(localized: "온디바이스 AI 번역")
        case .appleTranslation: return String(localized: "Apple 번역")
        case .unavailable: return String(localized: "번역 불가")
        }
    }

    var detail: String {
        switch self {
        case .foundationModels: return String(localized: "기기 안의 Apple Intelligence 모델로 문단을 묶어 번역하고, 용어집의 이름·지명을 지켜요.")
        case .appleTranslation: return String(localized: "Apple 번역으로 번역해요. 처음에는 언어 자료를 내려받으라는 안내가 나올 수 있어요. 용어집은 온디바이스 AI 번역에서만 쓰여요.")
        case .unavailable: return String(localized: "책 번역은 iOS 18 이상에서 쓸 수 있어요.")
        }
    }
}

/// Everything one translation run uses, fixed when it starts, so its prompts and cache keys
/// agree even when the glossary or target language changes meanwhile.
struct TranslationRunContext: Sendable {
    let generation: Int
    let engine: BookTranslationEngine
    let targetLanguage: String
    let glossary: TranslationGlossary
    let bookID: UUID
    let persistent: Bool

    func with(engine: BookTranslationEngine) -> TranslationRunContext {
        TranslationRunContext(
            generation: generation, engine: engine, targetLanguage: targetLanguage, glossary: glossary,
            bookID: bookID, persistent: persistent
        )
    }

    /// The glossary only shapes language-model output.
    func cacheKey(for text: String) -> String? {
        guard let engineID = engine.engineID else { return nil }
        return TranslationCacheKey.make(
            text: text, targetLanguage: targetLanguage, engine: engineID,
            glossaryFingerprint: engine == .foundationModels ? glossary.fingerprint : ""
        )
    }
}

struct AppleTranslationRequest: Sendable {
    let id = UUID()
    let targetLanguage: String
}

/// Apple Translation work handed to the `.translationTask` closure: plain values only, so the
/// `TranslationSession` never leaves that closure.
struct AppleTranslationJob: Sendable {
    struct Item: Sendable {
        let index: Int
        let text: String
    }

    let requestID: UUID
    let context: TranslationRunContext
    let chunks: [[Item]]
}

/// Translates the paragraphs around the reading position of one book. Results are cached per
/// paragraph (keyed by `ReaderAIKit` hashes); vault books keep them in memory only.
@MainActor
@Observable
final class BookTranslationService {
    enum Phase: Equatable {
        case idle, loading, translating, finished
        case failed(String)
    }

    /// Characters of source text loaded per run.
    static let sourceBudget = 6_000
    /// One language-model request: the on-device context also holds instructions and output.
    private static let batchCharacters = 900
    private static let batchSegments = 20
    private static let appleChunk = 16

    let source: BookTranslationSource
    private(set) var engine: BookTranslationEngine
    private(set) var phase: Phase = .idle
    private(set) var paragraphs: [String] = []
    private(set) var translations: [Int: String] = [:]
    private(set) var failedParagraphs: Set<Int> = []
    private(set) var appleRequest: AppleTranslationRequest?
    private(set) var targetLanguage: String
    private var savedGlossary: TranslationGlossary
    var glossary: TranslationGlossary {
        get { savedGlossary }
        set {
            guard hasCurrentAccess, savedGlossary != newValue else { return }
            savedGlossary = newValue
            BookGlossaryStore.save(newValue, bookID: source.bookID, persistent: !source.isSecretVault)
        }
    }

    private static let privateSessions = NSHashTable<BookTranslationService>.weakObjects()
    private static var vaultAuthorization: VaultAuthorization?
    @ObservationIgnored private let privateAuthorization: VaultAuthorization?
    @ObservationIgnored private var privateSessionRevoked = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var appleJob: AppleTranslationJob?
    /// Bumped by every start and cancel; work of an older run is dropped after each suspension.
    @ObservationIgnored private var generation = 0

    init(source: BookTranslationSource) {
        self.source = source
        engine = .preferred
        targetLanguage = AIPreferencesStore.shared.value.translationTargetLanguage
        let authorization = source.isSecretVault ? Self.vaultAuthorization : nil
        privateAuthorization = authorization
        if !source.isSecretVault || (authorization.flatMap { try? $0.check() }) != nil {
            savedGlossary = BookGlossaryStore.load(bookID: source.bookID, persistent: !source.isSecretVault)
        } else {
            savedGlossary = TranslationGlossary()
        }
        if source.isSecretVault { Self.privateSessions.add(self) }
    }

    static func useVaultAuthorization(_ authorization: VaultAuthorization?) {
        vaultAuthorization = authorization
    }

    static func clearPrivateSessions(bookIDs: Set<UUID>? = nil) {
        for session in privateSessions.allObjects where bookIDs?.contains(session.source.bookID) ?? true {
            session.privateSessionRevoked = true
            session.cancel()
            session.phase = .idle
            session.paragraphs.removeAll()
            session.translations.removeAll()
            session.failedParagraphs.removeAll()
            session.savedGlossary = TranslationGlossary()
        }
    }

    private var hasCurrentAccess: Bool {
        if source.isSecretVault {
            guard !privateSessionRevoked, let privateAuthorization else { return false }
            return (try? privateAuthorization.check()) != nil
        }
        return AIPersistenceGuard.allowsDisk(for: source.bookID)
    }

    var isRunning: Bool { phase == .loading || phase == .translating }
    var translatableCount: Int { paragraphs.indices.filter { !Self.isBlank(paragraphs[$0]) }.count }
    var completedCount: Int { translations.count + failedParagraphs.count }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy { $0.isWhitespace || $0.isNewline }
    }

    /// Loads the paragraphs at the reading position and translates what the cache lacks.
    func start() {
        cancel()
        guard hasCurrentAccess else { return }
        engine = .preferred
        targetLanguage = AIPreferencesStore.shared.value.translationTargetLanguage
        guard engine != .unavailable else {
            phase = .failed(BookTranslationEngine.unavailable.detail)
            return
        }
        let context = TranslationRunContext(
            generation: generation, engine: engine, targetLanguage: targetLanguage, glossary: glossary,
            bookID: source.bookID, persistent: !source.isSecretVault
        )
        phase = .loading
        paragraphs = []
        translations = [:]
        failedParagraphs = []
        task = Task { [weak self] in
            guard let self else { return }
            let loaded = await source.load(Self.sourceBudget)
            guard isCurrent(context) else { return }
            paragraphs = loaded
            guard translatableCount > 0 else {
                phase = .failed(String(localized: "번역할 글이 없어요. 글이 있는 곳으로 이동한 뒤 다시 시도해 주세요."))
                return
            }
            phase = .translating
            guard await applyCache(context) else { return }
            await translateRemaining(context)
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        appleJob = nil
        appleRequest = nil
        if isRunning { phase = .idle }
    }

    private func isCurrent(_ context: TranslationRunContext) -> Bool {
        context.generation == generation && !Task.isCancelled && hasCurrentAccess
    }

    func setTargetLanguage(_ code: String) {
        guard code != targetLanguage else { return }
        AIPreferencesStore.shared.value.translationTargetLanguage = code
        if phase != .idle { start() } else { targetLanguage = code }
    }

    private var pendingParagraphs: [Int] {
        paragraphs.indices.filter { !Self.isBlank(paragraphs[$0]) && translations[$0] == nil && !failedParagraphs.contains($0) }
    }

    /// Fills pending paragraphs from the cache; false when the run ended while waiting.
    private func applyCache(_ context: TranslationRunContext) async -> Bool {
        var keys: [Int: String] = [:]
        for index in pendingParagraphs { keys[index] = context.cacheKey(for: paragraphs[index]) }
        // Repeated paragraphs share a key; the lookup answers each of them.
        let lookup = TranslationCacheLookup(keysByIndex: keys)
        let found: [String: String]
        if context.persistent {
            found = await BookTranslationCache.shared.lookup(lookup.keys, bookID: context.bookID)
        } else {
            found = BookTranslationCache.lookupPrivate(lookup.keys, bookID: context.bookID)
        }
        guard isCurrent(context) else { return false }
        translations.merge(lookup.translations(from: found)) { current, _ in current }
        return true
    }

    private func store(_ results: [Int: String], context: TranslationRunContext) {
        var items: [String: String] = [:]
        for (index, text) in results {
            if let key = context.cacheKey(for: paragraphs[index]) { items[key] = text }
        }
        guard !items.isEmpty else { return }
        if context.persistent {
            Task { await BookTranslationCache.shared.store(items, bookID: context.bookID) }
        } else {
            BookTranslationCache.storePrivate(items, bookID: context.bookID)
        }
    }

    private func translateRemaining(_ context: TranslationRunContext) async {
        guard !pendingParagraphs.isEmpty else {
            phase = .finished
            return
        }
        switch context.engine {
        case .foundationModels:
            await translateWithLanguageModel(context)
        case .appleTranslation:
            requestAppleTranslation(context)
        case .unavailable:
            phase = .failed(BookTranslationEngine.unavailable.detail)
        }
    }

    private func requestAppleTranslation(_ context: TranslationRunContext) {
        let items = pendingParagraphs.map { AppleTranslationJob.Item(index: $0, text: paragraphs[$0]) }
        let chunks = stride(from: 0, to: items.count, by: Self.appleChunk).map {
            Array(items[$0..<min($0 + Self.appleChunk, items.count)])
        }
        let request = AppleTranslationRequest(targetLanguage: context.targetLanguage)
        appleJob = AppleTranslationJob(requestID: request.id, context: context, chunks: chunks)
        appleRequest = request
    }

    private func finishIfDone() {
        if pendingParagraphs.isEmpty, phase == .translating { phase = .finished }
    }

    // MARK: Foundation Models

    private func translateWithLanguageModel(_ context: TranslationRunContext) async {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let pending = Set(pendingParagraphs)
            let segments = TranslationBatcher.segments(
                fromParagraphs: paragraphs.indices.map { pending.contains($0) ? paragraphs[$0] : "" },
                maxCharacters: Self.batchCharacters
            )
            let batches = TranslationBatcher.batches(for: segments, maxCharacters: Self.batchCharacters, maxSegments: Self.batchSegments)
            let partsPerParagraph = Dictionary(grouping: segments, by: \.paragraph).mapValues(\.count)
            let language = AITranslationLanguage.named(context.targetLanguage).englishName
            let executor = TranslationBatchExecutor()
            var parts: [TranslationSegment.ID: String] = [:]
            for batch in batches {
                let block = context.glossary.promptBlock(for: batch.markedText)
                let instructions = TranslationPrompt.instructions(targetLanguage: language, glossaryBlock: block)
                do {
                    let result = try await executor.run(batch) { batch in
                        try await FoundationModelsTranslator.translate(batch, instructions: instructions)
                    }
                    guard isCurrent(context) else { return }
                    parts.merge(result.translations) { $1 }
                    var finished: [Int: String] = [:]
                    for (paragraph, text) in TranslationBatcher.paragraphs(from: parts)
                    where translations[paragraph] == nil && parts.keys.filter({ $0.paragraph == paragraph }).count == partsPerParagraph[paragraph] {
                        finished[paragraph] = text
                    }
                    translations.merge(finished) { $1 }
                    failedParagraphs.formUnion(result.failed.map(\.paragraph))
                    store(finished, context: context)
                } catch is TranslationAbort {
                    // The model cannot handle this language or is not ready: Apple Translation takes over.
                    guard isCurrent(context) else { return }
                    let fallback = context.with(engine: .fallback)
                    engine = fallback.engine
                    guard fallback.engine == .appleTranslation else {
                        phase = .failed(String(localized: "이 언어는 온디바이스 AI로 번역할 수 없어요."))
                        return
                    }
                    guard await applyCache(fallback) else { return }
                    await translateRemaining(fallback)
                    return
                } catch {
                    return
                }
            }
            finishIfDone()
            return
        }
        #endif
        phase = .failed(BookTranslationEngine.unavailable.detail)
    }

    // MARK: Apple Translation (driven by the `.translationTask` closure)

    /// The job of `requestID`, handed out once. A session started for another request (or one
    /// already cancelled) gets nothing and leaves the job for its own session.
    func takeAppleTranslationJob(requestID: UUID) -> AppleTranslationJob? {
        guard let job = appleJob, job.requestID == requestID, isCurrent(job.context) else { return nil }
        appleJob = nil
        return job
    }

    /// One translated chunk; false when its run is over and the closure should stop.
    func receiveAppleTranslations(_ results: [Int: String], for chunk: [Int], context: TranslationRunContext) -> Bool {
        guard isCurrent(context) else { return false }
        translations.merge(results) { $1 }
        failedParagraphs.formUnion(Set(chunk).subtracting(results.keys))
        store(results, context: context)
        return true
    }

    func appleTranslationFailed(_ context: TranslationRunContext) {
        guard isCurrent(context) else { return }
        phase = .failed(String(localized: "Apple 번역을 쓸 수 없어요. 언어 자료를 내려받았는지, 원문과 번역 언어가 다른지 확인해 주세요."))
    }

    func appleTranslationFinished(_ context: TranslationRunContext) {
        guard isCurrent(context) else { return }
        finishIfDone()
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
enum FoundationModelsTranslator {
    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    /// A fresh session per request, so earlier batches never fill the context window.
    static func translate(_ batch: TranslationBatch, instructions: String) async throws -> String {
        let session = LanguageModelSession(instructions: instructions)
        do {
            let response = try await session.respond(to: TranslationPrompt.prompt(for: batch), options: GenerationOptions(temperature: 0.2))
            return response.content
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .unsupportedLanguageOrLocale, .assetsUnavailable:
                throw TranslationAbort(String(describing: error))
            default:
                throw error
            }
        }
    }
}
#endif

/// Which memory store a book's AI data lives in. Vault (private) data never shares a store with
/// library (public) data, so leaving the vault cannot carry vault-era results to disk.
struct AIBookSlot: Hashable, Sendable {
    let bookID: UUID
    let persistent: Bool

    private init(exact bookID: UUID, persistent: Bool) {
        self.bookID = bookID
        self.persistent = persistent
    }

    /// Public only when the caller allows disk and the book is not in (or entering) the vault.
    static func resolved(bookID: UUID, persistent: Bool) -> AIBookSlot {
        AIBookSlot(exact: bookID, persistent: persistent && AIPersistenceGuard.allowsDisk(for: bookID))
    }

    static func library(_ bookID: UUID) -> AIBookSlot { AIBookSlot(exact: bookID, persistent: true) }
    static func vault(_ bookID: UUID) -> AIBookSlot { AIBookSlot(exact: bookID, persistent: false) }
}

/// Per-paragraph translation cache: one versioned JSON file per library book under Caches,
/// memory only for secret vault books.
actor BookTranslationCache {
    static let shared = BookTranslationCache()

    // Private runs never enqueue plaintext on the disk actor. Lock can revoke those runs and
    // clear the private cache synchronously on the main actor, where deliveries are applied.
    @MainActor private static var privateFiles: [UUID: TranslationCacheFile] = [:]
    private var files: [UUID: TranslationCacheFile] = [:]

    @MainActor static func removeAllPrivate() {
        privateFiles.removeAll()
    }

    @MainActor static func removePrivate(bookIDs: Set<UUID>) {
        for id in bookIDs { privateFiles[id] = nil }
    }

    @MainActor static func lookupPrivate(_ keys: [String], bookID: UUID) -> [String: String] {
        guard let file = privateFiles[bookID] else { return [:] }
        return translations(for: keys, in: file)
    }

    @MainActor static func storePrivate(_ items: [String: String], bookID: UUID) {
        privateFiles[bookID] = applying(items, to: privateFiles[bookID] ?? TranslationCacheFile())
    }

    func lookup(_ keys: [String], bookID: UUID) -> [String: String] {
        guard AIPersistenceGuard.allowsDisk(for: bookID) else { return [:] }
        return Self.translations(for: keys, in: loaded(bookID))
    }

    private static func translations(for keys: [String], in file: TranslationCacheFile) -> [String: String] {
        var found: [String: String] = [:]
        for key in keys { if let text = file.translation(for: key) { found[key] = text } }
        return found
    }

    func store(_ items: [String: String], bookID: UUID) {
        guard AIPersistenceGuard.allowsDisk(for: bookID) else { return }
        let file = Self.applying(items, to: loaded(bookID))
        files[bookID] = file
        guard let url = Self.fileURL(bookID), let data = try? file.encoded() else { return }
        AIPersistenceGuard.write(data, to: url, book: bookID)
    }

    private static func applying(_ items: [String: String], to original: TranslationCacheFile) -> TranslationCacheFile {
        var file = original
        let now = Date()
        for (key, text) in items { file.store(text, for: key, at: now) }
        file.prune()
        return file
    }

    func clear() async throws {
        await Self.removeAllPrivate()
        files.removeAll()
        guard let directory = Self.cacheURL() else { throw CocoaError(.fileReadUnknown) }
        try AIPersistenceGuard.removeIfPresent(directory)
    }

    /// Books entering the vault: their library translations leave memory and disk.
    func removePublic(bookIDs: Set<UUID>) throws {
        guard let directory = Self.cacheURL() else { throw CocoaError(.fileReadUnknown) }
        for id in bookIDs {
            files[id] = nil
            try AIPersistenceGuard.removeIfPresent(Self.fileURL(id, in: directory))
        }
    }

    private func loaded(_ bookID: UUID) -> TranslationCacheFile {
        if let file = files[bookID] { return file }
        var file = TranslationCacheFile()
        if let url = Self.fileURL(bookID), (try? CacheDiskPath.exists(url, as: .regularFile)) == true,
           let data = try? Data(contentsOf: url) {
            file = TranslationCacheFile.decode(data)
        }
        files[bookID] = file
        return file
    }

    nonisolated static func directory() -> URL? {
        guard let directory = cacheURL(), (try? CacheDiskPath.createDirectory(directory)) != nil else { return nil }
        return directory
    }

    private nonisolated static func cacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BookTranslations", isDirectory: true)
    }

    private static func fileURL(_ bookID: UUID) -> URL? {
        directory().map { fileURL(bookID, in: $0) }
    }

    private static func fileURL(_ bookID: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(TranslationCacheKey.bookFileName(bookID: bookID.uuidString))
    }

    nonisolated static func usage() -> Int64 {
        cacheURL().map(OnDemandMLModelStore.directorySize) ?? 0
    }
}

/// Per-book glossaries under `Application Support/AI/Glossaries`; vault books keep theirs in
/// memory for the session only.
@MainActor
enum BookGlossaryStore {
    private static var memory: [AIBookSlot: TranslationGlossary] = [:]

    static func load(bookID: UUID, persistent: Bool) -> TranslationGlossary {
        guard !persistent || AIPersistenceGuard.allowsDisk(for: bookID) else { return TranslationGlossary() }
        return load(bookID: bookID, slot: persistent ? .library(bookID) : .vault(bookID))
    }

    private static func load(bookID: UUID, slot: AIBookSlot) -> TranslationGlossary {
        if let glossary = memory[slot] { return glossary }
        guard slot.persistent, let url = fileURL(bookID),
              (try? CacheDiskPath.exists(url, as: .regularFile)) == true, let data = try? Data(contentsOf: url),
              let glossary = try? JSONDecoder().decode(TranslationGlossary.self, from: data) else { return TranslationGlossary() }
        memory[slot] = glossary
        return glossary
    }

    static func save(_ glossary: TranslationGlossary, bookID: UUID, persistent: Bool) {
        guard !persistent || AIPersistenceGuard.allowsDisk(for: bookID) else { return }
        let slot: AIBookSlot = persistent ? .library(bookID) : .vault(bookID)
        memory[slot] = glossary
        guard slot.persistent, let url = fileURL(bookID) else { return }
        if glossary.entries.isEmpty {
            try? AIPersistenceGuard.removeIfPresent(url)
        } else if let data = try? JSONEncoder().encode(glossary) {
            AIPersistenceGuard.write(data, to: url, book: bookID)
        }
    }

    /// The library glossaries of these books (memory or disk), kept while a vault move runs.
    static func publicGlossaries(bookIDs: Set<UUID>) -> [UUID: TranslationGlossary] {
        var glossaries: [UUID: TranslationGlossary] = [:]
        for id in bookIDs {
            let glossary = load(bookID: id, slot: .library(id))
            if !glossary.entries.isEmpty { glossaries[id] = glossary }
        }
        return glossaries
    }

    /// Books entering the vault: the library glossary leaves memory and disk.
    static func removePublic(bookIDs: Set<UUID>) throws {
        guard let directory = directoryURL() else { throw CocoaError(.fileReadUnknown) }
        for id in bookIDs {
            memory[.library(id)] = nil
            try AIPersistenceGuard.removeIfPresent(fileURL(id, in: directory))
        }
    }

    /// Books leaving the vault: the session-only vault glossary is dropped, never written.
    static func removePrivate(bookIDs: Set<UUID>) {
        for id in bookIDs { memory[.vault(id)] = nil }
    }

    static func removeAllPrivate() {
        memory = memory.filter { $0.key.persistent }
    }

    private static func fileURL(_ bookID: UUID) -> URL? {
        guard let directory = directoryURL(), (try? CacheDiskPath.createDirectory(directory)) != nil else { return nil }
        return fileURL(bookID, in: directory)
    }

    private static func directoryURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AI", isDirectory: true)
            .appendingPathComponent("Glossaries", isDirectory: true)
    }

    private static func fileURL(_ bookID: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(AIHash.key(["glossary.v1", bookID.uuidString]) + ".json")
    }
}
