import Foundation

/// A short-lived accelerator for one reader's immutable UTF-8 snapshot.
/// Never persisted or shared across readers. Use the streaming engine for
/// private documents, mutable sources, and searches that require signatures.
public actor TextSearchSession {
    private struct Snapshot: Equatable {
        let url: URL
        let size: UInt64
        let modified: Date
        let fileNumber: UInt64

        init?(_ url: URL) {
            guard url.isFileURL,
                  let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (info[.size] as? NSNumber)?.uint64Value,
                  (32 * 1024...UInt64(TextSearchBlocks.maxFileBytes)).contains(size),
                  let date = info[.modificationDate] as? Date,
                  let number = info[.systemFileNumber] as? NSNumber else { return nil }
            self.url = url
            self.size = size
            modified = date
            fileNumber = number.uint64Value
        }
    }

    private var cached: (snapshot: Snapshot, index: TextSearchProjection)?
    private var revision = 0
    var hasIndex: Bool { cached != nil }

    public init() {}

    public func clear() {
        revision &+= 1
        cached = nil
    }

    public func search(
        fileURL: URL, query: String, encodingOverride: TextEncodingKind? = nil,
        maxResults: Int = TextSearchEngine.defaultMaxResults
    ) async throws -> TextSearchResult {
        try Task.checkCancellation()
        guard !query.allSatisfy(\.isWhitespace) else { return TextSearchResult(matches: [], isTruncated: false) }
        guard encodingOverride == .utf8, let key = Snapshot(fileURL) else {
            clear()
            return try await TextSearchEngine.search(
                fileURL: fileURL, query: query, encodingOverride: encodingOverride, maxResults: maxResults
            )
        }
        let limit = max(1, maxResults)
        if let cached, cached.snapshot == key {
            if let result = try cached.index.search(query, limit: limit) {
                try Task.checkCancellation()
                if Snapshot(fileURL) == key { return result }
                clear()
            }
            return try await TextSearchEngine.search(
                fileURL: fileURL, query: query, encodingOverride: encodingOverride, maxResults: limit
            )
        }

        clear()
        let ticket = revision
        let loader = try FileTextChunkLoader(fileURL: fileURL, encodingOverride: encodingOverride)
        do {
            let scan: (result: TextSearchResult, index: TextSearchProjection?)
            if loader.fileSize == key.size, limit >= 64,
               let quick = try await TextSearchProjection.simpleSearch(loader, query: query, limit: limit) {
                scan = quick
            } else {
                scan = try await TextSearchEngine.scan(loader, query: query, limit: limit, prepareIndex: loader.fileSize == key.size)
            }
            await loader.close()
            try Task.checkCancellation()
            // Candidate excerpts are read back from the file. An atomic
            // replacement must not mix the old filter with a new document.
            guard Snapshot(fileURL) == key else {
                return try await TextSearchEngine.search(
                    fileURL: fileURL, query: query, encodingOverride: encodingOverride, maxResults: limit
                )
            }
            if ticket == revision, let index = scan.index { cached = (key, index) }
            return scan.result
        } catch {
            await loader.close()
            throw error
        }
    }
}

/// Filter with compact codes. Keep no second copy of the source text.
/// Scan checks original bytes for collisions and normalization boundaries.
struct TextSearchProjection: Sendable {
    // An extra checkpoint on each side supplies the full excerpt context.
    static let stride = Scan.context + 24
    static let byteLimit = 8 * 1024 * 1024
    private struct Checkpoint: Sendable {
        let offset: UInt32
        let byte: UInt32
        let line: UInt32
    }
    private(set) var overflowed = false
    private var blocks: TextSearchBlocks?
    var checkpointSpacing: Int {
        guard let blocks else { return Self.stride }
        return blocks.stride / TextSearchBlocks.checkpointsPerBlock
    }
    private(set) var sourceSize = 0
    private let fileURL: URL
    private var usesComposedCodes = false
    private var codes: [UInt8] = []
    private var checkpoints: [Checkpoint] = []

    init?(fileSize: UInt64, fileURL: URL) {
        guard fileSize <= TextSearchBlocks.maxFileBytes else { return nil }
        self.fileURL = fileURL
        if fileSize > Self.byteLimit {
            blocks = TextSearchBlocks(byteCount: Int(fileSize))
        } else {
            codes.reserveCapacity(Int(fileSize))
            checkpoints.reserveCapacity(Int(fileSize) / Self.stride + 1)
        }
    }

    mutating func record(byteCount: Int, at offset: Int) -> Bool {
        if sourceSize == 0 && offset == 3 { sourceSize = 3 }
        guard !overflowed, sourceSize == offset else { return false }
        sourceSize += byteCount
        return true
    }

    mutating func checkpoint(byte: Int, line: Int) {
        // The snapshot limit keeps all three coordinates within 32 bits.
        if blocks != nil, checkpoints.count.isMultiple(of: TextSearchBlocks.checkpointsPerBlock) {
            blocks?.startBlock()
        }
        checkpoints.append(Checkpoint(offset: UInt32(codes.count), byte: UInt32(byte), line: UInt32(line)))
    }

    @inline(__always)
    private static func code(_ scalar: UInt32) -> UInt8 {
        scalar < 128 ? UInt8(scalar) : UInt8(truncatingIfNeeded: scalar) | 0x80
    }

    @inline(__always)
    mutating func append(_ value: UInt32) {
        if blocks != nil {
            blocks?.append(Self.code(value))
            return
        }
        guard codes.count < Self.byteLimit else {
            overflowed = true
            return
        }
        codes.append(Self.code(value))
    }

    // For a file consisting entirely of these known single-scalar units, build
    // a filter without keeping an excerpt ring for every source scalar.
    // Any other scalar (including a combining mark) invalidates this whole pass.
    static func simpleSearch(
        _ loader: FileTextChunkLoader, query: String, limit: Int
    ) async throws -> (TextSearchResult, TextSearchProjection?)? {
        let pattern = try FoldedPattern(query)
        let minimum = loader.fileSize > Self.byteLimit ? 4 : 3
        guard (minimum...TextSearchBlocks.longestPattern).contains(pattern.count),
              var index = Self(fileSize: loader.fileSize, fileURL: loader.fileURL) else { return nil }
        // A dense filter can use one code per Hangul syllable. The block
        // filter needs the full jamo sequence for its four-code windows.
        index.usesComposedCodes = index.blocks == nil
        let step = index.checkpointSpacing
        var nextCheckpoint = 0
        var line = 1
        var afterCR = false
        var ordinal = 0
        var current: TextChunk? = try await loader.chunk(at: 0, includeLineStarts: false)
        while let chunk = current {
            guard chunk.encoding == .utf8 else { return nil }
            var text = chunk.text
            let start = Int(chunk.byteRange.lowerBound)
            let supported = try text.withUTF8 { bytes -> Bool in
                guard bytes.count == chunk.byteRange.count, index.record(byteCount: bytes.count, at: start) else { return false }
                var cursor = 0
                while cursor < bytes.count {
                    if ordinal.isMultiple(of: 1024) { try Task.checkCancellation() }
                    let (width, scalar) = UTF8Input.scalar(in: bytes, at: cursor)
                    if afterCR && scalar != 10 { line += 1 }
                    if ordinal == nextCheckpoint {
                        index.checkpoint(byte: start + cursor, line: line)
                        nextCheckpoint += step
                    }
                    afterCR = scalar == 13
                    if scalar < 128 {
                        let value = (65...90).contains(scalar) ? scalar + 32 : scalar
                        if index.usesComposedCodes {
                            index.codes.append(UInt8(value))
                        } else {
                            index.append(value)
                        }
                        if scalar == 10 { line += 1 }
                    } else if (0xAC00...0xD7A3).contains(scalar) {
                        if index.usesComposedCodes {
                            index.codes.append(Self.code(scalar))
                        } else {
                            let syllable = scalar - 0xAC00
                            index.append(0x1100 + syllable / 588)
                            index.append(0x1161 + (syllable % 588) / 28)
                            if !syllable.isMultiple(of: 28) { index.append(0x11A7 + syllable % 28) }
                        }
                    } else if (0x4E00...0x9FFF).contains(scalar) || (0x2010...0x2029).contains(scalar) {
                        index.append(scalar)
                        if scalar == 0x2028 || scalar == 0x2029 { line += 1 }
                    } else {
                        return false
                    }
                    ordinal += 1
                    cursor += width
                }
                return true
            }
            guard supported else { return nil }
            // Avoid a full pass over a book for a query that hits nearly every line.
            if start <= 3, chunk.byteRange.upperBound < loader.fileSize,
               try index.candidateWindows(index.needle(for: pattern)) == nil { return nil }
            if chunk.byteRange.upperBound == loader.fileSize { break }
            current = try await loader.chunk(after: chunk, mappingOffsets: false, includeLineStarts: false)?.chunk
        }
        guard index.sourceSize == loader.fileSize, let result = try index.search(pattern, limit: limit) else { return nil }
        return (result, result.matches.count < limit ? index : nil)
    }

    func search(_ query: String, limit: Int) throws -> TextSearchResult? {
        try search(FoldedPattern(query), limit: limit)
    }

    // Composed indexes contain only NFC text with one source scalar per
    // normalization unit. Folded queries may still contain decomposed Hangul.
    private func needle(for pattern: FoldedPattern) -> [UInt8] {
        guard usesComposedCodes else { return pattern.scalars.map(Self.code) }
        let scalars = String.UnicodeScalarView(pattern.scalars.compactMap(Unicode.Scalar.init))
        return String(scalars).precomposedStringWithCanonicalMapping.unicodeScalars.map { Self.code($0.value) }
    }

    private func search(_ pattern: FoldedPattern, limit: Int) throws -> TextSearchResult? {
        guard !overflowed, (2...TextSearchBlocks.longestPattern).contains(pattern.count), !checkpoints.isEmpty else { return nil }
        let needle = needle(for: pattern)
        guard let windows = try candidateWindows(needle) else { return nil }
        if windows.isEmpty { return TextSearchResult(matches: [], isTruncated: false) }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var matches = [TextSearchMatch]()
        for window in windows {
            try Task.checkCancellation()
            let start = checkpoints[window.lowerBound]
            var scan = Scan(pattern: pattern, limit: limit - matches.count, fileSize: UInt64(sourceSize), line: Int(start.line))
            // Read adjacent slices together, always at normalization boundaries.
            // A run of candidate blocks never requires loading the entire file.
            var block = window.lowerBound
            while block < window.upperBound {
                try Task.checkCancellation()
                let offset = byteOffset(at: block)
                block += 1
                while block < window.upperBound && byteOffset(at: block + 1) - offset <= 64 * 1024 {
                    block += 1
                }
                let length = byteOffset(at: block) - offset
                guard var text = try FileTextChunkLoader.readUTF8(handle, at: offset, count: length),
                      text.utf8.count == length else { return nil }
                try text.withUTF8 { try Self.verify($0, from: offset, scan: &scan) }
                if scan.isFinished { break }
            }
            let partial = try scan.finish()
            matches.append(contentsOf: partial.matches)
            if matches.count == limit {
                let continues = byteOffset(at: window.upperBound) < sourceSize
                return TextSearchResult(matches: matches, isTruncated: partial.isTruncated || continues)
            }
        }
        try Task.checkCancellation()
        return TextSearchResult(matches: matches, isTruncated: false)
    }

    private func byteOffset(at block: Int) -> Int {
        block < checkpoints.count ? Int(checkpoints[block].byte) : sourceSize
    }

    private static func verify(_ buffer: UnsafeBufferPointer<UInt8>, from offset: Int, scan: inout Scan) throws {
        var byte = 0
        var count = 0
        while byte < buffer.count {
            if count.isMultiple(of: 1024) { try Task.checkCancellation() }
            let (width, value) = UTF8Input.scalar(in: buffer, at: byte)
            try scan.append(Unicode.Scalar(value).unsafelyUnwrapped, at: UInt64(offset + byte))
            if scan.isFinished { break }
            byte += width
            count += 1
        }
    }

    // A common leading letter can trigger millions of short comparisons.
    // Sample at most 4 KiB to pick an anchor. Frequency only affects speed.
    private func anchor(in needle: [UInt8]) -> Int {
        guard needle.count > 1, codes.count >= 4096 else { return 0 }
        var frequency = [Int](repeating: 0, count: 256)
        for part in 0..<4 {
            let start = (codes.count - 1024) * part / 3
            for index in start..<(start + 1024) {
                frequency[Int(codes[index])] += 1
            }
        }
        var best = 0
        for index in needle.indices where frequency[Int(needle[index])] < frequency[Int(needle[best])] {
            best = index
        }
        return best
    }

    // Include overlapping candidates. Only the exact matcher may decide which
    // hits overlap. Joining their windows prevents a second hit at a seam.
    private func candidateWindows(_ needle: [UInt8]) throws -> [Range<Int>]? {
        if let blocks { return try blocks.candidateWindows(needle, checkpointCount: checkpoints.count) }
        guard needle.count <= codes.count else { return [] }
        let pivot = anchor(in: needle)
        var windows: [Range<Int>] = []
        var block = 0
        var covered = 0
        return try codes.withUnsafeBufferPointer { haystack in
            try needle.withUnsafeBufferPointer { pattern in
                let source = haystack.baseAddress!
                let prefix = pattern.baseAddress!
                let length = pattern.count
                let limit = haystack.count - length + 1
                var cursor = 0
                while cursor < limit {
                    try Task.checkCancellation()
                    let stop = min(limit, cursor + 32_768)
                    while cursor < stop,
                          let found = memchr(source + (cursor + pivot), Int32(prefix[pivot]), stop - cursor) {
                        let start = UnsafeRawPointer(source).distance(to: UnsafeRawPointer(found)) - pivot
                        cursor = start + 1
                        guard source[start] == prefix[0], source[start + length - 1] == prefix[length - 1],
                              memcmp(source + start, prefix, length) == 0 else { continue }
                        while block + 1 < checkpoints.count && checkpoints[block + 1].offset <= start { block += 1 }
                        let lower = max(0, block - 1)
                        var upper = block + 1
                        while upper < checkpoints.count && checkpoints[upper].offset < start + length { upper += 1 }
                        upper = min(upper + 1, checkpoints.count)
                        if let last = windows.last, lower <= last.upperBound {
                            if upper <= last.upperBound { continue }
                            windows[windows.count - 1] = last.lowerBound..<upper
                            covered += upper - last.upperBound
                        } else {
                            windows.append(lower..<upper)
                            covered += upper - lower
                        }
                        // A dense query benefits from a sequential, early-capped scan.
                        if covered * 2 > checkpoints.count { return nil }
                    }
                    cursor = stop
                }
                return windows
            }
        }
    }
}
