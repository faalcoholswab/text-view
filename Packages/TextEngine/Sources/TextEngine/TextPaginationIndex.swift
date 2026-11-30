import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The typesetting values a page cutter consumes, exactly as it consumes them: the resolved font
/// and point size, paragraph values in points and the page's text area to the bit.
public struct TextPageTypesettingKey: Sendable, Hashable, Codable {
    /// Which cutter measures pages, such as TextKit lines or Core Text vertical columns.
    public var cutter: String
    public var pageWidth: Double
    public var pageHeight: Double
    /// The resolved font's PostScript name and point size (after Dynamic Type scaling).
    public var fontName: String
    public var fontSize: Double
    public var lineHeightMultiple: Double
    /// Kerning in points; 0 leaves the font's own kerning.
    public var kern: Double
    public var paragraphSpacing: Double
    /// The first-line head indent in points.
    public var firstLineIndent: Double
    /// The text alignment as applied (a platform raw value).
    public var alignment: Int
    public var hyphenationFactor: Double
    /// Extra points after each word-separating space, on top of `kern`; 0 adds none.
    public var wordSpacing: Double

    public init(
        cutter: String, pageWidth: Double, pageHeight: Double, fontName: String, fontSize: Double,
        lineHeightMultiple: Double, kern: Double, paragraphSpacing: Double, firstLineIndent: Double,
        alignment: Int, hyphenationFactor: Double, wordSpacing: Double = 0
    ) {
        self.wordSpacing = wordSpacing
        self.cutter = cutter
        self.pageWidth = pageWidth
        self.pageHeight = pageHeight
        self.fontName = fontName
        self.fontSize = fontSize
        self.lineHeightMultiple = lineHeightMultiple
        self.kern = kern
        self.paragraphSpacing = paragraphSpacing
        self.firstLineIndent = firstLineIndent
        self.alignment = alignment
        self.hyphenationFactor = hyphenationFactor
    }
}

/// Everything a page cut depends on. Its `cacheKey` is a SHA-256 of a canonical description, so it
/// is stable across launches and processes (unlike `Hasher`, which is seeded per process).
public struct TextPaginationFingerprint: Sendable, Hashable, Codable {
    /// Bump when the paginator's cutting rules change, so older indexes stop matching.
    public static let formatVersion = 3

    /// The library book the file belongs to, so a book's indexes can be dropped together.
    public var documentID: String
    public var fileSize: UInt64
    /// A hash of the exact bytes that were cut.
    public var contentIdentity: String
    public var encodingID: String
    /// The reflow plan applied to the display text.
    public var lineBreakMode: String
    public var typesetting: TextPageTypesettingKey
    /// The OS build: a text-system update may typeset the same text differently.
    public var osVersionSalt: String

    public init(
        documentID: String, fileSize: UInt64, contentIdentity: String, encodingID: String,
        lineBreakMode: String, typesetting: TextPageTypesettingKey, osVersionSalt: String
    ) {
        self.documentID = documentID
        self.fileSize = fileSize
        self.contentIdentity = contentIdentity
        self.encodingID = encodingID
        self.lineBreakMode = lineBreakMode
        self.typesetting = typesetting
        self.osVersionSalt = osVersionSalt
    }

    /// Length-prefixed fields and exact double bit patterns: no locale, no ambiguity between fields.
    public var canonicalDescription: String {
        var out = "v=\(Self.formatVersion);"
        func add(_ name: String, _ value: String) { out += "\(name)=\(value.utf8.count):\(value);" }
        func add(_ name: String, _ value: Double) { add(name, String(value.bitPattern, radix: 16)) }
        add("doc", documentID)
        add("size", String(fileSize))
        add("content", contentIdentity)
        add("enc", encodingID)
        add("breaks", lineBreakMode)
        add("cutter", typesetting.cutter)
        add("w", typesetting.pageWidth)
        add("h", typesetting.pageHeight)
        add("font", typesetting.fontName)
        add("pt", typesetting.fontSize)
        add("lh", typesetting.lineHeightMultiple)
        add("kern", typesetting.kern)
        add("ps", typesetting.paragraphSpacing)
        add("indent", typesetting.firstLineIndent)
        add("align", String(typesetting.alignment))
        add("hyph", typesetting.hyphenationFactor)
        // Only when set, so indexes cut without word spacing keep their keys.
        if typesetting.wordSpacing != 0 { add("ws", typesetting.wordSpacing) }
        add("os", osVersionSalt)
        return out
    }

    public var cacheKey: String { TextSHA256.hexDigest(of: canonicalDescription.utf8) }
}

/// One page of the whole file: source bytes `startByteOffset..<endByteOffset`.
public struct TextPageCheckpoint: Sendable, Hashable, Codable {
    public let pageIndex: Int
    public let startByteOffset: UInt64
    public let endByteOffset: UInt64

    public init(pageIndex: Int, startByteOffset: UInt64, endByteOffset: UInt64) {
        self.pageIndex = pageIndex
        self.startByteOffset = startByteOffset
        self.endByteOffset = endByteOffset
    }
}

/// The exact page cut of a whole file for one fingerprint. Pages are contiguous: each ends where
/// the next starts, the first starts at the content start and a complete index ends at the file size.
public struct TextPaginationIndex: Sendable, Equatable {
    public let fingerprint: TextPaginationFingerprint
    public let fileSize: UInt64
    private var resolvedContentStart: UInt64?
    public private(set) var pages: [TextPageCheckpoint]
    public private(set) var isComplete: Bool
    var resumeUnits: Int?

    /// An omitted content start lets the first page begin at zero or after a possible BOM.
    public init(
        fingerprint: TextPaginationFingerprint, fileSize: UInt64, pages: [TextPageCheckpoint] = [],
        isComplete: Bool = false, contentStartByteOffset: UInt64? = nil
    ) {
        self.fingerprint = fingerprint
        self.fileSize = fileSize
        self.resolvedContentStart = contentStartByteOffset
        self.pages = pages
        self.isComplete = false
        if resolvedContentStart == nil, let start = pages.first?.startByteOffset, Self.canInferContentStart(start) {
            resolvedContentStart = start
        }
        if isComplete { markComplete() }
    }

    public var contentStartByteOffset: UInt64 { resolvedContentStart ?? 0 }
    public var pageCount: Int { pages.count }

    private static func canInferContentStart(_ offset: UInt64) -> Bool {
        offset == 0 || (2...4).contains(offset)
    }

    /// Appends the page after the last one, ignoring a page that would break contiguity.
    public mutating func append(startByteOffset: UInt64, endByteOffset: UInt64) {
        let expectedStart = pages.last?.endByteOffset ?? resolvedContentStart
        guard !isComplete, startByteOffset < endByteOffset, endByteOffset <= fileSize,
              expectedStart.map({ $0 == startByteOffset }) ?? Self.canInferContentStart(startByteOffset) else { return }
        if pages.isEmpty { resolvedContentStart = startByteOffset }
        pages.append(TextPageCheckpoint(pageIndex: pages.count, startByteOffset: startByteOffset, endByteOffset: endByteOffset))
    }

    public mutating func markComplete() {
        let contentStart = contentStartByteOffset
        var end = contentStart
        for page in pages {
            guard page.startByteOffset == end, page.startByteOffset < page.endByteOffset else { return }
            end = page.endByteOffset
        }
        guard end == fileSize else { return }
        resolvedContentStart = contentStart
        isComplete = true
        resumeUnits = nil
    }

    /// The page holding `offset`: the last page starting at or before it. Offsets before the first
    /// page (a BOM) are on the first page and offsets at or past the end on the last. Nil when empty.
    public func pageIndex(forByteOffset offset: UInt64) -> Int? {
        guard !pages.isEmpty else { return nil }
        var low = 0
        var high = pages.count
        while low < high {
            let mid = low + (high - low) / 2
            if pages[mid].startByteOffset <= offset { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    public func page(forByteOffset offset: UInt64) -> TextPageCheckpoint? {
        pageIndex(forByteOffset: offset).map { pages[$0] }
    }

    // MARK: Encoding

    private static let magic: [UInt8] = Array("TPX2".utf8)
    private static let legacyMagic: [UInt8] = Array("TPX1".utf8)
    private static let digestLength = 32

    /// A compact binary form ending in a SHA-256 of everything before it.
    public func encoded() -> Data {
        var bytes = resolvedContentStart == nil ? Self.legacyMagic : Self.magic
        func put32(_ value: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) } }
        func put64(_ value: UInt64) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) } }
        let description = Array(fingerprint.canonicalDescription.utf8)
        put32(UInt32(TextPaginationFingerprint.formatVersion))
        put32(UInt32(description.count))
        bytes += description
        put64(fileSize)
        if let resolvedContentStart { put64(resolvedContentStart) }
        bytes.append(isComplete ? 1 : (resumeUnits == nil ? 0 : 2))
        put64(UInt64(pages.count))
        bytes.reserveCapacity(bytes.count + pages.count * 16 + Self.digestLength)
        for page in pages {
            put64(page.startByteOffset)
            put64(page.endByteOffset)
        }
        if let resumeUnits { put64(UInt64(resumeUnits)) }
        var hash = TextSHA256()
        hash.update(bytes)
        bytes += hash.finalize()
        return Data(bytes)
    }

    /// Decodes a snapshot or the last committed checkpoint for this fingerprint.
    public init?(decoding data: Data, expecting fingerprint: TextPaginationFingerprint) {
        self.init(decoding: data, expecting: fingerprint, onCheckpointRecovery: nil)
    }

    fileprivate init?(
        decoding data: Data, expecting fingerprint: TextPaginationFingerprint, onCheckpointRecovery: ((UInt64) -> Void)?
    ) {
        let bytes = [UInt8](data)
        if bytes.starts(with: TextPaginationCheckpointFile.magic) {
            guard let checkpoint = TextPaginationCheckpointFile.decode(
                bytes, expecting: fingerprint, onRecovery: onCheckpointRecovery
            ) else { return nil }
            self = checkpoint
            return
        }
        let hasContentStart = bytes.starts(with: Self.magic)
        guard bytes.count >= Self.magic.count + 4 + 4 + 8 + 1 + 8 + Self.digestLength,
              hasContentStart || bytes.starts(with: Self.legacyMagic) else { return nil }
        let body = bytes.count - Self.digestLength
        var hash = TextSHA256()
        hash.update(bytes[..<body])
        guard hash.finalize() == Array(bytes[body...]) else { return nil }
        var cursor = Self.magic.count
        func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, body - cursor >= count else { return nil }
            defer { cursor += count }
            return bytes[cursor..<(cursor + count)]
        }
        func get64() -> UInt64? { take(8).map { $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } } }
        func get32() -> UInt32? { take(4).map { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } } }
        guard get32() == UInt32(TextPaginationFingerprint.formatVersion),
              let descriptionLength = get32(), let description = take(Int(descriptionLength)),
              String(decoding: description, as: UTF8.self) == fingerprint.canonicalDescription,
              let fileSize = get64(), fileSize == fingerprint.fileSize else { return nil }
        let declaredStart = hasContentStart ? get64() : nil
        guard declaredStart.map({ $0 <= fileSize }) ?? !hasContentStart,
              let state = take(1)?.first, state <= 2,
              let count = get64(), count <= UInt64((body - cursor) / 16),
              UInt64(body - cursor) == count * 16 + (state == 2 ? 8 : 0) else { return nil }
        var pages: [TextPageCheckpoint] = []
        pages.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            guard let start = get64(), let end = get64(), start < end, end <= fileSize else { return nil }
            if let expectedStart = pages.last?.endByteOffset ?? declaredStart {
                guard start == expectedStart else { return nil }
            } else {
                // TPX1 can only infer the first byte from a possible BOM length.
                guard Self.canInferContentStart(start) else { return nil }
            }
            pages.append(TextPageCheckpoint(pageIndex: index, startByteOffset: start, endByteOffset: end))
        }
        let contentStart = declaredStart ?? pages.first?.startByteOffset ?? 0
        let isComplete = state == 1
        if isComplete { guard (pages.last?.endByteOffset ?? contentStart) == fileSize else { return nil } }
        self.init(
            fingerprint: fingerprint, fileSize: fileSize, pages: pages, isComplete: isComplete,
            contentStartByteOffset: declaredStart
        )
        if state == 2 {
            guard let last = pages.last, last.endByteOffset < fileSize, let units = get64(),
                  units >= count, units <= last.endByteOffset, let resumeUnits = Int(exactly: units) else { return nil }
            self.resumeUnits = resumeUnits
        }
    }
}

private struct TextPaginationCheckpointFile {
    static let magic = Array("TPC1".utf8)
    private static let headerSize = magic.count + 32 + 8
    private static let progressSize = 3 * 8 + 2 * 32
    static let pagesOffset = headerSize + 2 * progressSize

    struct Progress {
        let slot: Int
        let pageCount: Int
        let end: UInt64
        let resumeUnits: Int
        let digest: [UInt8]
    }

    let header: [UInt8]
    let contentStart: UInt64
    let progress: Progress
    private let earlierProgress: Progress?

    static func fileLength(pageCount: Int) -> UInt64 {
        UInt64(pagesOffset) + UInt64(pageCount) * 8
    }

    private static func encode(_ value: UInt64, into bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
    }

    private static func read64(_ bytes: [UInt8], at start: Int) -> UInt64 {
        bytes[start..<(start + 8)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func digest(_ seed: [UInt8], adding bytes: ArraySlice<UInt8>) -> [UInt8] {
        var hash = TextSHA256()
        hash.update(seed)
        hash.update(bytes)
        return hash.finalize()
    }

    private init(index: TextPaginationIndex) {
        var header = Self.magic + TextSHA256.digest(of: index.fingerprint.canonicalDescription.utf8)
        let contentStart = index.contentStartByteOffset
        Self.encode(contentStart, into: &header)
        self.header = header
        self.contentStart = contentStart
        progress = Progress(slot: 1, pageCount: 0, end: contentStart, resumeUnits: 0, digest: TextSHA256.digest(of: header))
        earlierProgress = nil
    }

    init?(prefix: [UInt8], length: UInt64, expecting fingerprint: TextPaginationFingerprint) {
        let key = TextSHA256.digest(of: fingerprint.canonicalDescription.utf8)
        guard prefix.count >= Self.pagesOffset, length >= UInt64(Self.pagesOffset),
              prefix.starts(with: Self.magic + key) else { return nil }
        let header = Array(prefix.prefix(Self.headerSize))
        let contentStart = Self.read64(prefix, at: Self.headerSize - 8)
        var latest: Progress?
        var earlier: Progress?
        // Each commit replaces the older slot. A torn update leaves the previous slot readable.
        for slot in 0..<2 {
            let start = Self.headerSize + slot * Self.progressSize
            let bodyEnd = start + Self.progressSize - 32
            let count = Self.read64(prefix, at: start)
            let end = Self.read64(prefix, at: start + 8)
            let units = Self.read64(prefix, at: start + 16)
            guard count > 0, count <= (length - UInt64(Self.pagesOffset)) / 8,
                  let pageCount = Int(exactly: count),
                  end > contentStart, end < fingerprint.fileSize, count <= end - contentStart,
                  units >= count, units <= end, let resumeUnits = Int(exactly: units),
                  Self.digest(header, adding: prefix[start..<bodyEnd]) == Array(prefix[bodyEnd..<(bodyEnd + 32)]) else { continue }
            let candidate = Progress(
                slot: slot, pageCount: pageCount, end: end, resumeUnits: resumeUnits,
                digest: Array(prefix[(start + 24)..<bodyEnd])
            )
            if let latest, latest.pageCount >= candidate.pageCount {
                earlier = candidate
            } else {
                earlier = latest
                latest = candidate
            }
        }
        guard let latest else { return nil }
        self.header = header
        self.contentStart = contentStart
        self.progress = latest
        earlierProgress = earlier
    }

    func update(for index: TextPaginationIndex) -> (pages: Data, commit: Data, commitOffset: UInt64)? {
        guard index.contentStartByteOffset == contentStart, index.pageCount > progress.pageCount,
              let units = index.resumeUnits, units >= max(progress.resumeUnits, index.pageCount) else { return nil }
        var pages: [UInt8] = []
        pages.reserveCapacity((index.pageCount - progress.pageCount) * 8)
        var end = progress.end
        // Continue the digest chain without rereading the saved page records.
        var checksum = progress.digest
        for page in index.pages[progress.pageCount...] {
            guard page.startByteOffset == end, page.endByteOffset > end, page.endByteOffset < index.fileSize else { return nil }
            end = page.endByteOffset
            Self.encode(end, into: &pages)
            checksum = Self.digest(checksum, adding: pages.suffix(8))
        }
        guard UInt64(units) <= end else { return nil }

        var commit: [UInt8] = []
        Self.encode(UInt64(index.pageCount), into: &commit)
        Self.encode(end, into: &commit)
        Self.encode(UInt64(units), into: &commit)
        commit += checksum
        commit += Self.digest(header, adding: commit[...])
        let slot = 1 - progress.slot
        return (Data(pages), Data(commit), UInt64(Self.headerSize + slot * Self.progressSize))
    }

    static func encoded(_ index: TextPaginationIndex) -> Data? {
        let file = Self(index: index)
        guard let update = file.update(for: index) else { return nil }
        return Data(file.header) + update.commit + Data(repeating: 0, count: Self.progressSize) + update.pages
    }

    static func decode(
        _ bytes: [UInt8], expecting fingerprint: TextPaginationFingerprint, onRecovery: ((UInt64) -> Void)?
    ) -> TextPaginationIndex? {
        guard let file = Self(prefix: bytes, length: UInt64(bytes.count), expecting: fingerprint) else { return nil }
        if let index = file.decodePages(bytes, fingerprint: fingerprint, progress: file.progress) { return index }
        guard let earlier = file.earlierProgress,
              let index = file.decodePages(bytes, fingerprint: fingerprint, progress: earlier) else { return nil }
        onRecovery?(Self.fileLength(pageCount: earlier.pageCount))
        return index
    }

    private func decodePages(
        _ bytes: [UInt8], fingerprint: TextPaginationFingerprint, progress: Progress
    ) -> TextPaginationIndex? {
        var index = TextPaginationIndex(
            fingerprint: fingerprint, fileSize: fingerprint.fileSize, contentStartByteOffset: contentStart
        )
        var start = contentStart
        var checksum = TextSHA256.digest(of: header)
        for cursor in stride(from: Self.pagesOffset, to: Int(Self.fileLength(pageCount: progress.pageCount)), by: 8) {
            let end = Self.read64(bytes, at: cursor)
            guard end > start, end <= progress.end else { return nil }
            checksum = Self.digest(checksum, adding: bytes[cursor..<(cursor + 8)])
            index.append(startByteOffset: start, endByteOffset: end)
            start = end
        }
        guard start == progress.end, checksum == progress.digest else { return nil }
        index.resumeUnits = progress.resumeUnits
        return index
    }
}

/// Derived TXT data on disk, evicted least recently used first once the directory exceeds
/// `sizeLimit` bytes. Damaged or mismatched files read as a miss and are removed.
public final class TextPaginationCache: @unchecked Sendable {
    public static let defaultSizeLimit = 16 * 1024 * 1024
    private static let fileExtension = "tpx"
    private static let chapterExtension = "tcx"
    private static let stagingExtension = "tmp"

    private static var writeProtection: Data.WritingOptions {
        #if os(iOS)
        return .completeFileProtectionUntilFirstUserAuthentication
        #else
        return []
        #endif
    }

    /// Every instance for a directory shares its publication state and disk serialization.
    private final class State: @unchecked Sendable {
        let scope = UUID()
        let disk = NSRecursiveLock()
        let tokens = NSLock()
        var staging: [String: String] = [:] // Staging name to document ID; guarded by disk.
        var epochs: [String: UInt64] = [:]
        var globalEpoch: UInt64 = 0
        var liveTokens: Set<UUID> = []
        var checkpointIOBytes: UInt64 = 0
        var readerEpochs: [String: UInt64] = [:]
        var transitions: [UUID: Set<String>] = [:]
        var vaultDocuments: Set<String> = []
    }

    private final class DirectoryStates: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [String: State] = [:]

        func state(for path: String) -> State {
            lock.withLock {
                if let state = states[path] { return state }
                let state = State()
                states[path] = state
                return state
            }
        }
    }

    private static let directoryStates = DirectoryStates()

    public let directory: URL
    public let sizeLimit: Int
    private let now: @Sendable () -> Date
    private let state: State

    public init(directory: URL, sizeLimit: Int = TextPaginationCache.defaultSizeLimit, now: @escaping @Sendable () -> Date = { Date() }) {
        // Resolve the trusted parent (e.g. the system's /var alias), never the cache leaf.
        let directory = directory.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(directory.lastPathComponent, isDirectory: false)
        self.directory = directory
        self.sizeLimit = max(0, sizeLimit)
        self.now = now
        state = Self.directoryStates.state(for: directory.path)
    }

    public func fileURL(for fingerprint: TextPaginationFingerprint) -> URL {
        fileURL(documentID: fingerprint.documentID, key: fingerprint.cacheKey, extension: Self.fileExtension)
    }

    private func fileURL(documentID: String, key: String, extension fileExtension: String) -> URL {
        directory.appendingPathComponent("\(Self.safeName(documentID))_\(key).\(fileExtension)")
    }

    public func load(_ fingerprint: TextPaginationFingerprint) -> TextPaginationIndex? {
        state.disk.withLock { loadIndexLocked(fingerprint, accepting: \.isComplete) }
    }

    public func load(_ fingerprint: TextPaginationFingerprint, token: PublicationToken) -> TextPaginationIndex? {
        loadForPagination(fingerprint, token: token, accepting: \.isComplete)
    }

    /// Returns a complete index, or the resumable prefix of an unfinished one.
    public func loadForPagination(_ fingerprint: TextPaginationFingerprint, token: PublicationToken) -> TextPaginationIndex? {
        loadForPagination(fingerprint, token: token) { $0.isComplete || $0.resumeUnits != nil }
    }

    private func loadForPagination(
        _ fingerprint: TextPaginationFingerprint, token: PublicationToken, accepting: (TextPaginationIndex) -> Bool
    ) -> TextPaginationIndex? {
        state.disk.withLock {
            guard token.documentID == fingerprint.documentID,
                  state.tokens.withLock({ isLive(token) }) else { return nil }
            return loadIndexLocked(fingerprint, accepting: accepting)
        }
    }

    private func loadIndexLocked(
        _ fingerprint: TextPaginationFingerprint, countingCheckpointIO: Bool = false, accepting: (TextPaginationIndex) -> Bool
    ) -> TextPaginationIndex? {
        let url = fileURL(for: fingerprint)
        guard let index = loadLocked(at: url, decode: { data, info in
            if countingCheckpointIO { state.checkpointIOBytes &+= UInt64(data.count) }
            return TextPaginationIndex(decoding: data, expecting: fingerprint, onCheckpointRecovery: { length in
                Self.trimDamagedCheckpointTail(at: url, length: length, matching: info)
            })
        }), accepting(index) else { return nil }
        return index
    }

    private static func trimDamagedCheckpointTail(at url: URL, length: UInt64, matching original: stat) {
        guard let fd = url.withUnsafeFileSystemRepresentation({ $0.map { open($0, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } }),
              fd >= 0 else { return }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == original.st_dev, info.st_ino == original.st_ino,
              info.st_size == original.st_size, let end = off_t(exactly: length), end < info.st_size else { return }
        // Keep the rejected commit outside the file so the next append uses the recovered prefix.
        _ = ftruncate(fd, end)
    }

    public func loadChapters(_ key: TextChapterCacheKey, token: PublicationToken) -> TextChapterDetection? {
        state.disk.withLock {
            guard token.documentID == key.documentID, state.tokens.withLock({ isLive(token) }) else { return nil }
            return loadLocked(at: chapterURL(key)) { data, _ in
                guard let entry = try? JSONDecoder().decode(TextChapterCacheKey.Entry.self, from: data),
                      entry.digest == key.digest else { return nil }
                return entry.detection
            }
        }
    }

    private func chapterURL(_ key: TextChapterCacheKey) -> URL {
        fileURL(documentID: key.documentID, key: key.digest, extension: Self.chapterExtension)
    }

    private func loadLocked<Value>(at url: URL, decode: (Data, stat) -> Value?) -> Value? {
        guard (try? directoryExists()) == true else { return nil }
        guard let fd = url.withUnsafeFileSystemRepresentation({ $0.map { open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } }),
              fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let data = try? (file.readToEnd() ?? Data()) else { return nil }
        guard let value = decode(data, info) else {
            try? unlinkIfPresent(url)
            return nil
        }
        touch(url)
        return value
    }

    /// Taken before computing derived data. A purge or revocation prevents publication; an
    /// operation can store checkpoints until its token is consumed by a final result.
    public struct PublicationToken: Sendable, Equatable {
        fileprivate let documentID: String
        fileprivate let epoch: UInt64
        fileprivate let globalEpoch: UInt64
        fileprivate let serial: UUID
    }

    /// A public reader takes this before opening its snapshot, not for each pagination job.
    public struct ReaderLease: Sendable {
        fileprivate let documentID: String
        fileprivate let epoch: UInt64
        fileprivate let scope: UUID
    }

    public struct VaultTransition: Sendable {
        fileprivate let id: UUID
    }

    public func readerLease(documentID: String) -> ReaderLease? {
        state.tokens.withLock {
            guard !isFenced(documentID) else { return nil }
            return ReaderLease(documentID: documentID, epoch: state.readerEpochs[documentID, default: 0], scope: state.scope)
        }
    }

    public func beginVaultTransition(documentIDs: Set<String>) -> VaultTransition {
        state.tokens.withLock {
            let transition = VaultTransition(id: UUID())
            state.transitions[transition.id] = documentIDs
            for id in documentIDs {
                state.readerEpochs[id, default: 0] &+= 1
                state.epochs[id, default: 0] &+= 1
            }
            return transition
        }
    }

    /// Keep only committed IDs fenced; readers predating the attempt never regain their lease.
    public func endVaultTransition(_ transition: VaultTransition, movedDocumentIDs: Set<String>) {
        state.tokens.withLock {
            guard let reserved = state.transitions.removeValue(forKey: transition.id) else { return }
            state.vaultDocuments.formUnion(reserved.intersection(movedDocumentIDs))
        }
    }

    public func leaveVault(documentIDs: Set<String>) {
        state.tokens.withLock { state.vaultDocuments.subtract(documentIDs) }
    }

    public func publicationToken(for lease: ReaderLease) -> PublicationToken? {
        state.tokens.withLock {
            guard lease.scope == state.scope, lease.epoch == state.readerEpochs[lease.documentID, default: 0],
                  !isFenced(lease.documentID) else { return nil }
            return makeToken(documentID: lease.documentID)
        }
    }

    public func publicationToken(documentID: String) -> PublicationToken {
        state.tokens.withLock { makeToken(documentID: documentID) }
    }

    /// Call with the token lock held.
    private func makeToken(documentID: String) -> PublicationToken {
        let serial = UUID()
        if !isFenced(documentID) { state.liveTokens.insert(serial) }
        return PublicationToken(
            documentID: documentID, epoch: state.epochs[documentID, default: 0], globalEpoch: state.globalEpoch, serial: serial
        )
    }

    /// Ends `token`: a store with it afterwards publishes nothing. A cancelled job's index
    /// is either already published or never is. Revoking twice is harmless.
    public func revoke(_ token: PublicationToken) {
        state.tokens.withLock { _ = state.liveTokens.remove(token.serial) }
    }

    /// Written to a temporary file and renamed over the old one, so a reader never sees half a file.
    public func store(_ index: TextPaginationIndex) throws {
        try store(index, token: publicationToken(documentID: index.fingerprint.documentID))
    }

    /// `store(_:)` unless the index's document was purged after `token` was taken or the token was
    /// revoked. Revalidates at the atomic rename so revoking during encoding or writing wins.
    /// Returns whether the index was stored.
    @discardableResult
    public func store(_ index: TextPaginationIndex, token: PublicationToken) throws -> Bool {
        try store(index, token: token, writeStaging: Self.writeStaging)
    }

    func store(
        _ index: TextPaginationIndex, token: PublicationToken, writeStaging: (Data, URL) throws -> Void
    ) throws -> Bool {
        guard index.isComplete else { revoke(token); return false }
        return try store(
            documentID: index.fingerprint.documentID, at: fileURL(for: index.fingerprint), token: token,
            consumeToken: true, encode: index.encoded, writeStaging: writeStaging
        )
    }

    /// Persists each advancing, resumable prefix by writing only newly added pages.
    @discardableResult
    public func storeCheckpoint(_ index: TextPaginationIndex, token: PublicationToken) throws -> Bool {
        guard !index.isComplete, index.resumeUnits != nil, index.pageCount > 0, index.fileSize == index.fingerprint.fileSize,
              sizeLimit >= TextPaginationCheckpointFile.pagesOffset,
              index.pageCount <= (sizeLimit - TextPaginationCheckpointFile.pagesOffset) / 8 else { return false }
        return try state.disk.withLock {
            let fingerprint = index.fingerprint
            guard token.documentID == fingerprint.documentID,
                  state.tokens.withLock({ isLive(token) }) else { return false }
            let url = fileURL(for: fingerprint)
            if let stored = try advanceCheckpoint(index, at: url, token: token) { return stored }
            let previous = loadIndexLocked(fingerprint, countingCheckpointIO: true) { $0.isComplete || $0.resumeUnits != nil }
            if let previous, previous.isComplete || previous.pageCount >= index.pageCount { return false }
            guard let data = TextPaginationCheckpointFile.encoded(index) else { return false }
            return try store(documentID: fingerprint.documentID, at: url, token: token, consumeToken: false, encode: {
                data
            }, writeStaging: { data, staged in
                state.checkpointIOBytes &+= UInt64(data.count)
                try Self.writeStaging(data, staged)
            })
        }
    }

    private func advanceCheckpoint(_ index: TextPaginationIndex, at url: URL, token: PublicationToken) throws -> Bool? {
        guard try directoryExists(),
              let fd = url.withUnsafeFileSystemRepresentation({ $0.map { open($0, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } }),
              fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let prefix = try file.read(upToCount: TextPaginationCheckpointFile.pagesOffset) else { return nil }
        state.checkpointIOBytes &+= UInt64(prefix.count)
        let length = UInt64(clamping: info.st_size)
        guard let saved = TextPaginationCheckpointFile(
            prefix: [UInt8](prefix), length: length, expecting: index.fingerprint
        ) else { return nil }
        guard index.pageCount > saved.progress.pageCount else { return false }
        guard let update = saved.update(for: index) else { return nil }
        let previousLength = TextPaginationCheckpointFile.fileLength(pageCount: saved.progress.pageCount)
        var published = false
        defer { if !published { try? file.truncate(atOffset: previousLength) } }
        try file.seek(toOffset: previousLength)
        state.checkpointIOBytes &+= UInt64(update.pages.count)
        try file.write(contentsOf: update.pages)
        let newLength = TextPaginationCheckpointFile.fileLength(pageCount: index.pageCount)
        if length > newLength { try file.truncate(atOffset: newLength) }
        var current = stat()
        guard try directoryExists(), lstat(url.path, &current) == 0,
              info.st_dev == current.st_dev, info.st_ino == current.st_ino else { return false }
        published = try state.tokens.withLock {
            guard isLive(token) else { return false }
            try file.seek(toOffset: update.commitOffset)
            state.checkpointIOBytes &+= UInt64(update.commit.count)
            try file.write(contentsOf: update.commit)
            return true
        }
        if published {
            touch(url)
            trimLocked()
        }
        return published
    }

    var checkpointIOBytes: UInt64 {
        state.disk.withLock { state.checkpointIOBytes }
    }

    @discardableResult
    public func storeChapters(
        _ detection: TextChapterDetection, for key: TextChapterCacheKey, token: PublicationToken
    ) throws -> Bool {
        try store(documentID: key.documentID, at: chapterURL(key), token: token, consumeToken: true, encode: {
            try JSONEncoder().encode(TextChapterCacheKey.Entry(digest: key.digest, detection: detection))
        }, writeStaging: Self.writeStaging)
    }

    private static func writeStaging(_ data: Data, _ url: URL) throws {
        try data.write(to: url, options: writeProtection.union(.withoutOverwriting))
    }

    private func store(
        documentID: String, at url: URL, token: PublicationToken, consumeToken: Bool,
        encode: () throws -> Data, writeStaging: (Data, URL) throws -> Void
    ) throws -> Bool {
        state.disk.lock()
        defer { state.disk.unlock() }
        defer { if consumeToken { revoke(token) } }
        guard token.documentID == documentID,
              state.tokens.withLock({ isLive(token) }) else { return false }
        if try !directoryExists() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard try directoryExists() else { throw POSIXError(.ENOENT) }
        }
        let stagingName = UUID().uuidString + "." + Self.stagingExtension
        let staged = directory.appendingPathComponent(stagingName)
        state.staging[stagingName] = token.documentID
        defer {
            try? unlinkIfPresent(staged)
            state.staging.removeValue(forKey: stagingName)
        }
        try writeStaging(encode(), staged)
        guard try directoryExists() else { throw POSIXError(.ENOENT) }
        let published = try state.tokens.withLock {
            guard isLive(token) else { return false }
            // The destination is in the same directory, so rename atomically replaces it.
            try staged.withUnsafeFileSystemRepresentation { source in
                try url.withUnsafeFileSystemRepresentation { destination in
                    guard let source, let destination else { throw POSIXError(.EINVAL) }
                    guard rename(source, destination) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
            if consumeToken { state.liveTokens.remove(token.serial) }
            return true
        }
        guard published else { return false }
        touch(url)
        trimLocked()
        return true
    }

    /// These checks run under the short token lock, which never covers staging or enumeration.
    private func isLive(_ token: PublicationToken) -> Bool {
        state.liveTokens.contains(token.serial) && token.globalEpoch == state.globalEpoch
            && token.epoch == state.epochs[token.documentID, default: 0] && !isFenced(token.documentID)
    }

    private func isFenced(_ documentID: String) -> Bool {
        state.vaultDocuments.contains(documentID) || state.transitions.values.contains { $0.contains(documentID) }
    }

    public func removeAll(documentID: String) {
        try? purge(documentID: documentID, strict: false)
    }

    public func removeAll() {
        try? purge(documentID: nil, strict: false)
    }

    /// Revokes outstanding tokens and deletes every matching index and orphaned staging file.
    /// An inaccessible or unsafe location is a failure, not an empty cache.
    public func purge(documentID: String) throws {
        try purge(documentID: documentID, strict: true)
    }

    public func purge() throws {
        try purge(documentID: nil, strict: true)
    }

    private func purge(documentID: String?, strict: Bool) throws {
        try state.disk.withLock {
            state.tokens.withLock {
                if let documentID { state.epochs[documentID, default: 0] &+= 1 }
                else { state.globalEpoch &+= 1 }
            }
            // Other threads have finished staging by the time we take the disk lock.
            // A reentrant strict purge must fail rather than leave live staging behind.
            if strict, state.staging.values.contains(where: { documentID == nil || $0 == documentID }) {
                throw POSIXError(.EBUSY)
            }
            guard try directoryExists() else { return }
            // Enumerate and unlink against the same directory descriptor. A cache path
            // replaced by a symlink must not redirect either operation.
            let fd = try directory.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw POSIXError(.EINVAL) }
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return fd
            }
            guard let entries = fdopendir(fd) else {
                let code = errno
                _ = close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            defer { closedir(entries) }
            let prefix = documentID.map { Self.safeName($0) + "_" }
            var firstError: Int32?
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0, firstError == nil { firstError = errno }
                    break
                }
                withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                    guard let path = bytes.bindMemory(to: CChar.self).baseAddress else { return }
                    let name = String(cString: path)
                    guard state.staging[name] == nil,
                          Self.isStagingName(name) || (Self.isCacheEntry(name)
                              && (prefix.map { name.hasPrefix($0) } ?? true)) else { return }
                    if unlinkat(fd, path, 0) != 0, errno != ENOENT, firstError == nil { firstError = errno }
                }
            }
            if let firstError { throw POSIXError(POSIXErrorCode(rawValue: firstError) ?? .EIO) }
        }
    }

    public var totalSize: Int {
        state.disk.withLock { entries().reduce(0) { $0 + $1.size } }
    }

    public func trim() {
        state.disk.withLock { trimLocked() }
    }

    private func trimLocked() {
        let all = entries().sorted {
            ($0.isStaging ? 0 : 1, $0.date, $0.url.lastPathComponent)
                < ($1.isStaging ? 0 : 1, $1.date, $1.url.lastPathComponent)
        }
        var total = all.reduce(0) { $0 + $1.size }
        for oldest in all {
            guard oldest.isStaging || total > sizeLimit else { break }
            if (try? unlinkIfPresent(oldest.url)) != nil {
                total -= oldest.size
            }
        }
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
    }

    private func entries() -> [(url: URL, size: Int, date: Date, isStaging: Bool)] {
        guard (try? directoryExists()) == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap { name in
            let isStaging = Self.isStagingName(name)
            guard Self.isCacheEntry(name) || isStaging,
                  state.staging[name] == nil else { return nil }
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let date = attributes[.modificationDate] as? Date ?? .distantPast
            return (url, size, date, isStaging)
        }
    }

    private static func isStagingName(_ name: String) -> Bool {
        let name = name as NSString
        return name.pathExtension == stagingExtension && UUID(uuidString: name.deletingPathExtension) != nil
    }

    private static func isCacheEntry(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return ext == fileExtension || ext == chapterExtension
    }

    private func directoryExists() throws -> Bool {
        let parent = directory.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().path == parent.path else { throw POSIXError(.ELOOP) }
        return try directory.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw POSIXError(.ENOTDIR) }
                return true
            }
            let code = errno
            if code == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func unlinkIfPresent(_ url: URL) throws {
        // Unlink the name itself; never follow a leaf symlink or recursively remove a directory.
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            if unlink(path) != 0 {
                let code = errno
                if code != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            }
        }
    }

    private static func safeName(_ id: String) -> String {
        let allowed = id.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" }
        return allowed && !id.isEmpty && id.count <= 64 ? id : TextSHA256.hexDigest(of: id.utf8)
    }
}
