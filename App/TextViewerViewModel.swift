import CryptoKit
import Darwin
import Foundation
import Observation
import os
import ReaderCore
import TextEngine

private let viewerChunkSize = 32 * 1024
private let exactWindowBytes: UInt64 = 64 * 1024

struct TextReaderCleanup: Sendable, Equatable {
    let options: TextDisplayTransform.Options
    let cacheSuffix: String

    init(_ cleanup: ViewerSettings.TextCleanup = .init()) {
        let rules = cleanup.replacementRules.filter { $0.isEnabled && !$0.pattern.isEmpty }.map {
            TextDisplayTransform.ReplacementRule(
                pattern: $0.pattern, replacement: $0.replacement, isRegex: $0.isRegex, caseSensitive: $0.caseSensitive
            )
        }
        options = TextDisplayTransform.Options(
            blankLineMode: .init(rawValue: cleanup.blankLineMode.rawValue) ?? .original,
            trimTrailingWhitespace: cleanup.trimTrailingWhitespace, spaceAroundDialogue: cleanup.spaceAroundDialogue,
            replacementRules: rules
        )
        if options.mutatesText {
            let settings = "\(cleanup.blankLineMode.rawValue)|\(cleanup.trimTrailingWhitespace)|\(cleanup.spaceAroundDialogue)"
            let fields = rules.map {
                "\(Data($0.pattern.utf8).base64EncodedString())|\(Data($0.replacement.utf8).base64EncodedString())"
                    + "|\($0.isRegex)|\($0.caseSensitive)"
            }
            let bytes = Data(([settings] + fields).joined(separator: "|").utf8)
            let digest = Data(SHA256.hash(data: bytes)).base64EncodedString()
            cacheSuffix = "|cleanup-v2:\(digest)"
        } else {
            cacheSuffix = ""
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.cacheSuffix == rhs.cacheSuffix }
}

private final class TextReaderSnapshot: Sendable {
    private static let directoryName = "text-snapshots"
    private static let activeLock = NSLock()
    private static var activeNames: Set<String> = []

    let url: URL
    private let fileName: String
    private let digest: OSAllocatedUnfairLock<(size: UInt64, sha256: String)?>

    func contentDigest(
        pace: (Int) async throws -> Void = { _ in try Task.checkCancellation() }
    ) async throws -> (size: UInt64, sha256: String) {
        if let cached = digest.withLock({ $0 }) { return cached }
        guard let before = try FileIdentity(of: url) else { throw TextLoadingError.readFailed }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw TextLoadingError.readFailed }
        defer { try? handle.close() }
        var hash = SHA256()
        var size: UInt64 = 0
        var blocks = 0
        try await pace(blocks)
        while let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty {
            hash.update(data: block)
            size += UInt64(block.count)
            blocks += 1
            try await pace(blocks)
        }
        guard size == before.size, try FileIdentity(of: url) == before else { throw TextLoadingError.readFailed }
        let value = (size: size, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
        digest.withLock { $0 = value }
        return value
    }

    private static var directoryURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    init(copying source: URL, isSecretVault: Bool) throws {
        let files = FileManager.default
        let directory = Self.directoryURL
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        let dirValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard dirValues.isDirectory == true, dirValues.isSymbolicLink != true else {
            throw TextLoadingError.fileUnavailable
        }
        var copy = directory.appendingPathComponent(UUID().uuidString)
        if !source.pathExtension.isEmpty {
            copy = copy.appendingPathExtension(source.pathExtension)
        }
        let name = copy.lastPathComponent
        Self.activeLock.withLock { _ = Self.activeNames.insert(name) }
        let copiedDigest: (size: UInt64, sha256: String)?
        do {
            // Vault copies need complete protection from creation; APFS clones inherit the source class.
            if !isSecretVault, try Self.clone(from: source, to: copy) {
                copiedDigest = nil
            } else {
                let protection: Data.WritingOptions = isSecretVault
                    ? .completeFileProtection : .completeFileProtectionUntilFirstUserAuthentication
                copiedDigest = try Self.copyProtected(from: source, to: copy, protection: protection)
            }
        } catch {
            try? files.removeItem(at: copy)
            Self.activeLock.withLock { _ = Self.activeNames.remove(name) }
            throw error
        }
        url = copy
        fileName = name
        digest = OSAllocatedUnfairLock(initialState: copiedDigest)
    }

    private static func clone(from source: URL, to copy: URL) throws -> Bool {
        try Task.checkCancellation()
        guard let identity = try FileIdentity(of: source) else { throw TextLoadingError.fileUnavailable }
        guard Darwin.clonefile(source.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else { return false }
        let wanted = FileProtectionType.completeUntilFirstUserAuthentication
        func protection() -> FileProtectionType? {
            (try? FileManager.default.attributesOfItem(atPath: copy.path))?[.protectionKey] as? FileProtectionType
        }
        if protection() != wanted {
            try? FileManager.default.setAttributes([.protectionKey: wanted], ofItemAtPath: copy.path)
        }
        guard protection() == wanted, (try? FileIdentity(of: copy))?.size == identity.size,
              (try? FileIdentity(of: source)) == identity else {
            try? FileManager.default.removeItem(at: copy)
            return false
        }
        return true
    }

    private static func copyProtected(
        from source: URL, to copy: URL, protection: Data.WritingOptions
    ) throws -> (size: UInt64, sha256: String) {
        try Task.checkCancellation()
        guard let identity = try FileIdentity(of: source) else { throw TextLoadingError.fileUnavailable }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try Data().write(to: copy, options: protection.union(.withoutOverwriting))
        let output = try FileHandle(forWritingTo: copy)
        defer { try? output.close() }
        var hash = SHA256()
        var written: UInt64 = 0
        while true {
            try Task.checkCancellation()
            guard let block = try input.read(upToCount: 256 * 1024), !block.isEmpty else { break }
            let count = UInt64(block.count)
            guard count <= identity.size - written else { throw TextLoadingError.readFailed }
            try output.write(contentsOf: block)
            hash.update(data: block)
            written += count
        }
        try Task.checkCancellation()
        guard written == identity.size, try FileIdentity(of: source) == identity else {
            throw TextLoadingError.readFailed
        }
        return (written, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    deinit {
        Task.detached(priority: .utility) { [url, fileName] in
            try? FileManager.default.removeItem(at: url)
            TextReaderSnapshot.activeLock.withLock { _ = TextReaderSnapshot.activeNames.remove(fileName) }
        }
    }

    static func removeLeftovers() {
        let files = FileManager.default
        let directory = directoryURL
        guard let entries = try? files.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: []
        ) else { return }
        let live = activeLock.withLock { activeNames }
        for entry in entries where !live.contains(entry.lastPathComponent) {
            try? files.removeItem(at: entry)
        }
    }
}

final class TextChunkOffsetCache: @unchecked Sendable {
    enum PrecedingBoundary: Sendable {
        case lineBreak
        case carriageReturn
        case other

        func beginsParagraph(firstUnit: UInt16) -> Bool {
            switch self {
            case .lineBreak: return true
            case .carriageReturn: return firstUnit != 0x0A
            case .other: return false
            }
        }
    }

    enum StoredOffsets: Sendable {
        case compact([UInt16])
        case wide([UInt64])

        static func make(from offsets: [UInt64], base: UInt64) -> StoredOffsets {
            if let last = offsets.last, last >= base, last - base <= UInt64(UInt16.max) {
                return .compact(offsets.map { UInt16($0 - base) })
            }
            return .wide(offsets)
        }

        func append(base: UInt64, to destination: inout [UInt64]) {
            switch self {
            case let .compact(deltas):
                destination.reserveCapacity(destination.count + deltas.count)
                for delta in deltas {
                    destination.append(base + UInt64(delta))
                }
            case let .wide(absolute):
                destination.append(contentsOf: absolute)
            }
        }

        var byteCost: Int {
            switch self {
            case let .compact(deltas): return max(1, deltas.count * MemoryLayout<UInt16>.stride)
            case let .wide(absolute): return max(1, absolute.count * MemoryLayout<UInt64>.stride)
            }
        }
    }

    private struct Key: Hashable {
        let filePath: String
        let encoding: TextEncodingKind
        let byteRange: Range<UInt64>
    }

    private struct Entry {
        var offsets: StoredOffsets?
        var precedingBoundary: PrecedingBoundary?
        var lastAccess: UInt64 = 0

        var cost: Int { offsets?.byteCost ?? 64 }
    }

    private static let countLimit = 64
    private static let costLimit = 4 * 1_024 * 1_024
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var totalCost = 0
    private var accessSequence: UInt64 = 0

    func offsets(for fileURL: URL, chunk: TextChunk) -> StoredOffsets? {
        entry(for: Self.key(for: fileURL, chunk: chunk))?.offsets
    }

    func store(offsets: StoredOffsets, for fileURL: URL, chunk: TextChunk) {
        updateEntry(for: Self.key(for: fileURL, chunk: chunk)) { $0.offsets = offsets }
    }

    func precedingBoundary(for fileURL: URL, chunk: TextChunk) -> PrecedingBoundary? {
        entry(for: Self.key(for: fileURL, chunk: chunk))?.precedingBoundary
    }

    func store(precedingBoundary: PrecedingBoundary, for fileURL: URL, chunk: TextChunk) {
        updateEntry(for: Self.key(for: fileURL, chunk: chunk)) { $0.precedingBoundary = precedingBoundary }
    }

    private func entry(for key: Key) -> Entry? {
        lock.withLock {
            guard var entry = entries[key] else { return nil }
            accessSequence &+= 1
            entry.lastAccess = accessSequence
            entries[key] = entry
            return entry
        }
    }

    private func updateEntry(for key: Key, _ update: (inout Entry) -> Void) {
        lock.withLock {
            let previous = entries.removeValue(forKey: key)
            totalCost -= previous?.cost ?? 0
            var entry = previous ?? Entry()
            update(&entry)
            guard entry.cost <= Self.costLimit else { return }
            accessSequence &+= 1
            entry.lastAccess = accessSequence
            entries[key] = entry
            totalCost += entry.cost
            while entries.count > Self.countLimit || totalCost > Self.costLimit {
                guard let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else { break }
                entries.removeValue(forKey: oldest.key)
                totalCost -= oldest.value.cost
            }
        }
    }

    func removeAll(forFile fileURL: URL) {
        let filePath = fileURL.path
        lock.withLock {
            for key in entries.keys.filter({ $0.filePath == filePath }) {
                if let entry = entries.removeValue(forKey: key) { totalCost -= entry.cost }
            }
        }
    }

    func removeAll() {
        lock.withLock {
            entries.removeAll()
            totalCost = 0
        }
    }

    private static func key(for fileURL: URL, chunk: TextChunk) -> Key {
        Key(filePath: fileURL.path, encoding: chunk.encoding, byteRange: chunk.byteRange)
    }
}

enum TextOpening: Equatable, Sendable {
    case start, end, offset(UInt64)
}

struct TextPagePosition: Equatable, Sendable {
    let index: Int
    let count: Int
    var isExact = false
}

struct TextWindowPagination: Equatable, Sendable {
    let layout: TextPageTypesetting
    let byteRange: Range<UInt64>
    let pageIndex: Int
    let pageCount: Int
    let pageStartByte: UInt64?
    let isComplete: Bool
    let isExact: Bool
    var anchorByte: UInt64? = nil
    var pagesPerScreen = 1
}

struct TextExactPages: Sendable {
    let typesetting: TextPageTypesettingKey
    let firstPageIndex: Int
    let bookPageCount: Int
    let ranges: [Range<UInt64>]

    var lastPageIndex: Int { firstPageIndex + ranges.count - 1 }
}

struct TextViewerDocument: Sendable {
    let text: String
    let leadingContinuation: NSRange?
    let leadingContext: [UInt16]
    let encoding: TextEncodingKind
    let firstByteOffset: UInt64
    let nextWindowByteOffset: UInt64
    let navigableLength: Int
    private let byteOffsets: [UInt64]
    private(set) var exactPages: TextExactPages?

    fileprivate init(
        window: TextDisplayWindow, encoding: TextEncodingKind, exactPages: TextExactPages? = nil,
        leadingContext: [UInt16] = []
    ) {
        let text = String(decoding: window.units, as: UTF16.self)
        self.text = text
        self.leadingContext = leadingContext
        self.encoding = encoding
        byteOffsets = window.offsets
        firstByteOffset = window.firstByte
        nextWindowByteOffset = window.endByte
        navigableLength = window.navigableCount
        self.exactPages = exactPages
        leadingContinuation = !text.isEmpty && !window.beginsParagraph
            ? (text as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            : nil
    }

    fileprivate static func provisionalWindow(
        chunks: [TextChunk], snapshot: TextReaderSnapshot, contentStart: UInt64, fileSize: UInt64,
        startingAt start: UInt64?, alignsStart: Bool, startingBefore limit: UInt64?, alignsEnd: Bool,
        offsetCache: TextChunkOffsetCache?
    ) throws -> TextDisplayWindow {
        var sourceHandle: FileHandle?
        defer { try? sourceHandle?.close() }
        func openSource() throws -> FileHandle {
            if let sourceHandle { return sourceHandle }
            let handle = try FileHandle(forReadingFrom: snapshot.url)
            sourceHandle = handle
            return handle
        }

        var offsets: [UInt64] = []
        var firstChunk: TextChunk?
        for chunk in chunks where !chunk.byteRange.isEmpty {
            try Task.checkCancellation()
            if firstChunk == nil { firstChunk = chunk }
            try Self.sourceOffsets(for: chunk, in: snapshot, cache: offsetCache, openSource: openSource)
                .append(base: chunk.byteRange.lowerBound, to: &offsets)
        }
        var units: [UInt16] = []
        units.reserveCapacity(offsets.count)
        for chunk in chunks { units.append(contentsOf: chunk.text.utf16) }
        guard units.count == offsets.count else { throw TextLoadingError.readFailed }
        let encoding = chunks.first?.encoding ?? .utf8
        let windowEnd = chunks.last?.byteRange.upperBound ?? contentStart
        var lower = 0
        var upper = units.count
        if let start { lower = offsets.firstIndex { $0 >= start } ?? upper }
        var beginsParagraph = true
        if lower < upper {
            let firstOffset = offsets[lower]
            if firstOffset <= contentStart {
                beginsParagraph = true
            } else if lower > 0 {
                switch units[lower - 1] {
                case 0x0A, 0x2029: beginsParagraph = true
                case 0x0D: beginsParagraph = units[lower] != 0x0A
                default: beginsParagraph = false
                }
            } else if let firstChunk, firstOffset == firstChunk.byteRange.lowerBound,
                      let cachedBoundary = offsetCache?.precedingBoundary(for: snapshot.url, chunk: firstChunk) {
                beginsParagraph = cachedBoundary.beginsParagraph(firstUnit: units[lower])
            } else {
                let source = try openSource()
                let boundary = try Self.readPrecedingBoundary(
                    at: firstOffset, encoding: encoding, source: source, contentStart: contentStart
                )
                if let firstChunk, firstOffset == firstChunk.byteRange.lowerBound {
                    offsetCache?.store(precedingBoundary: boundary, for: snapshot.url, chunk: firstChunk)
                }
                beginsParagraph = boundary.beginsParagraph(firstUnit: units[lower])
            }
            var startLimit = upper - 1
            if let limit {
                startLimit = min(startLimit, (offsets.firstIndex { $0 >= limit } ?? upper) - 1)
            }
            if alignsStart, !beginsParagraph, lower < startLimit,
               let line = Self.lineStart(in: units, breaksIn: lower..<startLimit, last: false) {
                lower = line
                beginsParagraph = true
            }
            let reach = (upper - lower) / 4
            if alignsEnd, windowEnd < fileSize, units[upper - 1] != 0x0A,
               let line = Self.lineStart(in: units, breaksIn: max(lower, upper - 1 - reach)..<(upper - 1), last: true) {
                upper = line
            }
        }
        return TextDisplayWindow(
            units: Array(units[lower..<upper]), offsets: Array(offsets[lower..<upper]), beginsParagraph: beginsParagraph,
            firstByte: lower < offsets.count ? offsets[lower] : windowEnd,
            endByte: upper < offsets.count ? offsets[upper] : windowEnd
        )
    }

    func navigates(_ offset: UInt64) -> Bool {
        offset >= firstByteOffset && offset < nextWindowByteOffset
    }

    var navigableText: String {
        navigableLength == byteOffsets.count
            ? text : (text as NSString).substring(with: NSRange(location: 0, length: navigableLength))
    }

    func sourceByte(atCursor cursor: Int) -> UInt64 {
        TextDisplayWindow.sourceByte(
            atCursor: cursor, offsets: byteOffsets, navigableCount: navigableLength, endByte: nextWindowByteOffset
        )
    }

    func byteOffset(at character: Int) -> UInt64? {
        guard !byteOffsets.isEmpty else { return nil }
        return byteOffsets[min(max(character, 0), byteOffsets.count - 1)]
    }

    func annotationBytes(for characters: NSRange) -> Range<UInt64>? {
        guard characters.location >= 0, characters.length > 0, NSMaxRange(characters) <= byteOffsets.count else {
            return nil
        }
        let start = byteOffsets[characters.location]
        let end = byteOffsets[NSMaxRange(characters)...].first(where: { $0 > start }) ?? nextWindowByteOffset
        return end > start ? start..<end : nil
    }

    func character(atOrAfter offset: UInt64) -> Int {
        min(firstUnit(atOrAfter: offset), max(byteOffsets.count - 1, 0))
    }

    func characterIndex(atOrAfter offset: UInt64) -> Int {
        firstUnit(atOrAfter: offset)
    }

    func characterRange(for sourceBytes: Range<UInt64>) -> NSRange? {
        let start = firstUnit(atOrAfter: sourceBytes.lowerBound)
        let end = firstUnit(atOrAfter: sourceBytes.upperBound)
        return start < end ? NSRange(location: start, length: end - start) : nil
    }

    private func firstUnit(atOrAfter offset: UInt64) -> Int {
        var low = 0
        var high = byteOffsets.count
        while low < high {
            let mid = low + (high - low) / 2
            if byteOffsets[mid] < offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func contains(_ offset: UInt64) -> Bool {
        guard let first = byteOffsets.first, let last = byteOffsets.last else { return false }
        return offset >= first && offset <= last
    }

    private static func lineStart(in units: [UInt16], breaksIn range: Range<Int>, last: Bool) -> Int? {
        guard !range.isEmpty else { return nil }
        func isBreak(_ index: Int) -> Bool {
            units[index] == 0x0A || (units[index] == 0x0D && index + 1 < units.count && units[index + 1] != 0x0A)
        }
        let found = last ? range.last(where: isBreak) : range.first(where: isBreak)
        return found.map { $0 + 1 }
    }

    fileprivate static func sourceOffsets(
        for chunk: TextChunk, in snapshot: TextReaderSnapshot, cache: TextChunkOffsetCache?,
        openSource: () throws -> FileHandle
    ) throws -> TextChunkOffsetCache.StoredOffsets {
        if let cached = cache?.offsets(for: snapshot.url, chunk: chunk) { return cached }
        let computed: TextChunkOffsetCache.StoredOffsets
        if let derived = deriveOffsetsInMemory(for: chunk) {
            computed = derived
        } else {
            let source = try openSource()
            try source.seek(toOffset: chunk.byteRange.lowerBound)
            let count = Int(chunk.byteRange.count)
            guard let data = try source.read(upToCount: count), data.count == count else {
                throw TextLoadingError.readFailed
            }
            let offsets = try chunk.utf16ByteOffsets(sourceBytes: Array(data))
            computed = .make(from: offsets, base: chunk.byteRange.lowerBound)
        }
        cache?.store(offsets: computed, for: snapshot.url, chunk: chunk)
        return computed
    }

    private static func deriveOffsetsInMemory(for chunk: TextChunk) -> TextChunkOffsetCache.StoredOffsets? {
        guard !chunk.text.unicodeScalars.contains("\u{FFFD}") else { return nil }
        let byteCount = chunk.byteRange.count
        let useCompact = byteCount <= UInt64(UInt16.max)
        var compact: [UInt16] = []
        var wide: [UInt64] = []
        let estimatedUnits = chunk.text.utf16.count
        if useCompact { compact.reserveCapacity(estimatedUnits) }
        else { wide.reserveCapacity(estimatedUnits) }

        var relative: UInt64 = 0
        for scalar in chunk.text.unicodeScalars {
            let utf16Width = scalar.value > 0xFFFF ? 2 : 1
            let width: UInt64
            switch chunk.encoding {
            case .utf8:
                width = UInt64(scalar.utf8.count)
            case .utf16LE, .utf16BE:
                width = UInt64(2 * utf16Width)
            case .utf32LE, .utf32BE:
                width = 4
            case .cp949:
                width = scalar.isASCII ? 1 : 2
            case .windows1252:
                width = 1
            case .shiftJIS, .eucJP, .gb18030, .big5:
                return nil
            }
            guard relative + width <= byteCount else { return nil }
            if useCompact {
                let delta = UInt16(relative)
                compact.append(delta)
                if utf16Width == 2 { compact.append(delta) }
            } else {
                let absolute = chunk.byteRange.lowerBound + relative
                wide.append(absolute)
                if utf16Width == 2 { wide.append(absolute) }
            }
            relative += width
        }
        guard relative == byteCount else { return nil }
        return useCompact ? .compact(compact) : .wide(wide)
    }

    private static func readPrecedingBoundary(
        at start: UInt64, encoding kind: TextEncodingKind, source: FileHandle, contentStart: UInt64
    ) throws -> TextChunkOffsetCache.PrecedingBoundary {
        guard start > contentStart else { return .lineBreak }
        let (width, encoding): (Int, String.Encoding)
        switch kind {
        case .utf8: (width, encoding) = (3, .utf8) // Enough lookbehind for U+2029.
        case .cp949, .shiftJIS, .eucJP, .gb18030, .big5, .windows1252:
            (width, encoding) = (1, .ascii) // CR and LF cannot be trail bytes.
        case .utf16LE: (width, encoding) = (2, .utf16LittleEndian)
        case .utf16BE: (width, encoding) = (2, .utf16BigEndian)
        case .utf32LE: (width, encoding) = (4, .utf32LittleEndian)
        case .utf32BE: (width, encoding) = (4, .utf32BigEndian)
        }
        let count = Int(min(start - contentStart, UInt64(width)))
        try source.seek(toOffset: start - UInt64(count))
        guard let previous = try source.read(upToCount: count), previous.count == count else {
            throw TextLoadingError.readFailed
        }
        let preceding = encoding == .utf8 ? String(decoding: previous, as: UTF8.self)
            : (String(data: previous, encoding: encoding) ?? "")
        switch preceding.unicodeScalars.last?.value {
        case 0x0A, 0x2029: return .lineBreak
        case 0x0D: return .carriageReturn
        default: return .other
        }
    }

}

@MainActor
@Observable
final class TextViewerViewModel {
    static let cache = TextChunkCache()
    static let offsetCache = TextChunkOffsetCache()
    private static let maxMeasuredWindowPages = 128

    nonisolated static func removeSnapshotLeftovers() {
        TextReaderSnapshot.removeLeftovers()
    }

    private(set) var selection: ReadingSelection
    private let library: LibrarySession
    private let paginationDiskLease: TextPaginationCache.ReaderLease?
    private(set) var chunks: [TextChunk] = []
    private(set) var anchors: [SourceTextAnchor] = []
    private(set) var document: TextViewerDocument?
    private(set) var visibleOffset: UInt64?
    private(set) var opening: TextOpening = .start
    private(set) var arrivalDirection = 0
    private(set) var fileSize: UInt64 = 0
    private(set) var contentStart: UInt64 = 0
    var byteOffset: UInt64 {
        access(keyPath: \.byteOffset)
        return saveLifecycle.shown
    }
    private(set) var displayID = 0
    private(set) var pagePosition: TextPagePosition?
    private(set) var isLoading = true
    private(set) var loadError: String?
    private(set) var encodingID: String?
    private(set) var detectedEncoding: TextEncodingKind?
    private(set) var usedEncodingFallback = false
    enum Contents {
        case loading, ready([TextChapter]), failed, disabled
    }
    private(set) var contents: Contents = .loading
    private(set) var slowChapterRules: [String] = []
    private(set) var isRefreshingContents = false
    var notice: String?
    let speech = TTSReaderController()
    let autoScroll = SmoothAutoScrollController()
    private(set) var spokenBytes: Range<UInt64>?
    @ObservationIgnored private var speechChunkMap: SpeechChunkMap?
    @ObservationIgnored private var speechTurnWaiter: (id: UUID, previousDisplay: Int, continuation: AsyncStream<UInt64>.Continuation)?
    @ObservationIgnored private var positionTracker = TextReadingPositionTracker()
    let search = ReaderSearchController<UInt64>()

    @ObservationIgnored private var loader: FileTextChunkLoader?
    @ObservationIgnored private var readerSnapshot: TextReaderSnapshot?
    @ObservationIgnored private var loaderEncodingID: String?
    @ObservationIgnored private var hasCurrentSnapshot = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var isSpeechWindowLoading = false
    @ObservationIgnored private var contentsTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchedBoundary: UInt64?
    private let saveWork = ReaderSaveWork()
    @ObservationIgnored private var saveLifecycle = ReaderSaveLifecycle<UInt64>(shown: 0, isOpen: false)
    private var active: Bool { saveLifecycle.isOpen }
    @ObservationIgnored private var markedOpened = false
    @ObservationIgnored private var mode: ViewerSettings.ReadingMode = .paged
    @ObservationIgnored private var lineBreakMode: ViewerSettings.Text.LineBreakMode = .original
    @ObservationIgnored private var cleanup = TextReaderCleanup()
    @ObservationIgnored private var detectsChapters = true
    @ObservationIgnored private var chapterKeywords = ""
    @ObservationIgnored private var automaticReflowPlan: TextReflow.Plan?
    @ObservationIgnored private var pageLayout: TextPageTypesetting?
    @ObservationIgnored private var windowLayout: TextWindowLayout?
    @ObservationIgnored private var verticalWriting = false
    @ObservationIgnored private var shownPreparation: (displayID: Int, window: TextPreparedWindow)?
    @ObservationIgnored private var pagesPerScreen = 1
    @ObservationIgnored private var measuredWindowPages: [(range: Range<UInt64>, count: Int)] = []
    @ObservationIgnored private var readingAnchor: UInt64?
    // A generation rejects stale pagination work even if settings cycle A → B → A.
    @ObservationIgnored private var paginationGeneration = 0
    @ObservationIgnored private var scheduledGeneration: Int?
    @ObservationIgnored private var exactPagination: TextBackgroundPaginator.Result?
    @ObservationIgnored private let backgroundPaginator = TextBackgroundPaginator()
    @ObservationIgnored private var paginationDebounce: Task<Void, Never>?
    @ObservationIgnored private var windowReflow: TextReflow.Plan?
    enum FileReplacement: Equatable {
        case idle, replacing
        // Replaced bytes can reach disk before their record; offsets stay invalid until replay.
        case recoveryPending
    }
    private(set) var fileReplacement: FileReplacement = .idle
    private(set) var conversionState: LibraryStoreActor.TextConversionState = .none
    var isReplacingFile: Bool { fileReplacement == .replacing }
    var hasOriginalBackup: Bool { conversionState == .committed }

    private enum Movement: Sendable {
        case initial, seek(UInt64), next, previous
        case nextFrom(UInt64)
        case previousTo(UInt64)
        case followSpeech(UInt64)
        case continueForward(UInt64)
        case continueBackward(end: UInt64, kept: UInt64)
        case exact(start: Int, open: Int, direction: Int, followsSpeech: Bool, anchor: UInt64? = nil)

        var followsSpeech: Bool {
            switch self {
            case .followSpeech: return true
            case .exact(_, _, _, let follows, _): return follows
            default: return false
            }
        }

        var turnDirection: Int {
            switch self {
            case .next, .nextFrom: return 1
            case .previous, .previousTo: return -1
            case .exact(_, _, let direction, _, _): return direction
            default: return 0
            }
        }
    }

    init(selection: ReadingSelection, library: LibrarySession) {
        self.selection = selection
        self.library = library
        paginationDiskLease = selection.book.isSecretVault
            ? nil : TextPaginationDiskCache.shared.readerLease(documentID: selection.id.uuidString)
    }

    var fraction: Double { fileSize > 0 ? Double(byteOffset) / Double(fileSize) : 0 }
    var canNavigate: Bool {
        active && !isLoading && fileReplacement == .idle && loadError == nil && !chunks.isEmpty
    }
    var canConvertToUTF8: Bool {
        selection.book.storageMode == .copied && !selection.book.isSecretVault &&
            canNavigate && conversionState == .none && detectedEncoding.map { $0 != .utf8 } == true
    }
    var canRestoreOriginal: Bool {
        selection.book.storageMode == .copied && !selection.book.isSecretVault &&
            hasOriginalBackup && fileReplacement == .idle && active
    }
    var needsFileRecovery: Bool { fileReplacement == .recoveryPending || conversionState == .unresolved }
    var searchFileURL: URL? { loader?.fileURL }
    // A late read must not repopulate the shared cache after vault lock.
    private var offsetCacheForSelection: TextChunkOffsetCache? {
        selection.book.isSecretVault ? nil : Self.offsetCache
    }
    var canSetEncoding: Bool { hasCurrentSnapshot && (canNavigate || loadError != nil) }
    var canMoveBack: Bool {
        guard canNavigate, let document else { return false }
        if let exact = exactPages(of: document) { return exact.firstPageIndex > 0 }
        return document.firstByteOffset > contentStart
    }
    var hasPrecedingSection: Bool {
        guard let document else { return false }
        if let exact = exactPages(of: document) { return exact.firstPageIndex > 0 }
        return document.firstByteOffset > contentStart
    }
    var hasFollowingSection: Bool {
        guard let document else { return false }
        if let exact = exactPages(of: document) { return exact.lastPageIndex + 1 < exact.bookPageCount }
        return document.nextWindowByteOffset < fileSize
    }
    var canMoveForward: Bool { canNavigate && hasFollowingSection }

    private func exactPages(of document: TextViewerDocument) -> TextExactPages? {
        guard mode == .paged, let exactIndex = exactPagination?.index, let exact = document.exactPages,
              exact.typesetting == exactIndex.fingerprint.typesetting, exact.bookPageCount == exactIndex.pageCount else {
            return nil
        }
        return exact
    }

    func start(
        mode: ViewerSettings.ReadingMode,
        lineBreakMode: ViewerSettings.Text.LineBreakMode = .original,
        cleanup: TextReaderCleanup = .init(),
        detectsChapters: Bool = true,
        vertical: Bool = false
    ) {
        guard !active else { return }
        handleSaveEvent(.open)
        self.mode = mode
        verticalWriting = vertical
        self.lineBreakMode = lineBreakMode
        self.cleanup = cleanup
        self.detectsChapters = detectsChapters
        resetContents()
        request(.initial)
    }

    func setChapterDetection(_ enabled: Bool) {
        guard detectsChapters != enabled else { return }
        detectsChapters = enabled
        resetContents()
        if enabled, let snapshot = readerSnapshot, let encoding = detectedEncoding {
            scanContents(snapshot: snapshot, encoding: encoding)
        }
    }

    func setChapterKeywords(_ keywords: String) {
        guard keywords != chapterKeywords else { return }
        chapterKeywords = keywords
        guard active, detectsChapters else { return }
        if case .ready = contents {
            contentsTask?.cancel()
            contentsTask = nil
            isRefreshingContents = true
        } else {
            resetContents()
        }
        if let snapshot = readerSnapshot, let encoding = detectedEncoding {
            scanContents(snapshot: snapshot, encoding: encoding, debounce: true)
        }
    }

    func changeMode(_ mode: ViewerSettings.ReadingMode) {
        guard self.mode != mode || chunks.isEmpty else { return }
        self.mode = mode
        if mode == .scroll { pagePosition = nil }
        invalidatePagination()
        request(chunks.isEmpty ? .initial : .seek(byteOffset))
    }

    func changeWritingDirection(mode: ViewerSettings.ReadingMode, vertical: Bool) {
        self.mode = mode
        verticalWriting = vertical
        if mode == .scroll { pagePosition = nil }
        let anchor = readingAnchor ?? visibleOffset ?? byteOffset
        invalidatePagination()
        guard active, !chunks.isEmpty else { return }
        request(.seek(anchor))
    }

    func setLineBreakMode(_ mode: ViewerSettings.Text.LineBreakMode) {
        guard lineBreakMode != mode else { return }
        lineBreakMode = mode
        invalidatePagination()
        request(chunks.isEmpty ? .initial : .seek(byteOffset))
    }

    func setCleanup(_ cleanup: TextReaderCleanup) {
        guard self.cleanup != cleanup else { return }
        self.cleanup = cleanup
        invalidatePagination()
        pagePosition = nil
        guard active, fileReplacement == .idle else { return }
        if chunks.isEmpty {
            request(.initial)
        } else {
            positionTracker.pin(byteOffset)
            request(.seek(byteOffset))
        }
    }

    func chooseEncoding(_ id: String?) {
        guard canSetEncoding, encodingID != id else { return }
        speech.stop()
        encodingID = id
        detectedEncoding = nil
        resetContents()
        automaticReflowPlan = nil
        pagePosition = nil
        invalidatePagination()
        let bookID = selection.id
        library.enqueueReaderWrite(for: bookID) {
            try await $0.setEncoding(id, for: bookID)
        } onFailure: { [weak self] in
            self?.notice = String(localized: "문서의 인코딩 설정을 저장하지 못했어요.")
        }
        request(chunks.isEmpty ? .initial : .seek(byteOffset))
    }

    func seek(to fraction: Double) {
        guard canNavigate, fraction.isFinite else { return }
        let ratio = min(max(fraction, 0), 1)
        if let index = exactNavigationIndex {
            seek(toPage: Int((ratio * Double(index.pageCount - 1)).rounded()))
            return
        }
        if ratio != self.fraction { noteJump() }
        request(.seek(ratio == 1 ? fileSize : UInt64(ratio * Double(fileSize))))
    }

    func seek(toPage target: Int) {
        guard canNavigate, target >= 0 else { return }
        if let index = exactNavigationIndex {
            guard index.pageCount > 0 else { return }
            let clamped = min(target, index.pageCount - 1)
            if index.pageIndex(forByteOffset: byteOffset) != clamped { noteJump() }
            request(.exact(start: clamped, open: clamped, direction: 0, followsSpeech: false))
            return
        }
        guard let page = pagePosition, page.count > 0 else { return }
        let clamped = min(target, page.count - 1)
        seek(to: Double(clamped) / Double(max(1, page.count - 1)))
    }

    private(set) var jumpReturn = ReaderJumpReturn<UInt64>()

    var jumpHistoryLabels: [String] {
        let index = exactNavigationIndex
        return jumpReturn.history.map { offset in
            if let page = index?.pageIndex(forByteOffset: offset) {
                return ReaderScrubberLabel.page(page)
            }
            return ReaderScrubberLabel.percent(Double(offset) / Double(max(fileSize, 1)))
        }
    }

    var jumpReturnDirection: ReaderJumpDirection? {
        canNavigate && jumpReturn.isAvailable ? jumpReturn.direction : nil
    }

    func returnFromJump() {
        guard canNavigate, let target = jumpReturn.take(current: byteOffset) else { return }
        move(to: target)
    }

    func selectJumpHistory(_ index: Int) {
        guard canNavigate, let target = jumpReturn.takeHistory(at: index, current: byteOffset) else { return }
        move(to: target)
    }

    func clearJumpHistory() { jumpReturn.clearHistory() }

    func jump(to offset: UInt64, remembersOrigin: Bool = true) {
        guard canNavigate else { return }
        if remembersOrigin { noteJump() }
        move(to: offset)
    }

    private func noteJump() {
        jumpReturn.willJump(from: byteOffset, at: ProcessInfo.processInfo.systemUptime)
    }

    func notePageTurn() {
        jumpReturn.didTurnPage()
    }

    private func move(to offset: UInt64) {
        guard canNavigate else { return }
        if let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: offset) {
            request(.exact(start: page, open: page, direction: 0, followsSpeech: false, anchor: offset))
        } else {
            request(.seek(offset))
        }
    }

    func rsvpSession(from viewportOffset: UInt64?) -> (text: String, offset: Int, document: TextViewerDocument)? {
        guard canNavigate, let document, document.navigableLength > 0 else { return nil }
        let anchor = readingPlace(shownStart: viewportOffset)
        let offset = document.firstByteOffset <= anchor && anchor <= document.nextWindowByteOffset
            ? min(document.characterIndex(atOrAfter: anchor), document.navigableLength) : 0
        return (document.navigableText, offset, document)
    }

    private func readingPlace(shownStart: UInt64?) -> UInt64 {
        let start = shownStart ?? visibleOffset
        if let document,
           let cursor = positionTracker.confirmedCursor(
               shownStart: start, in: document.firstByteOffset...document.nextWindowByteOffset
           ) {
            return cursor
        }
        return start ?? byteOffset
    }

    func commitRSVPExit(utf16Offset: Int, in document: TextViewerDocument) {
        guard active, fileReplacement == .idle, document.firstByteOffset < document.nextWindowByteOffset else { return }
        let readsToEnd = utf16Offset >= document.navigableLength && self.document?.firstByteOffset == document.firstByteOffset
            && self.document?.nextWindowByteOffset == document.nextWindowByteOffset && !hasFollowingSection
        let target = readsToEnd ? fileSize : min(document.sourceByte(atCursor: utf16Offset), fileSize)
        positionTracker.pin(target)
        setPosition(target, immediately: true)
        if let visibleOffset, self.document?.navigates(target) == true, visibleOffset == target { return }
        jump(to: target, remembersOrigin: false)
    }

    func previous(preservingSpeech: Bool = false, endingAt boundary: UInt64? = nil) {
        guard canMoveBack else { return }
        if let index = exactNavigationIndex, let document, let exact = exactPages(of: document) {
            let end = boundary ?? exact.ranges[0].lowerBound
            let open = (boundary.flatMap { index.pageIndex(forByteOffset: $0) } ?? exact.firstPageIndex) - 1
            guard open >= 0 else { return }
            let floor = end > exactWindowBytes ? end - exactWindowBytes : 0
            let start = min(index.pageIndex(forByteOffset: floor) ?? 0, open)
            request(.exact(start: start, open: open, direction: -1, followsSpeech: false), preservingSpeech: preservingSpeech)
        } else if let boundary, let document, boundary > document.firstByteOffset {
            request(.previousTo(boundary), preservingSpeech: preservingSpeech)
        } else {
            request(.previous, preservingSpeech: preservingSpeech)
        }
    }

    func next(preservingSpeech: Bool = false, from boundary: UInt64? = nil) {
        guard canMoveForward else { return }
        if let index = exactNavigationIndex, let document, let exact = exactPages(of: document) {
            let start = boundary.flatMap { index.pageIndex(forByteOffset: $0) } ?? exact.lastPageIndex + 1
            request(.exact(start: start, open: start, direction: 1, followsSpeech: false), preservingSpeech: preservingSpeech)
        } else if let boundary {
            request(.nextFrom(boundary), preservingSpeech: preservingSpeech)
        } else {
            request(.next, preservingSpeech: preservingSpeech)
        }
    }

    var exactNavigationIndex: TextPaginationIndex? {
        guard mode == .paged, let exactIndex = exactPagination?.index, exactIndex.pageCount > 0 else { return nil }
        return exactIndex
    }

    func takeManualNavigation() {
        if isSpeechWindowLoading {
            loadTask?.cancel()
            loadTask = nil
            isSpeechWindowLoading = false
            isLoading = false
        }
        speech.stop()
    }

    func continueScrolling(_ direction: Int, top: UInt64, end: UInt64) {
        guard let document, top >= document.firstByteOffset, end <= document.nextWindowByteOffset, top < end else {
            return
        }
        if direction > 0, canMoveForward {
            notePageTurn()
            request(top > document.firstByteOffset ? .continueForward(top) : .next)
        } else if direction < 0, canMoveBack {
            notePageTurn()
            request(.continueBackward(end: end, kept: top))
        }
    }
    func retry() { request(chunks.isEmpty ? .initial : .seek(byteOffset)) }

    func didScroll(to offset: UInt64, userMoved: Bool, atEnd: Bool, displayID: Int) {
        guard self.displayID == displayID, canNavigate, let document, document.contains(offset) else { return }
        if visibleOffset != offset { visibleOffset = offset }
        if let waiter = speechTurnWaiter, displayID != waiter.previousDisplay {
            speechTurnWaiter = nil
            waiter.continuation.yield(offset)
            waiter.continuation.finish()
        }
        let showsEnd = atEnd && !hasFollowingSection
        let landedByte: UInt64
        if cleanup.options.mutatesText, !userMoved, let pinned = positionTracker.cursor, pinned < offset,
           document.navigates(pinned), document.characterIndex(atOrAfter: pinned) == document.characterIndex(atOrAfter: offset) {
            landedByte = pinned
        } else {
            landedByte = offset
        }
        if let position = positionTracker.position(
            reportedAt: landedByte, displayID: displayID, userMoved: userMoved,
            finishesBook: showsEnd, saved: byteOffset, fileSize: fileSize
        ) {
            setPosition(position)
        }
        if showsEnd { library.readerDidShowEnd(for: selection.id) }
    }

    func didLayout(_ layout: TextWindowLayout) {
        windowLayout = layout
    }

    func preparedWindow(for displayID: Int) -> TextPreparedWindow? {
        shownPreparation?.displayID == displayID ? shownPreparation?.window : nil
    }

    @discardableResult
    func didPaginate(_ pagination: TextWindowPagination, displayID: Int) -> TextPagePosition? {
        guard active, !isLoading, self.displayID == displayID, mode == .paged else { return pagePosition }
        readingAnchor = pagination.anchorByte ?? pagination.pageStartByte
        if pageLayout != pagination.layout {
            pageLayout = pagination.layout
            invalidatePagination()
        }
        schedulePagination()
        pagesPerScreen = pagination.pagesPerScreen
        if pagesPerScreen > 1, let document, let exact = exactPages(of: document), let anchor = readingAnchor,
           !SpreadPaging.isAligned(
               firstPage: exact.firstPageIndex, lastPage: exact.lastPageIndex, bookPageCount: exact.bookPageCount
           ) {
            openExactWindow(at: anchor)
        }
        if pagination.isExact, let index = exactNavigationIndex, let start = pagination.pageStartByte,
           let page = index.pageIndex(forByteOffset: start) {
            let resolved = TextPagePosition(index: page, count: index.pageCount, isExact: true)
            if pagePosition != resolved { pagePosition = resolved }
            prefetchAdjacentWindowIfNeeded(localIndex: pagination.pageIndex, localCount: pagination.pageCount)
            return resolved
        }
        if exactNavigationIndex != nil, let anchor = positionTracker.cursor ?? readingAnchor {
            openExactWindow(at: anchor)
        }
        let windowRange = pagination.byteRange
        let currentPages = max(1, pagination.pageCount)
        if pagination.isComplete, !windowRange.isEmpty {
            measuredWindowPages.removeAll { $0.range.overlaps(windowRange) || $0.range == windowRange }
            measuredWindowPages.append((range: windowRange, count: currentPages))
            measuredWindowPages.sort { $0.range.lowerBound < $1.range.lowerBound }
            while measuredWindowPages.count > Self.maxMeasuredWindowPages {
                let first = measuredWindowPages[0].range
                let last = measuredWindowPages[measuredWindowPages.count - 1].range
                if first == windowRange {
                    measuredWindowPages.removeLast()
                } else if last == windowRange {
                    measuredWindowPages.removeFirst()
                } else {
                    let firstDistance = windowRange.lowerBound > first.upperBound
                        ? (windowRange.lowerBound - first.upperBound) : 0
                    let lastDistance = last.lowerBound > windowRange.upperBound
                        ? (last.lowerBound - windowRange.upperBound) : 0
                    if firstDistance >= lastDistance {
                        measuredWindowPages.removeFirst()
                    } else {
                        measuredWindowPages.removeLast()
                    }
                }
            }
        }

        let start = min(contentStart, windowRange.lowerBound)
        let end = max(fileSize, windowRange.upperBound)
        let measuredBytes = measuredWindowPages.reduce(UInt64(0)) {
            $0 + ($1.range.upperBound - $1.range.lowerBound)
        }
        let measuredPages = measuredWindowPages.reduce(0) { $0 + $1.count }
        let windowBytes = max(UInt64(1), windowRange.upperBound - windowRange.lowerBound)
        let bytesPerPage = (measuredBytes > 0 && measuredPages > 0)
            ? Double(measuredBytes) / Double(measuredPages)
            : Double(windowBytes) / Double(currentPages)

        let prefixEntries = measuredWindowPages.filter {
            $0.range.lowerBound >= start && $0.range.upperBound <= windowRange.lowerBound
        }
        let exactPrefixPages = prefixEntries.reduce(0) { $0 + $1.count }
        let exactPrefixBytes = prefixEntries.reduce(UInt64(0)) {
            $0 + ($1.range.upperBound - $1.range.lowerBound)
        }
        let totalPrefixBytes = windowRange.lowerBound > start ? (windowRange.lowerBound - start) : 0
        let unmeasuredPrefixBytes = totalPrefixBytes > exactPrefixBytes ? (totalPrefixBytes - exactPrefixBytes) : 0
        let estimatedPrefixPages = unmeasuredPrefixBytes == 0
            ? 0
            : max(1, Int((Double(unmeasuredPrefixBytes) / max(1, bytesPerPage)).rounded()))
        let precedingPages = exactPrefixPages + estimatedPrefixPages

        let suffixEntries = measuredWindowPages.filter {
            $0.range.lowerBound >= windowRange.upperBound && $0.range.upperBound <= end
        }
        let exactSuffixPages = suffixEntries.reduce(0) { $0 + $1.count }
        let exactSuffixBytes = suffixEntries.reduce(UInt64(0)) {
            $0 + ($1.range.upperBound - $1.range.lowerBound)
        }
        let totalSuffixBytes = end > windowRange.upperBound ? (end - windowRange.upperBound) : 0
        let unmeasuredSuffixBytes = totalSuffixBytes > exactSuffixBytes ? (totalSuffixBytes - exactSuffixBytes) : 0
        let estimatedSuffixPages = unmeasuredSuffixBytes == 0
            ? 0
            : max(1, Int((Double(unmeasuredSuffixBytes) / max(1, bytesPerPage)).rounded()))
        let followingPages = exactSuffixPages + estimatedSuffixPages

        let totalPages = max(1, precedingPages + currentPages + followingPages)
        let localIndex = min(max(0, pagination.pageIndex), currentPages - 1)
        let bookIndex = min(max(0, precedingPages + localIndex), totalPages - 1)
        let resolved = TextPagePosition(index: bookIndex, count: totalPages)
        if pagePosition != resolved {
            pagePosition = resolved
        }
        prefetchAdjacentWindowIfNeeded(localIndex: localIndex, localCount: currentPages)
        return resolved
    }

    private func prefetchAdjacentWindowIfNeeded(localIndex: Int, localCount: Int) {
        guard !ReaderPowerPolicy.shared.reduced, active, !selection.book.isSecretVault,
              let loader, let document else { return }
        let forwardTarget: UInt64? = (localIndex >= max(0, localCount - 4) && hasFollowingSection)
            ? document.nextWindowByteOffset
            : nil
        let backwardTarget: UInt64? = (forwardTarget == nil && localIndex <= 3 && canMoveBack)
            ? document.firstByteOffset
            : nil
        guard let boundary = forwardTarget ?? backwardTarget, prefetchedBoundary != boundary else { return }
        prefetchedBoundary = boundary
        prefetchTask?.cancel()
        let isForward = forwardTarget != nil
        let blocks = mode == .scroll ? 4 : 2
        prefetchTask = Task.detached(priority: .utility) {
            do {
                if isForward {
                    guard let first = try await loader.chunk(startingAt: boundary) else { return }
                    _ = try await Self.forward(from: first, loader: loader, blocks: blocks)
                } else {
                    guard let last = try await loader.chunk(endingAt: boundary) else { return }
                    _ = try await Self.backward(from: last, loader: loader, blocks: blocks)
                }
            } catch {}
        }
    }

    func cancelAdjacentWindowPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedBoundary = nil
    }

    private func schedulePagination() {
        let generation = paginationGeneration
        guard active, mode == .paged, pageLayout != nil, exactPagination == nil, scheduledGeneration != generation,
              backgroundPaginator.runningGeneration != generation else { return }
        paginationDebounce?.cancel()
        scheduledGeneration = generation
        paginationDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, paginationGeneration == generation else { return }
            startPagination(generation: generation)
        }
    }

    private func startPagination(generation: Int) {
        paginationDebounce = nil
        guard active, mode == .paged, paginationGeneration == generation, let layout = pageLayout,
              let snapshot = readerSnapshot, let encoding = detectedEncoding, let reflow = windowReflow else { return }
        let job = TextBackgroundPaginator.Job(
            generation: generation, documentID: selection.id.uuidString, fileURL: snapshot.url, encoding: encoding,
            reflow: reflow, typesetting: layout, cleanup: cleanup, persistsToDisk: !selection.book.isSecretVault,
            diskLease: paginationDiskLease,
            content: { try await snapshot.contentDigest(pace: TextBackgroundPaginator.pace) }
        )
        backgroundPaginator.run(job) { [weak self] generation, result in
            self?.didFinishPagination(result, generation: generation)
        }
    }

    private func didFinishPagination(_ result: TextBackgroundPaginator.Result, generation: Int) {
        let index = result.index
        guard active, mode == .paged, generation == paginationGeneration, index.pageCount > 0,
              index.fingerprint.typesetting == pageLayout?.key else { return }
        exactPagination = result
        openExactWindow(at: positionTracker.cursor ?? readingAnchor ?? visibleOffset ?? byteOffset)
    }

    private func openExactWindow(at offset: UInt64) {
        guard canNavigate, let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: offset) else { return }
        request(.exact(start: page, open: page, direction: 0, followsSpeech: speech.isActive, anchor: offset))
    }

    private func invalidatePagination() {
        paginationGeneration += 1
        paginationDebounce?.cancel()
        paginationDebounce = nil
        scheduledGeneration = nil
        backgroundPaginator.cancel()
        exactPagination = nil
        measuredWindowPages.removeAll()
        if let position = pagePosition, position.isExact {
            pagePosition = TextPagePosition(index: position.index, count: position.count)
        }
    }

    func startReadAloud(from viewportOffset: UInt64?) {
        if speech.isActive { speech.toggle(); return }
        guard canNavigate else { return }
        positionTracker.pin(nil)
        let start = viewportOffset ?? visibleOffset ?? (byteOffset < fileSize ? byteOffset : contentStart)
        guard let providers = speechProviders(from: { start }) else { return }
        speech.useBook(selection.book, library: library)
        speech.start(title: selection.book.title, isPrivate: selection.book.isSecretVault, onPosition: { [weak self] position in
            guard let self else { return }
            let range = position.flatMap { self.speechChunkMap?.sourceRange(for: $0) }
            if spokenBytes != range { spokenBytes = range }
            followSpokenWordIfNeeded()
        }, previousSegment: providers.backward, provider: providers.forward) { [weak self] in
            self?.notice = $0
        }
    }

    func restartReadAloud(at offset: UInt64) {
        guard let providers = speechProviders(from: { offset }) else { return }
        speech.restartForManualPageTurn(using: providers.forward, previousSegment: providers.backward)
    }

    @discardableResult
    func restartReadAloud(afterDisplay previous: Int) -> Bool {
        guard let providers = speechProviders(from: { [weak self] in
            await self?.waitForSpeechTurn(from: previous)
        }) else { return false }
        return speech.restartForManualPageTurn(using: providers.forward, previousSegment: providers.backward)
    }

    private func waitForSpeechTurn(from previous: Int) async -> UInt64? {
        if displayID != previous, let visibleOffset { return visibleOffset }
        let id = UUID()
        let (stream, continuation) = AsyncStream<UInt64>.makeStream(bufferingPolicy: .bufferingNewest(1))
        speechTurnWaiter = (id, previous, continuation)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            continuation.finish()
        }
        defer {
            timeout.cancel()
            if speechTurnWaiter?.id == id { speechTurnWaiter = nil }
        }
        return await stream.first(where: { _ in true })
    }

    private func speechProviders(
        from start: @escaping @MainActor () async -> UInt64?
    ) -> (forward: TTSReaderController.SegmentProvider, backward: TTSReaderController.SegmentProvider)? {
        guard let loader, let snapshot = readerSnapshot else { return nil }
        let offsetCache = offsetCacheForSelection
        var current: TextChunk?
        var currentStart = 0
        var resumeAt: Int?

        @MainActor func prepare(
            _ chunk: TextChunk, start: UInt64? = nil, firstUnit fixedFirst: Int? = nil, endUnit: Int? = nil,
            owner: TextViewerViewModel
        ) async throws -> TTSReaderSegment {
            let offsets = try await Self.speechOffsets(for: chunk, in: snapshot, cache: offsetCache)
            try Task.checkCancellation()
            guard owner.readerSnapshot === snapshot else { throw CancellationError() }
            let firstUnit = fixedFirst ?? start.map { byte in offsets.firstIndex { $0 >= byte } ?? offsets.count } ?? 0
            let end = max(firstUnit, min(endUnit ?? offsets.count, offsets.count))
            current = chunk
            currentStart = firstUnit
            owner.speechChunkMap = SpeechChunkMap(bytes: chunk.byteRange, offsets: offsets)
            let percent = Int(Double(chunk.byteRange.lowerBound) / Double(loader.fileSize) * 100)
            return TTSReaderSegment(
                title: String(localized: "본문 \(percent)%"),
                text: (chunk.text as NSString).substring(with: NSRange(location: firstUnit, length: end - firstUnit)),
                sourceID: chunk.byteRange.lowerBound, sourceUTF16Offset: firstUnit
            )
        }
        let forward: TTSReaderController.SegmentProvider = { [weak self] in
            guard let self else { return nil }
            if let resume = resumeAt, let chunk = current {
                let segment = try await prepare(chunk, firstUnit: resume, owner: self)
                resumeAt = nil
                return segment
            }
            let chunk: TextChunk?
            let offset: UInt64?
            if let current {
                chunk = try await loader.chunk(after: current)
                offset = nil
            } else {
                guard let byte = await start() else { return nil }
                try Task.checkCancellation()
                offset = byte
                if let visible = chunks.first(where: { $0.byteRange.contains(byte) }) { chunk = visible }
                else { chunk = try await loader.chunk(at: byte) }
            }
            guard let chunk, !chunk.byteRange.isEmpty else { return nil }
            return try await prepare(chunk, start: offset, owner: self)
        }
        let backward: TTSReaderController.SegmentProvider = { [weak self] in
            guard let self, let chunk = current else { return nil }
            if currentStart > 0 {
                let cut = currentStart
                let segment = try await prepare(chunk, firstUnit: 0, endUnit: cut, owner: self)
                resumeAt = cut
                return segment
            }
            guard let previous = try await loader.chunk(before: chunk), !previous.byteRange.isEmpty else { return nil }
            let segment = try await prepare(previous, owner: self)
            resumeAt = nil
            return segment
        }
        return (forward, backward)
    }

    private struct SpeechChunkMap {
        let bytes: Range<UInt64>
        let offsets: [UInt64]

        func sourceRange(for position: TTSReaderPosition) -> Range<UInt64>? {
            let word = position.spokenRange
            guard position.sourceID == bytes.lowerBound, word.length > 0,
                  offsets.indices.contains(word.location) else { return nil }
            let end = min(NSMaxRange(word), offsets.count)
            let lastByte = offsets[end - 1]
            let endByte = offsets[end...].first { $0 > lastByte } ?? bytes.upperBound
            return offsets[word.location]..<endByte
        }
    }

    private nonisolated static func speechOffsets(
        for chunk: TextChunk, in snapshot: TextReaderSnapshot, cache: TextChunkOffsetCache?
    ) async throws -> [UInt64] {
        var source: FileHandle?
        defer { try? source?.close() }
        let stored = try TextViewerDocument.sourceOffsets(for: chunk, in: snapshot, cache: cache) {
            let handle = try FileHandle(forReadingFrom: snapshot.url)
            source = handle
            return handle
        }
        var offsets: [UInt64] = []
        stored.append(base: chunk.byteRange.lowerBound, to: &offsets)
        guard offsets.count == chunk.text.utf16.count else { throw TextLoadingError.readFailed }
        return offsets
    }

    func followSpeech(intoSpreadFrom boundary: UInt64, displayID: Int) {
        guard speech.isActive, canNavigate, !isSpeechWindowLoading, self.displayID == displayID,
              let document, boundary > document.firstByteOffset else { return }
        if let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: boundary) {
            request(.exact(start: page, open: page, direction: 0, followsSpeech: true, anchor: spokenBytes?.lowerBound))
        } else {
            request(.followSpeech(boundary))
        }
    }

    private func followSpokenWordIfNeeded() {
        guard speech.isActive, canNavigate, let word = spokenBytes, let document,
              !document.navigates(word.lowerBound), word.lowerBound < fileSize else { return }
        if let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: word.lowerBound) {
            request(.exact(start: page, open: page, direction: 0, followsSpeech: true, anchor: word.lowerBound))
            return
        }
        let decodedEnd = chunks.last?.byteRange.upperBound ?? document.nextWindowByteOffset
        let start = (document.nextWindowByteOffset..<max(document.nextWindowByteOffset, decodedEnd)).contains(word.lowerBound)
            ? document.nextWindowByteOffset : word.lowerBound
        request(.followSpeech(start))
    }

    func addBookmark() {
        guard canNavigate, fileReplacement == .idle, let visibleOffset,
              let anchor = anchors.last(where: { $0.id <= visibleOffset }) ?? anchors.first else { return }
        let bookmark = Bookmark(
            bookID: selection.id, byteOffset: visibleOffset, previewText: anchor.text
        )
        Task {
            do { try await library.write(refresh: .bookmarks) { try await $0.addBookmark(bookmark) } }
            catch { notice = String(localized: "책갈피를 저장하지 못했어요.") }
        }
    }

    func deleteBookmark(_ id: UUID) {
        let bookID = selection.id
        Task {
            do { try await library.write(refresh: .bookmarks) { try await $0.deleteBookmark(id, from: bookID) } }
            catch { notice = String(localized: "책갈피를 삭제하지 못했어요.") }
        }
    }

    func convertToUTF8() {
        guard canConvertToUTF8, let encoding = detectedEncoding, let snapshot = readerSnapshot else { return }
        let book = selection.book
        let preferred = encodingID
        replaceFile(failure: String(localized: "UTF-8로 바꾸지 못했어요. 원본 파일은 그대로 있어요.")) { library in
            let store = try TextConversionPaths.store(create: true)
            let file = try BookFileAccess.managedURL(for: book)
            let (prepared, identity) = try await Self.detached { () -> (TextUTF8PreparedConversion, FileIdentity) in
                let shown = try await snapshot.contentDigest()
                guard let identity = try FileIdentity(of: file) else { throw TextLoadingError.fileUnavailable }
                let prepared = try await TextUTF8Converter.prepareConversion(
                    of: file, bookID: book.id.uuidString, encoding: encoding, originalPreferredEncodingID: preferred,
                    expectedSourceSHA256: shown.sha256, store: store
                )
                return (prepared, identity)
            }
            do {
                _ = try await library.write(refresh: .both) {
                    try await $0.commitTextConversion(prepared, replacing: identity)
                }
            } catch LibraryStoreError.textRecoveryPending {
                throw LibraryStoreError.textRecoveryPending
            } catch {
                if !store.hasJournal(bookID: book.id.uuidString) { try? TextUTF8Converter.discard(prepared, store: store) }
                throw error
            }
        }
    }

    func restoreOriginalEncoding() {
        guard canRestoreOriginal else { return }
        let book = selection.book
        replaceFile(failure: String(localized: "원본으로 되돌리지 못했어요. 지금 파일과 원본 백업은 그대로 있어요.")) { library in
            let store = try TextConversionPaths.store(create: false)
            let file = try BookFileAccess.managedURL(for: book)
            let (prepared, identity) = try await Self.detached { () -> (TextUTF8PreparedRestore, FileIdentity) in
                guard let identity = try FileIdentity(of: file) else { throw TextLoadingError.fileUnavailable }
                return (try TextUTF8Converter.prepareRestore(bookID: book.id.uuidString, store: store), identity)
            }
            do {
                _ = try await library.write(refresh: .both) {
                    try await $0.commitTextRestore(prepared, replacing: identity)
                }
            } catch LibraryStoreError.textRecoveryPending {
                throw LibraryStoreError.textRecoveryPending
            } catch {
                if !store.hasJournal(bookID: book.id.uuidString) {
                    try? FileManager.default.removeItem(at: prepared.restoredFileURL)
                }
                throw error
            }
        }
    }

    private func replaceFile(failure: String, _ work: @escaping @MainActor (LibrarySession) async throws -> Void) {
        guard active, fileReplacement == .idle else { return }
        speech.stop()
        flushProgress(background: false)
        fileReplacement = .replacing
        let bookID = selection.id
        Task {
            do {
                _ = try await library.readerSelection(bookID)
                try await work(library)
                fileReplacement = .idle
                reloadAfterFileReplacement()
            } catch LibraryStoreError.textRecoveryPending {
                enterRecoveryPending()
                notice = String(localized: "파일은 바꿨지만 읽던 위치를 옮기지 못했어요. 다시 시도해 주세요.")
            } catch {
                fileReplacement = .idle
                await refreshConversionState()
                notice = failure
            }
        }
    }

    func retryFileRecovery() {
        guard active, needsFileRecovery, fileReplacement != .replacing else { return }
        let bookID = selection.id
        Task {
            do {
                _ = try await library.readerSelection(bookID)
                fileReplacement = .idle
                conversionState = .none
                reloadAfterFileReplacement()
            } catch {
                notice = String(localized: "아직 마무리하지 못했어요. 파일이 바뀌었다면 원본 백업은 그대로 보관하고 있어요.")
            }
        }
    }

    private func refreshConversionState() async {
        let id = selection.id
        guard let store = try? await library.store() else { return }
        conversionState = await store.textConversionState(for: id)
    }

    private func enterRecoveryPending() {
        speech.stop()
        fileReplacement = .recoveryPending
        conversionState = .unresolved
        isLoading = false
        isSpeechWindowLoading = false
        loadError = nil
        closeDocument(purgeDiskIndex: true)
    }

    private func reloadAfterFileReplacement() {
        guard active else { return }
        closeDocument(purgeDiskIndex: true)
        request(.initial)
    }

    private func closeDocument(purgeDiskIndex: Bool = false) {
        jumpReturn.clear()
        loadTask?.cancel()
        loadTask = nil
        cancelAdjacentWindowPrefetch()
        invalidatePagination()
        if purgeDiskIndex, !selection.book.isSecretVault {
            TextPaginationDiskCache.shared.removeAll(documentID: selection.id.uuidString)
        }
        search.reset()
        handleSaveEvent(.discardPending)
        if let url = readerSnapshot?.url {
            Self.cache.removeAll(forFile: url)
            Self.offsetCache.removeAll(forFile: url)
        }
        if let loader { Task { await loader.close() } }
        loader = nil
        readerSnapshot = nil
        loaderEncodingID = nil
        hasCurrentSnapshot = false
        detectedEncoding = nil
        usedEncodingFallback = false
        automaticReflowPlan = nil
        windowReflow = nil
        resetContents()
        speechTurnWaiter?.continuation.finish()
        speechTurnWaiter = nil
        speechChunkMap = nil
        spokenBytes = nil
        isSpeechWindowLoading = false
        positionTracker = TextReadingPositionTracker()
        pageLayout = nil
        pagePosition = nil
        chunks = []
        anchors = []
        document = nil
        shownPreparation = nil
        visibleOffset = nil
        readingAnchor = nil
    }

    private nonisolated static func detached<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    @discardableResult
    func flushProgress(background: Bool = true) -> Bool {
        handleSaveEvent(.flush(background: background))
    }

    @discardableResult
    private func handleSaveEvent(_ event: ReaderSaveLifecycle<UInt64>.Event) -> Bool {
        let effects = saveLifecycle.handle(event, recoveryPending: fileReplacement == .recoveryPending)
        return saveWork.apply(
            effects, library: library, bookID: selection.id,
            onEvent: { [weak self] event in self?.handleSaveEvent(event) },
            showNotice: { notice = String(localized: "읽던 위치를 저장하지 못했어요.") },
            reserveFinal: nil
        )
    }

    func close() {
        speech.stop()
        autoScroll.stop()
        guard active else { return }
        handleSaveEvent(.close)
        closeDocument()
    }

    private func request(_ movement: Movement, preservingSpeech: Bool = false) {
        guard active, fileReplacement != .recoveryPending else { return }
        if !movement.followsSpeech && !preservingSpeech { speech.stop() }
        switch movement {
        case let .seek(target): positionTracker.request(opensAt: target)
        case let .exact(_, _, _, _, anchor): positionTracker.request(opensAt: anchor)
        default: positionTracker.request(opensAt: nil)
        }
        loadTask?.cancel()
        isSpeechWindowLoading = movement.followsSpeech
        isLoading = true
        loadError = nil
        let currentDocument = document
        let targetMode = mode
        let targetVertical = verticalWriting
        let targetLineBreakMode = lineBreakMode
        let cleanupOptions = cleanup.options
        let readsLeadingContext = pageLayout?.hasTextStyling == true
        let exactRequest: (result: TextBackgroundPaginator.Result, generation: Int, wholeSpreads: Bool)? = {
            guard case .exact = movement, let exactPagination, exactNavigationIndex != nil else { return nil }
            return (exactPagination, paginationGeneration, pagesPerScreen > 1)
        }()
        loadTask = Task {
            do {
                let windowLoad = ReaderMetrics.begin("TXT Window Load")
                defer { windowLoad?.end() }
                if !hasCurrentSnapshot {
                    let latest: ReadingSelection
                    do {
                        latest = try await library.readerSelection(selection.id, using: selection.fileAccess)
                    } catch LibraryStoreError.textRecoveryPending {
                        conversionState = .unresolved
                        throw LibraryStoreError.textRecoveryPending
                    }
                    try Task.checkCancellation()
                    selection = latest
                    encodingID = latest.book.preferredEncodingID.flatMap(TextEncodingKind.init(rawValue:))?.rawValue
                    await refreshConversionState()
                    try Task.checkCancellation()
                    hasCurrentSnapshot = true
                }
                let (loader, snapshot) = try await prepareLoader(for: encodingID)
                try Task.checkCancellation()
                let size = loader.fileSize
                let contentRange = await loader.contentRange
                let detection = await loader.detection
                let reflow: TextReflow.Plan
                switch targetLineBreakMode {
                case .original: reflow = .preserve
                case .removeBreaks: reflow = .removeBreaks
                case .automatic:
                    if let automaticReflowPlan {
                        reflow = automaticReflowPlan
                    } else {
                        reflow = try await TextReflow.plan(
                            for: .automatic, fileURL: snapshot.url, encodingOverride: detection.encoding
                        )
                        try Task.checkCancellation()
                        automaticReflowPlan = reflow
                    }
                }
                let offset: UInt64
                switch movement {
                case .initial: offset = selection.progress?.validated(fileSize: size).byteOffset ?? 0
                case let .seek(target): offset = min(target, size)
                case .previous, .next, .nextFrom, .previousTo, .continueForward, .continueBackward, .followSpeech,
                     .exact: offset = 0
                }
                let page: [TextChunk]
                let pageAnchors: [SourceTextAnchor]
                let document: TextViewerDocument
                var exactOpening: UInt64?
                var exactAnchor: UInt64?
                if case let .exact(start, open, _, _, anchor) = movement {
                    guard let exactRequest, exactRequest.result.index.fileSize == size else {
                        request(.seek(byteOffset), preservingSpeech: preservingSpeech)
                        return
                    }
                    let checkpoint = exactRequest.result.index.pages[open]
                    let opening = checkpoint.startByteOffset
                    if let anchor, anchor >= opening, anchor < checkpoint.endByteOffset {
                        exactAnchor = anchor
                    }
                    (page, pageAnchors, document) = try await Self.loadExactWindow(
                        from: loader, result: exactRequest.result, start: start, open: open, reflow: reflow,
                        cleanup: cleanupOptions, encoding: detection.encoding, wholeSpreads: exactRequest.wholeSpreads,
                        readsLeadingContext: readsLeadingContext
                    )
                    try Task.checkCancellation()
                    guard exactRequest.generation == paginationGeneration else {
                        request(.seek(exactAnchor ?? opening), preservingSpeech: preservingSpeech)
                        return
                    }
                    exactOpening = opening
                } else {
                    let window = try await Self.loadWindow(
                        from: loader, moving: movement, current: currentDocument,
                        offset: offset, blocks: targetMode == .scroll ? 4 : 2, encoding: detection.encoding
                    )
                    page = window.chunks
                    (pageAnchors, document) = try await Self.readDisplay(
                        window, from: loader, snapshot: snapshot, contentStart: contentRange.lowerBound,
                        reflow: reflow, cleanup: cleanupOptions, encoding: detection.encoding,
                        offsetCache: offsetCacheForSelection
                    )
                }
                try Task.checkCancellation()
                if !markedOpened {
                    let id = selection.id
                    let openedAt = Date()
                    do {
                        let store = try await library.store()
                        try Task.checkCancellation()
                        try await store.markOpened(id, fileSize: size, at: openedAt)
                        markedOpened = true
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        notice = String(localized: "최근에 읽은 기록을 저장하지 못했어요.")
                    }
                }
                try Task.checkCancellation()
                let windowOpening: TextOpening
                switch movement {
                case .exact:
                    windowOpening = .offset(exactAnchor ?? exactOpening ?? document.firstByteOffset)
                case .previous, .previousTo:
                    windowOpening = .end
                case let .continueBackward(_, kept):
                    windowOpening = .offset(kept)
                case .seek where offset < size && document.navigates(offset):
                    windowOpening = .offset(offset)
                default:
                    windowOpening = offset == size ? .end : .start
                }
                var preparedWindow: TextPreparedWindow?
                if !movement.followsSpeech || speech.isActive, let layout = windowLayout {
                    let scrolling = targetMode == .scroll
                    preparedWindow = try await Self.detached {
                        try TextPreparedWindow.make(
                            document, opening: windowOpening, layout: layout, scrolling: scrolling, vertical: targetVertical
                        )
                    }
                    try Task.checkCancellation()
                }
                isSpeechWindowLoading = false
                if movement.followsSpeech, !speech.isActive {
                    isLoading = false
                    return
                }
                guard let first = page.first else {
                    isLoading = false
                    return
                }
                fileSize = size
                contentStart = contentRange.lowerBound
                windowReflow = reflow
                detectedEncoding = detection.encoding
                usedEncodingFallback = detection.basis == .fallback
                chunks = page
                anchors = pageAnchors
                self.document = document
                opening = windowOpening
                arrivalDirection = movement.turnDirection
                visibleOffset = nil
                readingAnchor = exactAnchor
                if targetMode == .scroll { pagePosition = nil }
                shownPreparation = preparedWindow.map { (displayID: displayID + 1, window: $0) }
                displayID += 1
                isLoading = false
                scanContents(snapshot: snapshot, encoding: detection.encoding)
                if case .initial = movement {
                    showPosition(offset == size ? size : (document.byteOffset(at: 0) ?? first.byteRange.lowerBound))
                    positionTracker.pin(byteOffset)
                    positionTracker.publish(displayID: displayID, awaitsLanding: false)
                } else {
                    positionTracker.publish(displayID: displayID, awaitsLanding: true)
                }
                if movement.followsSpeech { followSpokenWordIfNeeded() }
            } catch TextBackgroundPaginator.CleanupReplayError.changedOutput {
                guard !Task.isCancelled, exactRequest?.generation == paginationGeneration else { return }
                invalidatePagination()
                scheduledGeneration = paginationGeneration
                pagePosition = nil
                request(.seek(positionTracker.cursor ?? byteOffset), preservingSpeech: preservingSpeech)
            } catch is CancellationError {
            } catch LibraryStoreError.textRecoveryPending {
                guard !Task.isCancelled else { return }
                enterRecoveryPending()
            } catch {
                guard !Task.isCancelled else { return }
                isSpeechWindowLoading = false
                isLoading = false
                if movement.followsSpeech {
                    guard speech.isActive else { return }
                    speech.stop()
                } else if preservingSpeech {
                    speech.stop()
                }
                loadError = Self.message(for: error)
                if (error as? TextLoadingError) == .fileUnavailable { await library.refreshInventory() }
            }
        }
    }

    private func resetContents() {
        contentsTask?.cancel()
        contentsTask = nil
        contents = detectsChapters ? .loading : .disabled
        slowChapterRules = []
        isRefreshingContents = false
    }

    private func scanContents(snapshot: TextReaderSnapshot, encoding: TextEncodingKind, debounce: Bool = false) {
        guard detectsChapters, contentsTask == nil else { return }
        let diskLease = paginationDiskLease
        let documentID = selection.id.uuidString
        contentsTask = Task(priority: .utility) { [weak self, chapterKeywords] in
            do {
                if debounce { try await Task.sleep(for: .milliseconds(250)) }
                let detection = try await Self.detectContents(
                    snapshot: snapshot, encoding: encoding, keywords: chapterKeywords, documentID: documentID,
                    diskLease: diskLease
                )
                try Task.checkCancellation()
                self?.contents = .ready(detection.chapters)
                self?.slowChapterRules = detection.slowRules
                self?.isRefreshingContents = false
            } catch {
                guard !Task.isCancelled else { return }
                self?.contents = .failed
                self?.isRefreshingContents = false
            }
        }
    }

    nonisolated private static func detectContents(
        snapshot: TextReaderSnapshot, encoding: TextEncodingKind, keywords: String, documentID: String,
        diskLease: TextPaginationCache.ReaderLease?
    ) async throws -> TextChapterDetection {
        let cache = TextPaginationDiskCache.shared
        let token = diskLease.flatMap { cache.publicationToken(for: $0) }
        defer {
            if let token { cache.revoke(token) }
            withExtendedLifetime(snapshot) {}
        }
        let key: TextChapterCacheKey?
        if let token, let content = try? await snapshot.contentDigest() {
            let fingerprint = TextChapterCacheKey(
                documentID: documentID, contentIdentity: content.sha256, encoding: encoding,
                keywords: keywords, osVersionSalt: TextPaginationDiskCache.osVersionSalt
            )
            if let cached = cache.loadChapters(fingerprint, token: token) { return cached }
            key = fingerprint
        } else {
            key = nil
        }
        try Task.checkCancellation()
        let detection = try await TextChapterDetector.detection(
            fileURL: snapshot.url, encodingOverride: encoding, rules: TextChapterRules(parsing: keywords)
        )
        try Task.checkCancellation()
        if let key, let token, detection.slowRules.isEmpty {
            _ = try? cache.storeChapters(detection, for: key, token: token)
        }
        return detection
    }

    private func prepareLoader(for wantedEncoding: String?) async throws -> (FileTextChunkLoader, TextReaderSnapshot) {
        try Task.checkCancellation()
        if let loader, let readerSnapshot, loaderEncodingID == wantedEncoding { return (loader, readerSnapshot) }
        if let old = loader {
            loader = nil
            await old.close()
            try Task.checkCancellation()
        }
        let (fresh, snapshot) = try await Self.open(
            selection, snapshot: readerSnapshot, encodingID: wantedEncoding,
            cache: selection.book.isSecretVault ? nil : Self.cache
        )
        if Task.isCancelled {
            await fresh.close()
            throw CancellationError()
        }
        loader = fresh
        readerSnapshot = snapshot
        loaderEncodingID = wantedEncoding
        return (fresh, snapshot)
    }

    private nonisolated static func open(
        _ selection: ReadingSelection, snapshot existingSnapshot: TextReaderSnapshot?, encodingID: String?,
        cache: TextChunkCache?
    ) async throws -> (FileTextChunkLoader, TextReaderSnapshot) {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let source: TextReaderSnapshot
            if let existingSnapshot {
                source = existingSnapshot
            } else if let access = selection.fileAccess {
                defer { withExtendedLifetime(access) {} }
                source = try CoordinatedFileRead.read(access.url) { input, _ in
                    guard let values = try? input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw TextLoadingError.fileUnavailable
                    }
                    return try TextReaderSnapshot(copying: input, isSecretVault: selection.book.isSecretVault)
                }
            } else {
                let file = try BookFileAccess.managedURL(for: selection.book)
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw TextLoadingError.fileUnavailable
                }
                source = try TextReaderSnapshot(copying: file, isSecretVault: selection.book.isSecretVault)
            }
            let loader = try FileTextChunkLoader(
                fileURL: source.url, encodingOverride: encodingID.flatMap(TextEncodingKind.init(rawValue:)),
                chunkSize: viewerChunkSize, cache: cache
            )
            return (loader, source)
        }
        let (loader, snapshot) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        if loader.fileSize == 0 {
            await loader.close()
            throw FileImportError.emptyFile
        }
        return (loader, snapshot)
    }

    private struct LoadedWindow: Sendable {
        var chunks: [TextChunk] = []
        var fileSize: UInt64 = 0
        var start: UInt64?
        var alignsStart = false
        var startsBefore: UInt64?
        var alignsEnd = true
    }

    private nonisolated static func loadWindow(
        from loader: FileTextChunkLoader, moving: Movement, current: TextViewerDocument?,
        offset: UInt64, blocks: Int, encoding: TextEncodingKind
    ) async throws -> LoadedWindow {
        let size = loader.fileSize
        switch moving {
        case .previous, .previousTo:
            guard let current else { return LoadedWindow(fileSize: size) }
            guard current.encoding == encoding else { throw TextLoadingError.readFailed }
            let end: UInt64
            if case let .previousTo(boundary) = moving { end = boundary } else { end = current.firstByteOffset }
            guard let last = try await loader.chunk(endingAt: end) else {
                return LoadedWindow(fileSize: size)
            }
            let chunks = try await backward(from: last, loader: loader, blocks: blocks)
            return LoadedWindow(chunks: chunks, fileSize: size, alignsStart: true, alignsEnd: false)
        case .next:
            guard let current else { return LoadedWindow(fileSize: size) }
            guard current.encoding == encoding else { throw TextLoadingError.readFailed }
            guard let first = try await loader.chunk(startingAt: current.nextWindowByteOffset) else {
                return LoadedWindow(fileSize: size)
            }
            let chunks = try await forward(from: first, loader: loader, blocks: blocks)
            return LoadedWindow(chunks: chunks, fileSize: size, start: current.nextWindowByteOffset)
        case let .continueForward(start), let .followSpeech(start), let .nextFrom(start):
            guard let current else { return LoadedWindow(fileSize: size) }
            guard current.encoding == encoding else { throw TextLoadingError.readFailed }
            guard let first = try await loader.chunk(startingAt: start) else { return LoadedWindow(fileSize: size) }
            let chunks = try await forward(from: first, loader: loader, blocks: blocks)
            return LoadedWindow(chunks: chunks, fileSize: size, start: start)
        case let .continueBackward(end, _):
            guard let current else { return LoadedWindow(fileSize: size) }
            guard current.encoding == encoding else { throw TextLoadingError.readFailed }
            guard let last = try await loader.chunk(endingAt: end) else { return LoadedWindow(fileSize: size) }
            let chunks = try await backward(from: last, loader: loader, blocks: blocks)
            guard let first = chunks.first, first.byteRange.lowerBound < current.firstByteOffset else {
                return try await loadWindow(
                    from: loader, moving: .previous, current: current, offset: offset, blocks: blocks,
                    encoding: encoding
                )
            }
            return LoadedWindow(
                chunks: chunks, fileSize: size, alignsStart: true, startsBefore: current.firstByteOffset,
                alignsEnd: false
            )
        case .initial, .seek:
            if offset == size {
                let last = try await loader.chunk(at: offset)
                let chunks = try await backward(from: last, loader: loader, blocks: blocks)
                return LoadedWindow(chunks: chunks, fileSize: size, alignsStart: true)
            }
            let first = try await loader.chunk(at: offset)
            return LoadedWindow(chunks: try await forward(from: first, loader: loader, blocks: blocks), fileSize: size)
        case .exact:
            assertionFailure("An indexed window request reached the provisional window loader.")
            throw TextLoadingError.readFailed
        }
    }

    private nonisolated static func loadExactWindow(
        from loader: FileTextChunkLoader, result: TextBackgroundPaginator.Result, start requestedStart: Int, open: Int,
        reflow: TextReflow.Plan, cleanup: TextDisplayTransform.Options, encoding: TextEncodingKind, wholeSpreads: Bool,
        readsLeadingContext: Bool
    ) async throws -> ([TextChunk], [SourceTextAnchor], TextViewerDocument) {
        let index = result.index
        let pages = index.pages
        var start = requestedStart
        var last = max(start, open)
        while last + 1 < pages.count, pages[last + 1].endByteOffset - pages[start].startByteOffset <= exactWindowBytes {
            last += 1
        }
        if wholeSpreads {
            let aligned = SpreadPaging.alignedWindow(firstPage: start, lastPage: last, bookPageCount: pages.count)
            start = aligned.lowerBound
            last = aligned.upperBound
        }
        let first = pages[start].startByteOffset
        let end = pages[last].endByteOffset
        guard let firstChunk = try await loader.chunk(startingAt: first) else { throw TextLoadingError.readFailed }
        var chunks = [firstChunk]
        while let tail = chunks.last, tail.byteRange.upperBound < end {
            try Task.checkCancellation()
            guard let next = try await loader.chunk(after: tail) else { break }
            chunks.append(next)
        }
        let window: TextDisplayWindow
        if result.cleanupSegments.isEmpty {
            window = try await TextDisplayWindow.read(
                loader: loader, reflow: reflow, from: first, to: end, layoutPageStart: pages[last].startByteOffset
            )
        } else {
            window = try await TextBackgroundPaginator.readCleanedWindow(
                from: loader, reflow: reflow, options: cleanup, segments: result.cleanupSegments, bytes: first..<end,
                layoutPageStart: pages[last].startByteOffset
            )
        }
        var leadingContext: [UInt16] = []
        if readsLeadingContext, start > 0 {
            let reach = UInt64(TextPageTypesetting.contextLimit * 8)
            var from = start - 1
            while from > 0, first - pages[from].startByteOffset < reach { from -= 1 }
            let lower = pages[from].startByteOffset
            let preceding: TextDisplayWindow
            if result.cleanupSegments.isEmpty {
                preceding = try await TextDisplayWindow.read(loader: loader, reflow: reflow, from: lower, to: first)
            } else {
                preceding = try await TextBackgroundPaginator.readCleanedWindow(
                    from: loader, reflow: reflow, options: cleanup, segments: result.cleanupSegments,
                    bytes: lower..<first, layoutPageStart: first
                )
            }
            leadingContext = Array(preceding.units.prefix(preceding.navigableCount))
        }
        let document = TextViewerDocument(
            window: window, encoding: encoding,
            exactPages: TextExactPages(
                typesetting: index.fingerprint.typesetting, firstPageIndex: start, bookPageCount: index.pageCount,
                ranges: pages[start...last].map { $0.startByteOffset..<$0.endByteOffset }
            ),
            leadingContext: leadingContext
        )
        let anchors = try SourceTextAnchors.read(chunks).filter { $0.id >= first && $0.id < end }
        return (chunks, anchors, document)
    }

    private nonisolated static func forward(
        from first: TextChunk, loader: FileTextChunkLoader, blocks: Int
    ) async throws -> [TextChunk] {
        var chunks = [first]
        var cursor = first
        while chunks.count < blocks {
            try Task.checkCancellation()
            guard let chunk = try await loader.chunk(after: cursor) else { break }
            chunks.append(chunk)
            cursor = chunk
        }
        return chunks
    }

    private nonisolated static func backward(
        from last: TextChunk, loader: FileTextChunkLoader, blocks: Int
    ) async throws -> [TextChunk] {
        var chunks = [last]
        var cursor = last
        while chunks.count < blocks {
            try Task.checkCancellation()
            guard let chunk = try await loader.chunk(before: cursor) else { break }
            chunks.append(chunk)
            cursor = chunk
        }
        return chunks.reversed()
    }

    private nonisolated static func readDisplay(
        _ window: LoadedWindow, from loader: FileTextChunkLoader, snapshot: TextReaderSnapshot, contentStart: UInt64,
        reflow: TextReflow.Plan, cleanup: TextDisplayTransform.Options, encoding: TextEncodingKind,
        offsetCache: TextChunkOffsetCache?
    ) async throws -> ([SourceTextAnchor], TextViewerDocument) {
        var display = try TextViewerDocument.provisionalWindow(
            chunks: window.chunks, snapshot: snapshot, contentStart: contentStart, fileSize: window.fileSize,
            startingAt: window.start, alignsStart: window.alignsStart, startingBefore: window.startsBefore,
            alignsEnd: window.alignsEnd, offsetCache: offsetCache
        )
        if reflow != .preserve, display.firstByte < display.endByte {
            display = try await TextDisplayWindow.read(
                loader: loader, reflow: reflow, from: display.firstByte, to: display.endByte
            )
        }
        let document = TextViewerDocument(
            window: display.applying(cleanup, anchorBounds: display.beginsParagraph),
            encoding: window.chunks.first?.encoding ?? encoding
        )
        let anchors = try SourceTextAnchors.read(window.chunks).filter {
            $0.id >= document.firstByteOffset && $0.id < document.nextWindowByteOffset
        }
        return (anchors, document)
    }

    private func showPosition(_ offset: UInt64) {
        withMutation(keyPath: \.byteOffset) { saveLifecycle.show(offset) }
    }

    private func setPosition(_ offset: UInt64, immediately: Bool = false) {
        guard fileSize > 0, fileReplacement != .recoveryPending else { return }
        let next = min(offset, fileSize)
        guard next != byteOffset else {
            if immediately && saveLifecycle.pending != nil { flushProgress() }
            return
        }
        showPosition(next)
        let progress = ReadingProgress(bookID: selection.id, byteOffset: next, fraction: fraction)
        handleSaveEvent(.changed(
            progress, at: next, now: saveWork.now, isForeground: saveWork.isForeground,
            immediately: immediately || progress.isFinished(format: .plainText, fileSize: fileSize)
        ))
    }

    private static func message(for error: Error) -> String {
        switch error {
        case TextLoadingError.fileUnavailable:
            return String(localized: "서재 파일을 찾을 수 없거나 열 수 없어요. 파일 앱에서 삭제했다면 다시 가져와 주세요.")
        case TextLoadingError.decoderUnavailable(let kind):
            return String(localized: "\(kind.displayName)로 열 수 없어요. 읽기 설정에서 다른 인코딩을 선택해 주세요.")
        case let error as FileImportError:
            return error.errorDescription ?? String(localized: "파일을 열 수 없어요.")
        case LibraryStoreError.textRecoveryPending:
            return LibraryStoreError.textRecoveryPending.errorDescription ?? String(localized: "파일 변환을 마무리하지 못했어요.")
        default:
            return String(localized: "문서를 읽지 못했어요. 다시 시도하거나 원본 파일을 가져와 주세요.")
        }
    }
}

extension TextViewerViewModel {
    func translationParagraphs(maxCharacters: Int) -> [String] {
        guard canNavigate, let document, !document.text.isEmpty else { return [] }
        let anchor = visibleOffset ?? byteOffset
        let text = document.text as NSString
        let start = document.contains(anchor) ? min(document.characterIndex(atOrAfter: anchor), text.length) : 0
        var location = text.paragraphRange(for: NSRange(location: start, length: 0)).location
        var paragraphs: [String] = []
        var total = 0
        while location < text.length, total < maxCharacters {
            let range = text.paragraphRange(for: NSRange(location: location, length: 0))
            guard range.length > 0 else { break }
            let paragraph = text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if !paragraph.isEmpty {
                paragraphs.append(paragraph)
                total += paragraph.count
            }
            location = NSMaxRange(range)
        }
        return paragraphs
    }
}
