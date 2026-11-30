import CryptoKit
import Darwin
import Foundation
import Observation
import os
import ReaderCore
import TextEngine

private let viewerChunkSize = 32 * 1024
/// Source bytes per exact window: as many whole indexed pages as fit.
private let exactWindowBytes: UInt64 = 64 * 1024

private final class TextReaderSnapshot: Sendable {
    private static let directoryName = "text-snapshots"
    private static let activeLock = NSLock()
    private static var activeNames: Set<String> = []

    let url: URL
    private let fileName: String
    private let digest: OSAllocatedUnfairLock<(size: UInt64, sha256: String)?>

    /// The size and SHA-256 of exactly the bytes this reader shows, computed once. It identifies
    /// the revision for page indexes and for a UTF-8 conversion. `pace` runs after every hashed
    /// block with the block count, to throttle or cancel (it throws for cancellation).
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
            // Vault material is never cloned: a clone starts with the source's protection class
            // and is only reclassified afterwards. Its copy is created with complete protection.
            if !isSecretVault, try Self.clone(from: source, to: copy) {
                // Nothing was read; the digest is computed when an index or a conversion needs it.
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

    /// An APFS clone of a public (not vault) `source`: no bytes are read or written, and the clone
    /// keeps the content the source had when it was made, whatever happens to the source later.
    /// Used only when the clone carries exactly the protection class a copy would get and the
    /// source did not change while it was made; otherwise the clone is removed and false
    /// returned, for a copy.
    private static func clone(from source: URL, to copy: URL) throws -> Bool {
        try Task.checkCancellation()
        guard let identity = try FileIdentity(of: source) else { throw TextLoadingError.fileUnavailable }
        // Another volume, a file system without clones or an unreadable source: copy instead.
        guard Darwin.clonefile(source.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else { return false }
        let wanted = FileProtectionType.completeUntilFirstUserAuthentication
        func protection() -> FileProtectionType? {
            (try? FileManager.default.attributesOfItem(atPath: copy.path))?[.protectionKey] as? FileProtectionType
        }
        if protection() != wanted {
            // Public snapshots must remain readable for background speech after the device locks.
            try? FileManager.default.setAttributes([.protectionKey: wanted], ofItemAtPath: copy.path)
        }
        guard protection() == wanted, (try? FileIdentity(of: copy))?.size == identity.size,
              (try? FileIdentity(of: source)) == identity else {
            try? FileManager.default.removeItem(at: copy)
            return false
        }
        return true
    }

    /// Copies `source` block by block and returns the size and SHA-256 of exactly the bytes
    /// written, so the snapshot never needs another pass to identify its revision.
    private static func copyProtected(
        from source: URL, to copy: URL, protection: Data.WritingOptions
    ) throws -> (size: UInt64, sha256: String) {
        try Task.checkCancellation()
        guard let identity = try FileIdentity(of: source) else { throw TextLoadingError.fileUnavailable }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        // Public snapshots must remain readable for background speech after the device locks.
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

/// Lightweight per-chunk UTF-16-to-byte offset and paragraph-boundary cache to eliminate
/// redundant disk re-reads when chunks are served from `TextChunkCache`.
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

/// Where a newly shown window opens: its first line, its last page or line, or a source byte in it.
enum TextOpening: Equatable, Sendable {
    case start, end, offset(UInt64)
}

/// The page within the whole book and the book's total page count, reported by paged reading.
/// Exact once the book's page index for the current layout drives the shown pages; until then an
/// estimate, shown as such.
struct TextPagePosition: Equatable, Sendable {
    let index: Int
    let count: Int
    var isExact = false
}

/// One window's shown page and the typesetting its pages were cut with.
struct TextWindowPagination: Equatable, Sendable {
    let layout: TextPageTypesetting
    let byteRange: Range<UInt64>
    let pageIndex: Int
    /// Pages cut so far in the window; final when `isComplete`.
    let pageCount: Int
    /// The source byte of the shown page's first character.
    let pageStartByte: UInt64?
    let isComplete: Bool
    /// The window shows the book index's pages.
    let isExact: Bool
    /// The source byte of the view's reading anchor on the shown page: the place only explicit
    /// navigation and following the speech move, which a relayout, a direction switch or an
    /// indexed window replacing a provisional one reopens at. Nil means the page start.
    var anchorByte: UInt64? = nil
    /// Pages on screen at once: 2 while a spread shows.
    var pagesPerScreen = 1
}

/// The book index's pages a window shows, for the typesetting they were cut with.
struct TextExactPages: Sendable {
    let typesetting: TextPageTypesettingKey
    /// The book page number of `ranges[0]`.
    let firstPageIndex: Int
    let bookPageCount: Int
    /// Source bytes of each page, contiguous.
    let ranges: [Range<UInt64>]

    var lastPageIndex: Int { firstPageIndex + ranges.count - 1 }
}

/// One loaded window of the file, cut to whole lines where its neighbors continue it.
struct TextViewerDocument: Sendable {
    let text: String
    let leadingContinuation: NSRange?
    let encoding: TextEncodingKind
    /// The first source byte shown; the previous window ends right before it.
    let firstByteOffset: UInt64
    /// Where the following window starts: the start of the line after the last whole line, or the
    /// loaded end when no line break was near it. Equals the file size for the final window.
    /// For an exact window, the end of its last page (its text continues a little past it, so
    /// the last page lays out exactly as it was measured).
    let nextWindowByteOffset: UInt64
    /// The UTF-16 units of `text` in `firstByteOffset..<nextWindowByteOffset`. Units after them
    /// (only in an exact window) are the last page's layout context: never a page, a reading
    /// position, a spoken word's home or fast-reading text.
    let navigableLength: Int
    private let byteOffsets: [UInt64]
    /// Set for a window opened at a page of the book's index.
    private(set) var exactPages: TextExactPages?

    /// Display units and source bytes as `TextDisplayStream` has them (the text the index cut).
    fileprivate init(window: TextDisplayWindow, encoding: TextEncodingKind, exactPages: TextExactPages? = nil) {
        let text = String(decoding: window.units, as: UTF16.self)
        self.text = text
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

    /// The source bytes and raw (not reflowed) units of a provisional window, cut to whole lines
    /// where its neighbors continue it.
    ///
    /// - Parameters:
    ///   - start: Drops anything decoded before this byte, so a window continues another exactly.
    ///   - alignsStart: Starts after the window's first line break unless a line starts there.
    ///   - limit: With `alignsStart`, the window still starts strictly before this byte; a line
    ///     break that would start it there or later is not used, and the partial line stays.
    ///   - alignsEnd: Ends after the last line break near the end unless the file ends there.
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
        // Keep real line breaks; a chunk boundary in the middle of a paragraph isn't a new paragraph.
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
            // A window that ends where the next one starts may begin at its first line break anywhere;
            // the break in the final unit is left out so the window never becomes empty.
            var startLimit = upper - 1
            if let limit {
                // A line start right at `limit` would leave a window that replaces the one there in place.
                startLimit = min(startLimit, (offsets.firstIndex { $0 >= limit } ?? upper) - 1)
            }
            if alignsStart, !beginsParagraph, lower < startLimit,
               let line = Self.lineStart(in: units, breaksIn: lower..<startLimit, last: false) {
                lower = line
                beginsParagraph = true
            }
            // Look for an ending line break only in the final quarter, so a window of one long line
            // keeps its size and simply continues mid-line.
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

    /// Whether `offset` is this window's to show and follow, rather than a neighbor's. An exact
    /// window's layout context is not: a spoken word there needs the following window.
    func navigates(_ offset: UInt64) -> Bool {
        offset >= firstByteOffset && offset < nextWindowByteOffset
    }

    /// The navigable text (`navigableLength` units), for fast reading.
    var navigableText: String {
        navigableLength == byteOffsets.count
            ? text : (text as NSString).substring(with: NSRange(location: 0, length: navigableLength))
    }

    /// The source byte of a UTF-16 cursor into `navigableText`: its unit's byte, or the window's
    /// exclusive end for a cursor at the end (where the following window starts).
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
        // Both surrogate units can carry the same offset; keep the whole source scalar.
        let end = byteOffsets[NSMaxRange(characters)...].first(where: { $0 > start }) ?? nextWindowByteOffset
        return end > start ? start..<end : nil
    }

    /// The UTF-16 index of the first character at or after `offset`, clamped to the shown text.
    func character(atOrAfter offset: UInt64) -> Int {
        min(firstUnit(atOrAfter: offset), max(byteOffsets.count - 1, 0))
    }

    /// The UTF-16 index of the first character at or after `offset`, or the text length.
    func characterIndex(atOrAfter offset: UInt64) -> Int {
        firstUnit(atOrAfter: offset)
    }

    /// The part of a source range present after reflow. Removed units and ranges outside this
    /// window contribute nothing; two UTF-16 units with the same source byte are kept together.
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

    /// The index right after the first or last line break in `range`. A CR directly followed by LF
    /// ends its line after the LF; a CR in the final unit is not used, since an LF may follow it.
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

    /// Derives exact UTF-16-to-byte offsets in memory when the decoded chunk contains no replacement
    /// scalars and its encoded widths sum to `chunk.byteRange.count`.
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
    /// The source byte at the top of the shown text or page; nil until the new window is laid out.
    private(set) var visibleOffset: UInt64?
    private(set) var opening: TextOpening = .start
    /// The turn direction that loaded the shown window, so it arrives with that turn's transition.
    private(set) var arrivalDirection = 0
    private(set) var fileSize: UInt64 = 0
    private(set) var contentStart: UInt64 = 0
    private(set) var byteOffset: UInt64 = 0
    private(set) var displayID = 0
    /// Set by paged reading for the shown window; nil while scrolling.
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
    /// `re:` rules the last finished scan dropped for being too slow, as entered.
    private(set) var slowChapterRules: [String] = []
    /// A rescan after a rule edit is running while `contents` still shows the previous result.
    private(set) var isRefreshingContents = false
    var notice: String?
    let speech = TTSReaderController()
    let autoScroll = SmoothAutoScrollController()
    private(set) var spokenBytes: Range<UInt64>?
    @ObservationIgnored private var speechChunkMap: SpeechChunkMap?
    @ObservationIgnored private var speechTurnWaiter: (id: UUID, previousDisplay: Int, continuation: AsyncStream<UInt64>.Continuation)?
    /// Which reported byte becomes the saved position: a published window's only once it lands.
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
    private let progressDebounce = ReaderProgressDebounce()
    @ObservationIgnored private var pendingProgress: ReadingProgress?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var markedOpened = false
    @ObservationIgnored private var mode: ViewerSettings.ReadingMode = .paged
    @ObservationIgnored private var lineBreakMode: ViewerSettings.Text.LineBreakMode = .original
    @ObservationIgnored private var detectsChapters = true
    @ObservationIgnored private var chapterKeywords = ""
    @ObservationIgnored private var automaticReflowPlan: TextReflow.Plan?
    /// The typesetting the shown pages were cut with, as the page view reported it.
    @ObservationIgnored private var pageLayout: TextPageTypesetting?
    /// How a window shown now is laid out; a loaded window is typeset for it off the main thread
    /// before it is shown.
    @ObservationIgnored private var windowLayout: TextWindowLayout?
    /// Windows show in vertical writing, cut by the vertical cutter.
    @ObservationIgnored private var verticalWriting = false
    /// That typesetting of the shown window, for the view of its display.
    @ObservationIgnored private var shownPreparation: (displayID: Int, window: TextPreparedWindow)?
    /// Pages the reader shows at once (2 in a spread); indexed windows then hold whole spreads.
    @ObservationIgnored private var pagesPerScreen = 1
    @ObservationIgnored private var measuredWindowPages: [(range: Range<UInt64>, count: Int)] = []
    /// The shown page view's reading anchor (`TextWindowPagination.anchorByte`); nil until the
    /// current window's view reports.
    @ObservationIgnored private var readingAnchor: UInt64?
    /// Bumped whenever anything the page cut depends on changes (layout, encoding, reflow, file):
    /// a debounce, worker or index of another generation is dropped, even for an A→B→A change.
    @ObservationIgnored private var paginationGeneration = 0
    @ObservationIgnored private var scheduledGeneration: Int?
    /// Whole-file pages for `paginationGeneration`; once set, every paged window opens at its pages.
    @ObservationIgnored private var exactIndex: TextPaginationIndex?
    @ObservationIgnored private let backgroundPaginator = TextBackgroundPaginator()
    @ObservationIgnored private var paginationDebounce: Task<Void, Never>?
    /// The reflow of the shown window, which the background index must use too.
    @ObservationIgnored private var windowReflow: TextReflow.Plan?
    /// A UTF-8 conversion or restore of the file.
    enum FileReplacement: Equatable {
        case idle, replacing
        /// The file was replaced but the record update was not saved: nothing is read or written
        /// from the old text until the store replays the update.
        case recoveryPending
    }
    private(set) var fileReplacement: FileReplacement = .idle
    private(set) var conversionState: LibraryStoreActor.TextConversionState = .none
    var isReplacingFile: Bool { fileReplacement == .replacing }
    /// The original of a committed UTF-8 conversion is kept and can be restored.
    var hasOriginalBackup: Bool { conversionState == .committed }

    private enum Movement: Sendable {
        case initial, seek(UInt64), next, previous
        /// A turn forward into a window starting at this byte (a spread the shown window cannot fill).
        case nextFrom(UInt64)
        /// A turn back into a window ending at this byte (a spread that starts before the shown window).
        case previousTo(UInt64)
        case followSpeech(UInt64)
        /// Scrolling past the window's bottom: a window starting exactly at the given shown byte.
        case continueForward(UInt64)
        /// Scrolling past the window's top: a window ending exactly at `end` that starts before the
        /// shown window and opens on `kept`.
        case continueBackward(end: UInt64, kept: UInt64)
        /// A window of the exact index's pages from `start`, opening on page `open`. `anchor` is
        /// the reader's place on that page (a spoken word, a jump target, the place kept across a
        /// layout change); the new page view keeps it as its reading anchor. Nil means the page start.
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
    /// UTF-8 files have nothing to convert; a kept original must be restored before converting again.
    var canConvertToUTF8: Bool {
        selection.book.storageMode == .copied && !selection.book.isSecretVault &&
            canNavigate && conversionState == .none && detectedEncoding.map { $0 != .utf8 } == true
    }
    var canRestoreOriginal: Bool {
        selection.book.storageMode == .copied && !selection.book.isSecretVault &&
            hasOriginalBackup && fileReplacement == .idle && active
    }
    /// A replacement whose record update is still to be replayed (here or from an earlier launch).
    var needsFileRecovery: Bool { fileReplacement == .recoveryPending || conversionState == .unresolved }
    var searchFileURL: URL? { loader?.fileURL }
    // A cancelled read can finish after vault lock. Never let it repopulate a shared cache.
    private var offsetCacheForSelection: TextChunkOffsetCache? {
        selection.book.isSecretVault ? nil : Self.offsetCache
    }
    var canSetEncoding: Bool { hasCurrentSnapshot && (canNavigate || loadError != nil) }
    var canMoveBack: Bool {
        guard canNavigate, let document else { return false }
        if let exact = exactPages(of: document) { return exact.firstPageIndex > 0 }
        return document.firstByteOffset > contentStart
    }
    /// The book continues before the shown window.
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

    /// The shown window's indexed pages, when they belong to the current index.
    private func exactPages(of document: TextViewerDocument) -> TextExactPages? {
        guard mode == .paged, let exactIndex, let exact = document.exactPages,
              exact.typesetting == exactIndex.fingerprint.typesetting, exact.bookPageCount == exactIndex.pageCount else {
            return nil
        }
        return exact
    }

    func start(
        mode: ViewerSettings.ReadingMode,
        lineBreakMode: ViewerSettings.Text.LineBreakMode = .original,
        detectsChapters: Bool = true,
        vertical: Bool = false
    ) {
        guard !active else { return }
        active = true
        self.mode = mode
        verticalWriting = vertical
        self.lineBreakMode = lineBreakMode
        self.detectsChapters = detectsChapters
        resetContents()
        request(.initial)
    }

    func setChapterDetection(_ enabled: Bool) {
        guard detectsChapters != enabled else { return }
        detectsChapters = enabled
        resetContents()
        // While a load is running it starts the scan itself once the encoding is known.
        if enabled, let snapshot = readerSnapshot, let encoding = detectedEncoding {
            scanContents(snapshot: snapshot, encoding: encoding)
        }
    }

    func setChapterKeywords(_ keywords: String) {
        guard keywords != chapterKeywords else { return }
        chapterKeywords = keywords
        guard active, detectsChapters else { return }
        // The last good contents stay listed while the edited rules are scanned.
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

    /// Horizontal and vertical pages are cut differently (and vertical is always paged); reopen the
    /// window where the reader is.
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
        // The page number changes only when the destination page reports itself on screen
        // (`didPaginate`), never while the old page is still shown.
        if let index = exactNavigationIndex {
            // Exact pages: the slider lands on a page start.
            let target = min(max(Int((ratio * Double(index.pageCount - 1)).rounded()), 0), index.pageCount - 1)
            if index.pageIndex(forByteOffset: byteOffset) != target { noteJump() }
            request(.exact(start: target, open: target, direction: 0, followsSpeech: false))
            return
        }
        // A slider released where it started moves nothing, so it leaves no place to return to.
        if ratio != self.fraction { noteJump() }
        request(.seek(ratio == 1 ? fileSize : UInt64(ratio * Double(fileSize))))
    }

    /// Where the reader was before the last jump (contents, search, bookmark, slider), for the
    /// bar's return button.
    private(set) var jumpReturn = ReaderJumpReturn<UInt64>()

    var jumpReturnDirection: ReaderJumpDirection? {
        canNavigate && jumpReturn.isAvailable ? jumpReturn.direction : nil
    }

    /// Goes back to where the reader was before the last jump, or forward again after going back.
    func returnFromJump() {
        guard canNavigate, let target = jumpReturn.take(current: byteOffset) else { return }
        move(to: target)
    }

    /// `remembersOrigin` keeps the current reading place for the return button; arrivals the
    /// reader did not choose here (a library search opening the book, fast reading's exit) pass false.
    func jump(to offset: UInt64, remembersOrigin: Bool = true) {
        guard canNavigate else { return }
        if remembersOrigin { noteJump() }
        move(to: offset)
    }

    private func noteJump() {
        jumpReturn.willJump(from: byteOffset, at: ProcessInfo.processInfo.systemUptime)
    }

    private func move(to offset: UInt64) {
        guard canNavigate else { return }
        if let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: offset) {
            request(.exact(start: page, open: page, direction: 0, followsSpeech: false, anchor: offset))
        } else {
            request(.seek(offset))
        }
    }

    /// The shown window's own text (never an exact window's layout context) from the reading place.
    func rsvpSession(from viewportOffset: UInt64?) -> (text: String, offset: Int, document: TextViewerDocument)? {
        guard canNavigate, let document, document.navigableLength > 0 else { return nil }
        let anchor = readingPlace(shownStart: viewportOffset)
        let offset = document.firstByteOffset <= anchor && anchor <= document.nextWindowByteOffset
            ? min(document.characterIndex(atOrAfter: anchor), document.navigableLength) : 0
        return (document.navigableText, offset, document)
    }

    /// Where fast reading resumes on the shown window: the saved cursor while the landed page
    /// still holds it (so reopening fast reading does not repeat the page before it), else
    /// the shown text's start (`shownStart`, the viewport's own report when known).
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

    /// Saves where fast reading stopped (the window's end when it read to the end; the book's end
    /// when that is the final window) as the reading position, apart from the start of the page
    /// that shows it, and opens that page. The save is queued at once, ahead of any later move.
    func commitRSVPExit(utf16Offset: Int, in document: TextViewerDocument) {
        guard active, fileReplacement == .idle, document.firstByteOffset < document.nextWindowByteOffset else { return }
        let readsToEnd = utf16Offset >= document.navigableLength && self.document?.firstByteOffset == document.firstByteOffset
            && self.document?.nextWindowByteOffset == document.nextWindowByteOffset && !hasFollowingSection
        let target = readsToEnd ? fileSize : min(document.sourceByte(atCursor: utf16Offset), fileSize)
        positionTracker.pin(target)
        setPosition(target, immediately: true)
        // Still on the shown page: nothing to open, and its reports keep the cursor saved.
        if let visibleOffset, self.document?.navigates(target) == true, visibleOffset == target { return }
        jump(to: target, remembersOrigin: false)
    }

    /// The window before this one, opening on its last page. `boundary` (a page start in the
    /// shown window) ends it there instead of at this window's start: the spread before begins
    /// in the window before.
    func previous(preservingSpeech: Bool = false, endingAt boundary: UInt64? = nil) {
        guard canMoveBack else { return }
        if let index = exactNavigationIndex, let document, let exact = exactPages(of: document) {
            let end = boundary ?? exact.ranges[0].lowerBound
            // The window before ends right where this one (or the boundary page) starts.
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

    /// The window after this one, opening on its first page. `boundary` (a page start in the
    /// shown window) starts it there instead: the shown window ends inside the coming spread.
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

    /// The index paged navigation uses, once it is ready for the current layout.
    private var exactNavigationIndex: TextPaginationIndex? {
        guard mode == .paged, let exactIndex, exactIndex.pageCount > 0 else { return nil }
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

    /// Continues scrolling into the adjacent window while keeping the shown text where it is:
    /// `top` is the first shown byte, `end` the byte right after the last shown line.
    func continueScrolling(_ direction: Int, top: UInt64, end: UInt64) {
        guard let document, top >= document.firstByteOffset, end <= document.nextWindowByteOffset, top < end else {
            return
        }
        if direction > 0, canMoveForward {
            // A window that fits on screen whole simply continues with the following one.
            request(top > document.firstByteOffset ? .continueForward(top) : .next)
        } else if direction < 0, canMoveBack {
            request(.continueBackward(end: end, kept: top))
        }
    }
    func retry() { request(chunks.isEmpty ? .initial : .seek(byteOffset)) }

    /// `atEnd` means the final line of the window is on screen; in the file's final window that
    /// finishes the book.
    func didScroll(to offset: UInt64, userMoved: Bool, atEnd: Bool, displayID: Int) {
        guard self.displayID == displayID, canNavigate, let document, document.contains(offset) else { return }
        if visibleOffset != offset { visibleOffset = offset }
        if let waiter = speechTurnWaiter, displayID != waiter.previousDisplay {
            speechTurnWaiter = nil
            waiter.continuation.yield(offset)
            waiter.continuation.finish()
        }
        // The first report of a published window confirms where it landed; until then the last
        // confirmed position stays saved. Initial positioning at EOF is not a turn; a real scroll
        // or turn supersedes the marker.
        let showsEnd = atEnd && !hasFollowingSection
        if let position = positionTracker.position(
            reportedAt: offset, displayID: displayID, userMoved: userMoved,
            finishesBook: showsEnd, saved: byteOffset, fileSize: fileSize
        ) {
            setPosition(position)
        }
        if showsEnd { library.readerDidShowEnd(for: selection.id) }
    }

    /// The layout a window shown now gets (`TextLayoutProbe`), reported also before the first window.
    func didLayout(_ layout: TextWindowLayout) {
        windowLayout = layout
    }

    func preparedWindow(for displayID: Int) -> TextPreparedWindow? {
        shownPreparation?.displayID == displayID ? shownPreparation?.window : nil
    }

    @discardableResult
    func didPaginate(_ pagination: TextWindowPagination, displayID: Int) -> TextPagePosition? {
        guard active, self.displayID == displayID, mode == .paged else { return pagePosition }
        readingAnchor = pagination.anchorByte ?? pagination.pageStartByte
        if pageLayout != pagination.layout {
            pageLayout = pagination.layout
            invalidatePagination()
        }
        schedulePagination()
        pagesPerScreen = pagination.pagesPerScreen
        // Spreads began over an indexed window that splits one: reopen it holding whole spreads.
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
        if exactNavigationIndex != nil, let anchor = readingAnchor {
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

    /// Pre-decodes the adjacent 64KB window into `TextChunkCache` when nearing either window boundary.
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

    // MARK: Exact pagination

    /// Starts indexing the whole file for the reported layout once it has been stable for a
    /// moment, so the first page paints first and a resize or a settings drag does not start a
    /// run per step.
    private func schedulePagination() {
        let generation = paginationGeneration
        guard active, mode == .paged, pageLayout != nil, exactIndex == nil, scheduledGeneration != generation,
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
            reflow: reflow, typesetting: layout, persistsToDisk: !selection.book.isSecretVault,
            diskLease: paginationDiskLease,
            content: { try await snapshot.contentDigest(pace: TextBackgroundPaginator.pace) }
        )
        backgroundPaginator.run(job) { [weak self] generation, index in
            self?.didFinishPagination(index, generation: generation)
        }
    }

    /// From now on paged windows open at indexed pages: the current position is resolved to its
    /// page once, and that page's window replaces the provisional one.
    private func didFinishPagination(_ index: TextPaginationIndex, generation: Int) {
        guard active, mode == .paged, generation == paginationGeneration, index.pageCount > 0,
              index.fingerprint.typesetting == pageLayout?.key else { return }
        exactIndex = index
        openExactWindow(at: readingAnchor ?? visibleOffset ?? byteOffset)
    }

    /// Replaces a provisional window with the indexed page holding `offset`. A load in progress
    /// opens a provisional window first; its first report comes back here.
    private func openExactWindow(at offset: UInt64) {
        guard canNavigate, let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: offset) else { return }
        request(.exact(start: page, open: page, direction: 0, followsSpeech: speech.isActive, anchor: offset))
    }

    /// Something the page cut depends on changed: any index, scheduled run or worker result for
    /// the old inputs is dropped, and pages are provisional until a new index is ready.
    private func invalidatePagination() {
        paginationGeneration += 1
        paginationDebounce?.cancel()
        paginationDebounce = nil
        scheduledGeneration = nil
        backgroundPaginator.cancel()
        exactIndex = nil
        measuredWindowPages.removeAll()
        if let position = pagePosition, position.isExact {
            pagePosition = TextPagePosition(index: position.index, count: position.count)
        }
    }

    func startReadAloud(from viewportOffset: UInt64?) {
        if speech.isActive { speech.toggle(); return }
        guard canNavigate else { return }
        // Following the speech moves the saved position, also backward over a cursor.
        positionTracker.pin(nil)
        let start = viewportOffset ?? visibleOffset ?? (byteOffset < fileSize ? byteOffset : contentStart)
        guard let providers = speechProviders(from: { start }) else { return }
        speech.useBook(selection.book, library: library)
        speech.start(title: selection.book.title, onPosition: { [weak self] position in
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
        // One cursor for both directions: the chunk last handed out and the UTF-16 unit its segment starts at.
        var current: TextChunk?
        var currentStart = 0
        // After going back over the start of `current`'s own text, forward resumes `current` here.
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
            // Speech that started partway into the chunk first goes back over the chunk's own earlier text.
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
            // A synth range ending between halves of a surrogate pair still covers that scalar.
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

    /// Read-aloud reached a spread the shown window ends inside: the window from that spread's
    /// first page (`boundary`), as a turn there loads it (`next(from:)`), keeps following speech.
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
        // A word in an exact window's layout context (past its last page) is the next window's.
        guard speech.isActive, canNavigate, let word = spokenBytes, let document,
              !document.navigates(word.lowerBound), word.lowerBound < fileSize else { return }
        if let index = exactNavigationIndex, let page = index.pageIndex(forByteOffset: word.lowerBound) {
            request(.exact(start: page, open: page, direction: 0, followsSpeech: true, anchor: word.lowerBound))
            return
        }
        // Continue at the old boundary if it was trimmed inside a decoded chunk. A skipped
        // segment may be much farther ahead; in that case start at the word's known scalar boundary.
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

    // MARK: UTF-8 conversion

    /// Rewrites the file as UTF-8 exactly as the reader shows it (the revision of its snapshot),
    /// keeping the original as `Backups/<id>.bak`.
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
                // Not replaced. Once a journal exists the store owns the attempt's files.
                // A failed removal keeps the preparation marker, so launch drops the rest.
                if !store.hasJournal(bookID: book.id.uuidString) { try? TextUTF8Converter.discard(prepared, store: store) }
                throw error
            }
        }
    }

    /// Puts the backed-up original back and moves positions back into its byte offsets.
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
                // The backup stays; only the copy made for this attempt goes.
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
                // Queued position writes land first; the remap then moves the newest position.
                _ = try await library.readerSelection(bookID)
                try await work(library)
                fileReplacement = .idle
                reloadAfterFileReplacement()
            } catch LibraryStoreError.textRecoveryPending {
                // The file was replaced but its record was not updated (or not cleaned up).
                enterRecoveryPending()
                notice = String(localized: "파일은 바꿨지만 읽던 위치를 옮기지 못했어요. 다시 시도해 주세요.")
            } catch {
                fileReplacement = .idle
                await refreshConversionState()
                notice = failure
            }
        }
    }

    /// Asks the store to replay an interrupted replacement, then reopens the new file.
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

    /// A file replacement is journaled but not recorded: nothing from the old snapshot stays open,
    /// is shown or is saved, and no window is requested until `retryFileRecovery` replays it.
    private func enterRecoveryPending() {
        speech.stop()
        fileReplacement = .recoveryPending
        conversionState = .unresolved
        isLoading = false
        isSpeechWindowLoading = false
        loadError = nil
        closeDocument(purgeDiskIndex: true)
    }

    /// The library file changed under the open snapshot: drop every cache made from the old bytes
    /// and reopen at the remapped saved position.
    private func reloadAfterFileReplacement() {
        guard active else { return }
        closeDocument(purgeDiskIndex: true)
        request(.initial)
    }

    /// Closes the open snapshot, its loader and every cache and window made from it.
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
        progressDebounce.cancel()
        pendingProgress = nil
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
        progressDebounce.cancel()
        if fileReplacement == .recoveryPending { pendingProgress = nil }
        let progressToWrite = pendingProgress
        if let progress = progressToWrite {
            pendingProgress = nil
            library.enqueueReaderWrite(for: selection.id, progress: progress) {
                _ = try await $0.updateProgress(progress)
            } onFailure: { [weak self] in
                guard let self else { return }
                if active, byteOffset == progress.byteOffset, pendingProgress == nil { pendingProgress = progress }
                notice = String(localized: "읽던 위치를 저장하지 못했어요.")
            }
        }
        if background { library.assertBackgroundTime(for: selection.id) }
        return progressToWrite != nil
    }

    func close() {
        speech.stop()
        autoScroll.stop()
        guard active else { return }
        active = false
        flushProgress()
        closeDocument()
    }

    private func request(_ movement: Movement, preservingSpeech: Bool = false) {
        // Until an interrupted replacement is replayed nothing is read; `retryFileRecovery` reopens.
        guard active, fileReplacement != .recoveryPending else { return }
        if !movement.followsSpeech && !preservingSpeech { speech.stop() }
        // A saved cursor survives only a window that reopens on it (a relayout, the indexed page
        // replacing a provisional one); any other destination is saved once it lands.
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
        // An exact window is cut from this index; a newer generation drops the result.
        let exactRequest: (index: TextPaginationIndex, generation: Int, wholeSpreads: Bool)? = {
            guard case .exact = movement, let index = exactNavigationIndex else { return nil }
            return (index, paginationGeneration, pagesPerScreen > 1)
        }()
        loadTask = Task {
            do {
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
                    guard let exactRequest, exactRequest.index.fileSize == size else {
                        request(.seek(byteOffset), preservingSpeech: preservingSpeech)
                        return
                    }
                    let opening = exactRequest.index.pages[open].startByteOffset
                    if let anchor, anchor >= opening, anchor < exactRequest.index.pages[open].endByteOffset {
                        exactAnchor = anchor
                    }
                    (page, pageAnchors, document) = try await Self.loadExactWindow(
                        from: loader, index: exactRequest.index, start: start, open: open, reflow: reflow,
                        encoding: detection.encoding, wholeSpreads: exactRequest.wholeSpreads
                    )
                    try Task.checkCancellation()
                    guard exactRequest.generation == paginationGeneration else {
                        // A layout, encoding or reflow change while it loaded: open provisionally at
                        // the reader's place on that page, not just the page start.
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
                        reflow: reflow, encoding: detection.encoding, offsetCache: offsetCacheForSelection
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
                    // The view opens on the page holding the anchor and keeps it; the reading
                    // position saved is the page start.
                    windowOpening = .offset(exactAnchor ?? exactOpening ?? document.firstByteOffset)
                case .previous, .previousTo:
                    windowOpening = .end
                case let .continueBackward(_, kept):
                    windowOpening = .offset(kept)
                case .seek where offset < size && document.contains(offset):
                    // A seek (a direction switch keeping the reading anchor, the slider) opens on the
                    // page holding its byte, which the view keeps as its anchor.
                    windowOpening = .offset(offset)
                default:
                    windowOpening = offset == size ? .end : .start
                }
                // The shown window stays on screen, still responsive, while the new one is typeset.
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
                    // Saved progress at the end stays as it was saved. The reopened byte stays
                    // saved while its page is shown, even once an indexed page starting before it
                    // replaces the provisional one.
                    byteOffset = offset == size ? size : (document.byteOffset(at: 0) ?? first.byteRange.lowerBound)
                    positionTracker.pin(byteOffset)
                    positionTracker.publish(displayID: displayID, awaitsLanding: false)
                } else {
                    // Nothing is saved before the view reports where this window landed (the page
                    // start it shows): closing in between keeps the last confirmed position. A seek
                    // to the end only opens there; the report of the whole final line on screen is
                    // what records the end of the book.
                    positionTracker.publish(displayID: displayID, awaitsLanding: true)
                }
                if movement.followsSpeech { followSpokenWordIfNeeded() }
            } catch is CancellationError {
                // Superseded requests cannot update the page or present an error.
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
        // A rule dropped for time depends on how busy the device was during this scan, so that
        // result is not kept: the next open scans again instead of keeping the cut-short contents.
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

    /// Loaded chunks and how `TextViewerDocument` cuts them to whole lines.
    private struct LoadedWindow: Sendable {
        var chunks: [TextChunk] = []
        var fileSize: UInt64 = 0
        var start: UInt64?
        var alignsStart = false
        var startsBefore: UInt64?
        var alignsEnd = true
    }

    /// A following window starts exactly at the current `nextWindowByteOffset`; a previous one ends
    /// exactly at the current `firstByteOffset` and starts on a line. Nothing is skipped or repeated.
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
            // Continue from the exact known boundary; a re-seek could realign it in another phase.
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
            // Without anything before the shown window, the plain previous window still moves back.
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
                // Asking at EOF yields at most the final scalar. Walk backward for a readable window.
                let last = try await loader.chunk(at: offset)
                let chunks = try await backward(from: last, loader: loader, blocks: blocks)
                return LoadedWindow(chunks: chunks, fileSize: size, alignsStart: true)
            }
            let first = try await loader.chunk(at: offset)
            return LoadedWindow(chunks: try await forward(from: first, loader: loader, blocks: blocks), fileSize: size)
        case .exact:
            // Indexed windows load through `loadExactWindow`, never here.
            assertionFailure("An indexed window request reached the provisional window loader.")
            throw TextLoadingError.readFailed
        }
    }

    /// A window of whole indexed pages from page `start` through at least page `open`, as many as
    /// fit in `exactWindowBytes`. Its text comes from `TextDisplayStream`, the stream the index was
    /// cut from, and continues past the last page through that page's paragraph so the last page
    /// lays out exactly as it was measured.
    /// With `wholeSpreads` the window starts on an even page and ends on an odd one (or the book's
    /// last), so no two-page spread is split between windows.
    private nonisolated static func loadExactWindow(
        from loader: FileTextChunkLoader, index: TextPaginationIndex, start requestedStart: Int, open: Int,
        reflow: TextReflow.Plan, encoding: TextEncodingKind, wholeSpreads: Bool
    ) async throws -> ([TextChunk], [SourceTextAnchor], TextViewerDocument) {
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
        // The last page's layout runs through its paragraph end (`TextWindowPager.layoutRange`).
        let window = try await TextDisplayWindow.read(
            loader: loader, reflow: reflow, from: first, to: end, layoutPageStart: pages[last].startByteOffset
        )
        let document = TextViewerDocument(
            window: window, encoding: encoding,
            exactPages: TextExactPages(
                typesetting: index.fingerprint.typesetting, firstPageIndex: start, bookPageCount: index.pageCount,
                ranges: pages[start...last].map { $0.startByteOffset..<$0.endByteOffset }
            )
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

    /// Cuts the loaded chunks to the window's source bytes, then shows those bytes as the display
    /// stream (and so the index and every exact window) has them: reflow is never decided at this
    /// window's own edges.
    private nonisolated static func readDisplay(
        _ window: LoadedWindow, from loader: FileTextChunkLoader, snapshot: TextReaderSnapshot, contentStart: UInt64,
        reflow: TextReflow.Plan, encoding: TextEncodingKind, offsetCache: TextChunkOffsetCache?
    ) async throws -> ([SourceTextAnchor], TextViewerDocument) {
        var display = try TextViewerDocument.provisionalWindow(
            chunks: window.chunks, snapshot: snapshot, contentStart: contentStart, fileSize: window.fileSize,
            startingAt: window.start, alignsStart: window.alignsStart, startingBefore: window.startsBefore,
            alignsEnd: window.alignsEnd, offsetCache: offsetCache
        )
        // Without reflow the decoded units are the stream's units.
        if reflow != .preserve, display.firstByte < display.endByte {
            display = try await TextDisplayWindow.read(
                loader: loader, reflow: reflow, from: display.firstByte, to: display.endByte
            )
        }
        let document = TextViewerDocument(window: display, encoding: window.chunks.first?.encoding ?? encoding)
        let anchors = try SourceTextAnchors.read(window.chunks).filter {
            $0.id >= document.firstByteOffset && $0.id < document.nextWindowByteOffset
        }
        return (anchors, document)
    }

    /// Saves `offset` as the reading position, debounced; `immediately` queues the write at once
    /// (also a still pending one for the same offset), ordered before any later move's write.
    private func setPosition(_ offset: UInt64, immediately: Bool = false) {
        guard fileSize > 0, fileReplacement != .recoveryPending else { return }
        let next = min(offset, fileSize)
        guard next != byteOffset || immediately && pendingProgress != nil else { return }
        if next != byteOffset {
            byteOffset = next
            pendingProgress = ReadingProgress(bookID: selection.id, byteOffset: next, fraction: fraction)
        }
        guard let progress = pendingProgress else { return }
        if immediately || LibrarySession.isFinished(progress, format: .plainText, fileSize: fileSize) {
            flushProgress()
            return
        }
        progressDebounce.schedule { [weak self] in self?.flushProgress(background: $0) }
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

// MARK: Translation

extension TextViewerViewModel {
    /// Paragraphs of the shown window from the one at the reading position on, about
    /// `maxCharacters` long in total, for the translation sheet.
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
