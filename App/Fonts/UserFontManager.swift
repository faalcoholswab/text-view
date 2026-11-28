import CoreText
import Foundation
import Observation
import OSLog
import ReaderCore

/// The reader-facing registry. Core Text registration, file I/O and manifest writes are serialized
/// off the main actor; only the resulting value snapshot is published to the UI.
@MainActor
@Observable
final class UserFontManager {
    static let shared = UserFontManager()

    private let storage = UserFontStorage()
    @ObservationIgnored private var startup: Task<Void, Never>?
    private var catalog = UserFontCatalog()
    private(set) var isReady = false
    private(set) var isChanging = false
    private var didReplayPendingRemovals = false

    private init() {}

    var records: [UserFontRecord] { catalog.records }

    func registerSavedFonts(clearingIn settings: ViewerSettingsStore? = nil) async {
        if !isReady {
            if startup == nil {
                startup = Task(priority: .utility) {
                    catalog = await storage.load()
                    isReady = true
                    startup = nil
                }
            }
            await startup?.value
        }
        if let settings, !didReplayPendingRemovals {
            didReplayPendingRemovals = true
            await replayPendingRemovals(in: settings)
        }
    }

    func registeredRecord(for name: String) -> UserFontRecord? {
        catalog.faces[name]
    }

    func registeredFile(named fileName: String) -> RegisteredUserFontFile? {
        catalog.files[fileName]
    }

    /// Do not resolve a failed or retired import through a different font with the same name.
    func blocksSystemLookup(for name: String) -> Bool {
        catalog.unavailableNames.contains(name)
    }

    func importFont(from url: URL) async throws {
        guard !isChanging else { throw UserFontImportError.busy }
        isChanging = true
        defer { isChanging = false }
        await registerSavedFonts()
        catalog = try await storage.importFont(from: url)
    }

    func remove(_ record: UserFontRecord, from settings: ViewerSettingsStore) async throws {
        guard !isChanging else { throw UserFontImportError.busy }
        isChanging = true
        defer { isChanging = false }
        await registerSavedFonts()
        let outcome = await storage.remove(record.id)
        catalog = outcome.catalog
        if let names = outcome.removedNames {
            if settings.clearRemovedFonts(names) {
                await storage.completeRemoval(id: record.id)
            }
        }
        if let error = outcome.error { throw error }
    }

    private func replayPendingRemovals(in settings: ViewerSettingsStore) async {
        let pending = await storage.pendingRemovalNames()
        guard !pending.isEmpty else { return }
        var names = Set<String>()
        for entry in pending { names.formUnion(entry.postScriptNames) }
        if settings.clearRemovedFonts(names) {
            await storage.completePendingRemovals(ids: Set(pending.map(\.id)))
        }
    }
}

/// A tree-independent allowlist entry. The EPUB handler never builds a disk path from its request.
struct RegisteredUserFontFile: Sendable {
    let url: URL
    let record: UserFontRecord

    func read() throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize == record.sizeBytes else { throw UserFontImportError.unreadable }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let data = try input.read(upToCount: record.sizeBytes + 1) ?? Data()
        guard data.count == record.sizeBytes,
              try UserFontMetadata.validate(data: data, fileName: record.fileName) == record.format
        else { throw UserFontImportError.unreadable }
        return data
    }
}

enum UserFontImportError: LocalizedError {
    case busy, unreadable, invalidFace, registrationFailed, removalFailed
    case duplicate(String), nameCollision(String)

    var errorDescription: String? {
        switch self {
        case .busy: return String(localized: "다른 글꼴 작업이 끝난 뒤 다시 시도해 주세요.")
        case .unreadable: return String(localized: "글꼴 파일을 읽을 수 없어요. 파일 앱에서 다시 선택해 주세요.")
        case .invalidFace: return String(localized: "이 파일에서 사용할 수 있는 글꼴을 찾지 못했어요.")
        case .registrationFailed: return String(localized: "이 글꼴을 등록할 수 없어요. 다른 글꼴 파일로 시도해 주세요.")
        case .removalFailed: return String(localized: "글꼴을 삭제하지 못했어요. 앱을 다시 열고 시도해 주세요.")
        case .duplicate(let name): return String(localized: "‘\(name)’ 글꼴은 이미 가져왔어요.")
        case .nameCollision(let name):
            return String(localized: "이미 사용 중인 글꼴 이름(\(name))과 겹쳐요. 다른 글꼴을 선택해 주세요.")
        }
    }
}

private struct PendingFontRemoval: Codable, Sendable {
    let id: UUID
    let postScriptNames: [String]
}

private struct UserFontCatalog: Sendable {
    var records: [UserFontRecord] = []
    var faces: [String: UserFontRecord] = [:]
    var files: [String: RegisteredUserFontFile] = [:]
    var unavailableNames: Set<String> = []
}

private actor UserFontStorage {
    private static let key = "textview.user-fonts.v1"
    private static let pendingRemovalsKey = "textview.user-fonts.pending-removals.v1"
    private static let logger = Logger(subsystem: "com.local.textview", category: "UserFonts")
    private var records: [UserFontRecord] = []
    private var registered: [String: RegisteredUserFontFile] = [:]
    /// On an in-use unregister failure, Core Text can retain the face until the process exits.
    private var retiredNames: Set<String> = []
    private var pendingRemovals: [PendingFontRemoval] = []

    struct RemovalOutcome: Sendable {
        let catalog: UserFontCatalog
        let removedNames: Set<String>?
        let error: Error?
    }

    func load() -> UserFontCatalog {
        loadPendingRemovals()
        guard let data = UserDefaults.standard.data(forKey: Self.key) else {
            removePendingFiles()
            return snapshot()
        }
        do {
            let saved = try JSONDecoder().decode([UserFontRecord].self, from: data)
            let directory = try Self.directory()
            let pendingIDs = Set(pendingRemovals.map(\.id))
            var seen = Set<UUID>()
            records = saved.filter {
                $0.fileName == Self.fileName(id: $0.id, format: $0.format) && seen.insert($0.id).inserted
            }
            if pendingIDs.contains(where: { id in records.contains(where: { $0.id == id }) }) {
                let cleaned = records.filter { !pendingIDs.contains($0.id) }
                if let encoded = try? JSONEncoder().encode(cleaned) {
                    UserDefaults.standard.set(encoded, forKey: Self.key)
                    records = cleaned
                }
            }
            for record in records {
                let url = directory.appendingPathComponent(record.fileName)
                do {
                    let inspected = try Self.inspect(url, fileName: record.fileName)
                    guard inspected.size == record.sizeBytes, inspected.format == record.format,
                          Set(try Self.descriptions(at: url).names) == Set(record.postScriptNames)
                    else { throw UserFontImportError.invalidFace }
                    try Self.register(at: url, names: record.postScriptNames)
                    registered[record.fileName] = RegisteredUserFontFile(url: url, record: record)
                } catch {
                    Self.logger.warning("An imported font could not be restored: \(record.id.uuidString, privacy: .public)")
                }
            }
            removePendingFiles(in: directory)
        } catch {
            removePendingFiles()
            Self.logger.error("The saved font catalog could not be loaded: \(String(describing: error), privacy: .private)")
        }
        return snapshot()
    }

    private func removePendingFiles(in directory: URL? = nil) {
        guard !pendingRemovals.isEmpty else { return }
        guard let target = directory ?? (try? Self.directory()) else { return }
        for entry in pendingRemovals {
            for format in UserFontFormat.allCases {
                try? FileManager.default.removeItem(at: target.appendingPathComponent(Self.fileName(id: entry.id, format: format)))
            }
        }
    }

    func importFont(from source: URL) throws -> UserFontCatalog {
        let directory = try Self.directory()
        let id = UUID()
        let (url, format, size) = try Self.copy(source, to: directory, id: id)
        var keepFile = false
        defer { if !keepFile { try? FileManager.default.removeItem(at: url) } }

        let faces = try Self.descriptions(at: url)
        let names = Set(faces.names)
        for record in records where !names.isDisjoint(with: record.postScriptNames) {
            let existing = directory.appendingPathComponent(record.fileName)
            if record.sizeBytes == size && FileManager.default.contentsEqual(atPath: existing.path, andPath: url.path) {
                throw UserFontImportError.duplicate(record.displayName)
            }
            throw UserFontImportError.nameCollision(record.postScriptNames.first(where: names.contains) ?? faces.family)
        }

        let record = UserFontRecord(
            id: id, displayName: faces.family, fileName: url.lastPathComponent,
            postScriptNames: faces.names, format: format, sizeBytes: size
        )
        let updated = records + [record]
        let manifest = try JSONEncoder().encode(updated)
        try Self.register(at: url, names: faces.names)
        UserDefaults.standard.set(manifest, forKey: Self.key)
        records = updated
        registered[record.fileName] = RegisteredUserFontFile(url: url, record: record)
        keepFile = true
        return snapshot()
    }

    func remove(_ id: UUID) -> RemovalOutcome {
        guard let record = records.first(where: { $0.id == id }) else {
            return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: nil)
        }
        let url: URL
        let updated = records.filter { $0.id != id }
        do {
            url = try Self.directory().appendingPathComponent(record.fileName)
        } catch {
            return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: error)
        }
        let entry = PendingFontRemoval(id: record.id, postScriptNames: record.postScriptNames)
        guard appendPendingRemoval(entry) else {
            return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: UserFontImportError.removalFailed)
        }
        let manifest: Data
        do {
            manifest = try JSONEncoder().encode(updated)
        } catch {
            dropPendingRemovals(ids: [entry.id])
            return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: error)
        }
        let wasRegistered = registered[record.fileName] != nil
        var inUse = false
        if wasRegistered {
            var error: Unmanaged<CFError>?
            if !CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &error) {
                guard let failure = error?.takeRetainedValue() else {
                    dropPendingRemovals(ids: [entry.id])
                    return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: UserFontImportError.removalFailed)
                }
                let code = CFErrorGetCode(failure)
                inUse = code == CTFontManagerError.inUse.rawValue
                guard inUse || code == CTFontManagerError.notRegistered.rawValue else {
                    dropPendingRemovals(ids: [entry.id])
                    return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: UserFontImportError.removalFailed)
                }
            }
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A missing file still has a removable catalog entry.
        } catch {
            // If re-registration fails on a rollback, the face is unavailable and can't stay live.
            if wasRegistered, !inUse,
               !CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) {
                registered[record.fileName] = nil
                Self.logger.warning("Failed to roll back font registration after delete failure: \(record.id.uuidString, privacy: .public)")
            }
            dropPendingRemovals(ids: [entry.id])
            return RemovalOutcome(catalog: snapshot(), removedNames: nil, error: UserFontImportError.removalFailed)
        }
        if inUse { retiredNames.formUnion(record.postScriptNames) }
        UserDefaults.standard.set(manifest, forKey: Self.key)
        registered[record.fileName] = nil
        records = updated
        return RemovalOutcome(catalog: snapshot(), removedNames: Set(record.postScriptNames), error: nil)
    }

    func pendingRemovalNames() -> [PendingFontRemoval] {
        pendingRemovals
    }

    func completeRemoval(id: UUID) {
        dropPendingRemovals(ids: [id])
    }

    func completePendingRemovals(ids: Set<UUID>) {
        dropPendingRemovals(ids: ids)
    }

    private func loadPendingRemovals() {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingRemovalsKey),
              let saved = try? JSONDecoder().decode([PendingFontRemoval].self, from: data) else { return }
        var seen = Set<UUID>()
        pendingRemovals = saved.filter { seen.insert($0.id).inserted }
    }

    private func appendPendingRemoval(_ entry: PendingFontRemoval) -> Bool {
        let updated = pendingRemovals.filter { $0.id != entry.id } + [entry]
        guard let data = try? JSONEncoder().encode(updated) else { return false }
        UserDefaults.standard.set(data, forKey: Self.pendingRemovalsKey)
        pendingRemovals = updated
        return true
    }

    private func dropPendingRemovals(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let updated = pendingRemovals.filter { !ids.contains($0.id) }
        if updated.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.pendingRemovalsKey)
        } else if let data = try? JSONEncoder().encode(updated) {
            UserDefaults.standard.set(data, forKey: Self.pendingRemovalsKey)
        }
        pendingRemovals = updated
    }

    private func snapshot() -> UserFontCatalog {
        var result = UserFontCatalog(records: records, files: registered, unavailableNames: retiredNames)
        for record in records {
            if registered[record.fileName] != nil {
                for name in record.postScriptNames { result.faces[name] = record }
            } else {
                result.unavailableNames.formUnion(record.postScriptNames)
            }
        }
        return result
    }

    private static func directory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("UserFonts", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func fileName(id: UUID, format: UserFontFormat) -> String {
        "\(id.uuidString.lowercased()).\(format.rawValue)"
    }

    private static func inspect(_ url: URL, fileName: String) throws -> (format: UserFontFormat, size: Int) {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize
        else { throw UserFontImportError.unreadable }
        guard size <= UserFontMetadata.maximumSizeBytes else { throw UserFontMetadata.ValidationError.fileTooLarge }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let header = try input.read(upToCount: 4) ?? Data()
        return (try UserFontMetadata.validate(header: header, fileName: fileName, sizeBytes: size), size)
    }

    private static func copy(_ source: URL, to directory: URL, id: UUID) throws -> (URL, UserFontFormat, Int) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var outcome: Result<(URL, UserFontFormat, Int), Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) {
            coordinated in
            outcome = Result {
                let info = try inspect(coordinated, fileName: source.lastPathComponent)
                let url = directory.appendingPathComponent(fileName(id: id, format: info.format))
                do {
                    try copyBytes(from: coordinated, to: url, count: info.size)
                    let stored = try inspect(url, fileName: url.lastPathComponent)
                    guard stored.size == info.size, stored.format == info.format else { throw UserFontImportError.unreadable }
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
                return (url, info.format, info.size)
            }
        }
        if let outcome { return try outcome.get() }
        if let coordinationError { throw coordinationError }
        throw UserFontImportError.unreadable
    }

    private static func copyBytes(from source: URL, to destination: URL, count: Int) throws {
        // The coordinator protects cooperating file providers. Also bound the copy itself in case
        // another writer changes the file after preflight.
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw UserFontImportError.unreadable
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var remaining = count
        while remaining > 0 {
            guard let bytes = try input.read(upToCount: min(remaining, 256 * 1024)), !bytes.isEmpty else {
                throw UserFontImportError.unreadable
            }
            try output.write(contentsOf: bytes)
            remaining -= bytes.count
        }
        if let extra = try input.read(upToCount: 1), !extra.isEmpty { throw UserFontImportError.unreadable }
        try output.close()
    }

    private static func descriptions(at url: URL) throws -> (names: [String], family: String) {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              !descriptors.isEmpty else { throw UserFontImportError.invalidFace }
        var names: [String] = []
        var seen = Set<String>()
        var family: String?
        for descriptor in descriptors {
            guard let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String,
                  !name.isEmpty, name.utf8.count <= 256,
                  name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  name.trimmingCharacters(in: .whitespaces) == name else { throw UserFontImportError.invalidFace }
            guard seen.insert(name).inserted else { throw UserFontImportError.nameCollision(name) }
            names.append(name)
            if family == nil, let value = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
               !value.isEmpty {
                family = value
            }
        }
        guard let first = names.first else { throw UserFontImportError.invalidFace }
        return (names, family ?? first)
    }

    private static func register(at url: URL, names: [String]) throws {
        for name in names {
            let font = CTFontCreateWithName(name as CFString, 12, nil)
            if CTFontCopyPostScriptName(font) as String == name { throw UserFontImportError.nameCollision(name) }
        }
        var error: Unmanaged<CFError>?
        guard CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) else {
            // A collection can partially register; only undo faces from this new URL.
            let failure = error?.takeRetainedValue()
            _ = CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
            if let failure {
                let code = CFErrorGetCode(failure)
                if code == CTFontManagerError.duplicatedName.rawValue || code == CTFontManagerError.alreadyRegistered.rawValue {
                    throw UserFontImportError.nameCollision(names.first ?? url.lastPathComponent)
                }
            }
            throw UserFontImportError.registrationFailed
        }
    }
}
