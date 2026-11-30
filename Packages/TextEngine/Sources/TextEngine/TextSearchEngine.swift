import Foundation

public struct TextSearchMatch: Sendable, Hashable {
    /// Absolute file offset of the first scalar, excluding any initial BOM.
    public let byteOffset: UInt64
    /// One-based; CRLF counts as one line break.
    public let lineNumber: Int
    /// Short, single-line context around the match.
    public let snippet: String
}

public struct TextSearchResult: Sendable, Hashable {
    public let matches: [TextSearchMatch]
    /// True if the result limit was reached before the last byte of content.
    public let isTruncated: Bool
}

public enum TextSearchEngine {
    public static let defaultMaxResults: Int = 500
    public static let defaultChunkSize: Int = FileTextChunkLoader.defaultChunkSize

    /// Streams a file using an independent loader. Use the viewer's current encoding
    /// override to keep offsets consistent with the displayed text.
    /// Empty or whitespace-only queries return an empty result. `maxResults` is
    /// clamped to at least one. Throws `CancellationError` on cancellation and
    /// `TextLoadingError` on file or decoder failure.
    /// `beforeChunk` can suspend or stop the scan before each chunk is loaded.
    public static func search(
        fileURL: URL, query: String, encodingOverride: TextEncodingKind? = nil,
        maxResults: Int = defaultMaxResults, chunkSize: Int = defaultChunkSize,
        beforeChunk: (@Sendable () async throws -> Void)? = nil
    ) async throws -> TextSearchResult {
        try Task.checkCancellation()
        guard !query.allSatisfy(\.isWhitespace) else {
            return TextSearchResult(matches: [], isTruncated: false)
        }

        let loader = try FileTextChunkLoader(fileURL: fileURL, encodingOverride: encodingOverride, chunkSize: chunkSize)
        do {
            let result = try await search(loader, query: query, limit: max(1, maxResults), beforeChunk: beforeChunk)
            await loader.close()
            try Task.checkCancellation()
            return result
        } catch {
            await loader.close()
            throw error
        }
    }

    static func search(
        _ loader: FileTextChunkLoader, query: String, limit: Int,
        beforeChunk: (@Sendable () async throws -> Void)? = nil,
        didScanChunk: (@Sendable (Range<UInt64>) -> Void)? = nil
    ) async throws -> TextSearchResult {
        var scan = try Scan(query: query, limit: limit)
        try await beforeChunk?()
        var nextChunk: TextChunk? = try await loader.chunk(at: 0)
        while let chunk = nextChunk {
            try Task.checkCancellation()
            var byte = chunk.byteRange.lowerBound
            let end = chunk.byteRange.upperBound
            let encoding = chunk.encoding
            // Legacy variable-width encodings and some replacements require the source bytes.
            var text = chunk.text
            let isUTF8 = encoding == .utf8
            let candidateWidths = (encoding.hasLegacyMultibyteUnits && encoding != .cp949)
                || ((isUTF8 || encoding == .cp949) && text.withUTF8(Self.containsReplacement))
                ? try await loader.sourceScalarWidths(in: chunk) : nil
            let rawWidths = candidateWidths.flatMap { $0.count == text.unicodeScalars.count ? $0 : nil }
            if candidateWidths != nil, rawWidths == nil { throw TextLoadingError.readFailed }
            // Decode the scalars straight from the text's (valid) UTF-8 storage.
            try text.withUTF8 { utf8 in
                var cursor = 0
                var index = 0
                while cursor < utf8.count {
                    if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                    let lead = utf8[cursor]
                    let length: Int
                    let value: UInt32
                    if lead < 0x80 {
                        (length, value) = (1, UInt32(lead))
                    } else if lead < 0xE0 {
                        (length, value) = (2, UInt32(lead & 0x1F) << 6 | UInt32(utf8[cursor + 1] & 0x3F))
                    } else if lead < 0xF0 {
                        (length, value) = (3, UInt32(lead & 0x0F) << 12 | UInt32(utf8[cursor + 1] & 0x3F) << 6
                            | UInt32(utf8[cursor + 2] & 0x3F))
                    } else {
                        (length, value) = (4, UInt32(lead & 0x07) << 18 | UInt32(utf8[cursor + 1] & 0x3F) << 12
                            | UInt32(utf8[cursor + 2] & 0x3F) << 6 | UInt32(utf8[cursor + 3] & 0x3F))
                    }
                    let scalar = Unicode.Scalar(value).unsafelyUnwrapped
                    let width = rawWidths.map { Int($0[index]) }
                        ?? (isUTF8 ? length : encodedWidth(of: scalar, as: encoding))
                    try scan.append(scalar, at: byte)
                    byte += min(UInt64(width), end - byte)
                    if scan.isFinished { break }
                    cursor += length
                    index += 1
                }
            }
            didScanChunk?(chunk.byteRange)
            try Task.checkCancellation()
            if scan.isFinished || end == loader.fileSize { break }
            try await beforeChunk?()
            nextChunk = try await loader.chunk(after: chunk)
        }
        return try scan.finish()
    }

    /// Whether UTF-8 text holds U+FFFD (EF BF BD).
    private static func containsReplacement(_ utf8: UnsafeBufferPointer<UInt8>) -> Bool {
        var index = 0
        while index + 2 < utf8.count {
            if utf8[index] == 0xEF, utf8[index + 1] == 0xBF, utf8[index + 2] == 0xBD { return true }
            index += 1
        }
        return false
    }

    private static func encodedWidth(of scalar: Unicode.Scalar, as encoding: TextEncodingKind) -> Int {
        switch encoding {
        case .utf8: return scalar.utf8.count
        case .utf16LE, .utf16BE: return scalar.value <= 0xFFFF ? 2 : 4
        case .utf32LE, .utf32BE: return 4
        case .cp949: return scalar.isASCII ? 1 : 2
        case .windows1252: return 1
        case .shiftJIS, .eucJP, .gb18030, .big5:
            preconditionFailure("Source widths are required for this encoding")
        }
    }
}

let textSearchLocale = Locale(identifier: "en_US_POSIX")

func canonicalFold(_ text: String) -> String {
    // Decompose before folding (notably for Greek combining iota), then decompose again.
    text.decomposedStringWithCanonicalMapping
        .folding(options: .caseInsensitive, locale: textSearchLocale)
        .decomposedStringWithCanonicalMapping
}

struct FoldedPattern: Sendable {
    private let pattern: [UInt32]
    private let fallback: [Int]
    /// The source start of each of the last `count` values, or -1 for none.
    private var starts: [Int]
    private var slot = 0
    private var length = 0

    var count: Int { pattern.count }

    init(_ query: String) throws {
        try self.init(folded: canonicalFold(query))
    }

    init(folded query: String) throws {
        let pattern = query.unicodeScalars.map(\.value)
        var fallback = Array(repeating: 0, count: pattern.count)
        var length = 0
        for i in 1..<max(1, pattern.count) {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            while length > 0 && pattern[i] != pattern[length] { length = fallback[length - 1] }
            if pattern[i] == pattern[length] { length += 1 }
            fallback[i] = length
        }
        self.pattern = pattern
        self.fallback = fallback
        starts = Array(repeating: -1, count: pattern.count)
    }

    mutating func append(_ value: UInt32, sourceStart: Int?, canEndMatch: Bool) -> Int? {
        starts[slot] = sourceStart ?? -1
        slot += 1
        if slot == count { slot = 0 }
        // KMP follows prefix links instead of rebuilding a candidate at every offset.
        while length > 0 && value != pattern[length] { length = fallback[length - 1] }
        if value == pattern[length] { length += 1 }
        guard length == count else { return nil }
        if canEndMatch, starts[slot] >= 0 {
            length = 0  // Accepted matches cannot overlap.
            return starts[slot]
        }
        length = fallback[length - 1]
        return nil
    }

    mutating func skip() { length = 0 }

    /// Appends the first `n` (1 to 3) values when no partial match is open and none of them can
    /// begin one: then only the ring position moves, and the skipped start slots are never read
    /// (a match is read back at its first value, which equals `pattern[0]`). False, changing
    /// nothing, otherwise.
    @inline(__always)
    mutating func appendIdle(_ a: UInt32, _ b: UInt32, _ c: UInt32, count n: Int) -> Bool {
        guard length == 0 else { return false }
        let first = pattern[0]
        guard a != first, n < 2 || b != first, n < 3 || c != first else { return false }
        slot += n
        while slot >= count { slot -= count }
        return true
    }
}

struct NormalizationBoundary {
    /// Per-scalar canonical decompositions, each part with whether it is a starter, and
    /// compositions of a starter with a following starter (nil when none): pure functions of
    /// their inputs that otherwise go through Foundation for every scalar.
    private struct Part {
        let scalar: Unicode.Scalar
        let isStarter: Bool
    }
    private static let cacheLimit = 1 << 16
    private var decompositions: [UInt32: [Part]] = [:]
    private var starterPairs: [UInt64: Unicode.Scalar?] = [:]
    private var starter: Unicode.Scalar?
    private var marks = String()
    private var markCount = 0

    mutating func startsUnit(_ scalar: Unicode.Scalar) -> Bool {
        // ASCII never combines backward in NFC.
        if scalar.isASCII {
            reset(to: scalar)
            return true
        }
        let value = scalar.value
        // Precomposed Hangul syllables never combine backward; LV syllables can combine forward with trailing Jamo.
        if (0xAC00...0xD7A3).contains(value) {
            reset(to: (value - 0xAC00).isMultiple(of: 28) ? scalar : nil)
            return true
        }
        // CJK Unified Ideographs neither decompose nor compose in NFC.
        if (0x4E00...0x9FFF).contains(value) {
            reset(to: nil)
            return true
        }

        var startsUnit = false
        let parts: [Part]
        if let cached = decompositions[value] {
            parts = cached
        } else {
            parts = String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars.map {
                Part(scalar: $0, isStarter: $0.properties.canonicalCombiningClass == .notReordered)
            }
            if decompositions.count >= Self.cacheLimit { decompositions.removeAll() }
            decompositions[value] = parts
        }
        for (index, entry) in parts.enumerated() {
            let part = entry.scalar
            if entry.isStarter {
                let composite = compose(with: part)
                if index == 0 { startsUnit = composite == nil }
                reset(to: composite ?? part)
            } else if starter != nil {
                // A scalar decomposes to at most four NFD scalars. With four
                // marks after a starter, at least one must remain uncomposed
                // and block backward composition of the next class-zero scalar.
                if markCount == 3 {
                    reset(to: nil)
                } else {
                    marks.unicodeScalars.append(part)
                    markCount += 1
                }
            }
        }
        return startsUnit
    }

    private mutating func compose(with next: Unicode.Scalar) -> Unicode.Scalar? {
        guard let starter else { return nil }
        guard markCount == 0 else { return composeUncached(starter, with: next) }
        let key = UInt64(starter.value) << 32 | UInt64(next.value)
        if let cached = starterPairs[key] { return cached }
        let composite = composeUncached(starter, with: next)
        if starterPairs.count >= Self.cacheLimit { starterPairs.removeAll() }
        starterPairs[key] = composite
        return composite
    }

    private func composeUncached(_ starter: Unicode.Scalar, with next: Unicode.Scalar) -> Unicode.Scalar? {
        // Apply the Unicode Hangul rules directly: corelibs Foundation can leave
        // an already-composed LV followed by a trailing Jamo uncombined.
        if markCount == 0 {
            let left = Int(starter.value)
            let right = Int(next.value)
            let l = left - 0x1100
            let v = right - 0x1161
            if (0..<19).contains(l) && (0..<21).contains(v) {
                return Unicode.Scalar(0xAC00 + (l * 21 + v) * 28)
            }
            let syllable = left - 0xAC00
            let t = right - 0x11A7
            if (0..<11172).contains(syllable) && syllable.isMultiple(of: 28) && (1..<28).contains(t) {
                return Unicode.Scalar(left + t)
            }
        }
        // A single NFC scalar means no mark remains to block composition.
        var suffix = String(starter) + marks
        suffix.unicodeScalars.append(next)
        let normalized = suffix.precomposedStringWithCanonicalMapping.unicodeScalars
        return normalized.count == 1 ? normalized.first : nil
    }

    private mutating func reset(to scalar: Unicode.Scalar?) {
        starter = scalar
        // Marks are only ever appended along with `markCount`.
        if markCount > 0 {
            marks.removeAll(keepingCapacity: true)
            markCount = 0
        }
    }
}

private struct Scan {
    private static let context = 40

    private struct SourceScalar {
        let value: Unicode.Scalar
        let byteOffset: UInt64
        let line: Int
    }

    private static let foldCacheLimit = 1 << 16
    private var pattern: FoldedPattern
    private var boundary = NormalizationBoundary()
    private var singleFolds: [UInt32: [UInt32]] = [:]
    private let limit: Int
    private let capacity: Int
    private var history: [SourceScalar] = []
    /// `end % capacity`, and the scalar at `end - 1`: the ones every scalar uses.
    private var writeSlot = 0
    private var lastScalar: Unicode.Scalar = "\0"
    private var end = 0
    private var unitStart = 0
    private var line = 1
    private var afterCR = false
    private var pending: [Range<Int>] = []
    private var matches: [TextSearchMatch] = []
    private var truncated = false

    init(query: String, limit: Int) throws {
        let pattern = try FoldedPattern(query)
        self.pattern = pattern
        self.limit = limit
        // Folding plus canonical decomposition never deletes a scalar. Retain
        // enough source scalars for any match, both sides of context, and a peek.
        capacity = pattern.count + 2 * Self.context + 1
    }

    private var atLimit: Bool { matches.count + pending.count == limit }
    var isFinished: Bool { atLimit && pending.isEmpty }

    mutating func append(_ scalar: Unicode.Scalar, at byte: UInt64) throws {
        // Wait for the next source scalar (or EOF) before committing the unit.
        // The unfinished unit and KMP prefix therefore survive chunk boundaries.
        if !atLimit && boundary.startsUnit(scalar) {
            try closeUnit(endsBeforeEOF: true)
        }
        if afterCR && scalar.value != 0x0A { line += 1 }
        let entry = SourceScalar(value: scalar, byteOffset: byte, line: line)
        afterCR = scalar.value == 0x0D
        if scalar.value == 0x0A || scalar.value == UInt32(TextLineBreak.lineSeparator)
            || scalar.value == UInt32(TextLineBreak.paragraphSeparator) { line += 1 }

        if history.count < capacity {
            history.append(entry)
        } else {
            history[writeSlot] = entry
        }
        writeSlot = writeSlot + 1 == capacity ? 0 : writeSlot + 1
        lastScalar = scalar
        end += 1
        while let first = pending.first, end - first.upperBound > Self.context {
            emitFirst()
        }
    }

    private mutating func closeUnit(endsBeforeEOF: Bool) throws {
        let unit = unitStart..<end
        unitStart = end
        guard !unit.isEmpty else { return }
        // An overlong unit cannot be part of any match. Do not materialize it,
        // even if an adversarial file runs combining marks across many chunks.
        guard unit.count <= pattern.count else {
            pattern.skip()
            return
        }

        let first = unit.count == 1 ? lastScalar : item(at: unit.lowerBound).value
        let matchStart: Int?
        if unit.count == 1 {
            let value = first.value
            if first.isASCII {
                let folded = (0x41...0x5A).contains(value) ? value + 0x20 : value
                if pattern.appendIdle(folded, 0, 0, count: 1) { return }
                matchStart = pattern.append(folded, sourceStart: unit.lowerBound, canEndMatch: true)
            } else if (0xAC00...0xD7A3).contains(value) {
                let sIndex = value - 0xAC00
                let l = 0x1100 + sIndex / 588
                let v = 0x1161 + (sIndex % 588) / 28
                let tIndex = sIndex % 28
                if pattern.appendIdle(l, v, 0x11A7 + tIndex, count: tIndex == 0 ? 2 : 3) { return }
                _ = pattern.append(l, sourceStart: unit.lowerBound, canEndMatch: false)
                if tIndex == 0 {
                    matchStart = pattern.append(v, sourceStart: nil, canEndMatch: true)
                } else {
                    _ = pattern.append(v, sourceStart: nil, canEndMatch: false)
                    matchStart = pattern.append(0x11A7 + tIndex, sourceStart: nil, canEndMatch: true)
                }
            } else if (0x4E00...0x9FFF).contains(value) {
                if pattern.appendIdle(value, 0, 0, count: 1) { return }
                matchStart = pattern.append(value, sourceStart: unit.lowerBound, canEndMatch: true)
            } else {
                matchStart = try feedGeneralUnit(unit)
            }
        } else {
            matchStart = try feedGeneralUnit(unit)
        }
        if let matchStart {
            try Task.checkCancellation()
            pending.append(matchStart..<end)
            if atLimit { truncated = endsBeforeEOF }
        }
    }

    private mutating func feedGeneralUnit(_ unit: Range<Int>) throws -> Int? {
        let folded: [UInt32]
        if unit.count == 1 {
            // Folding one scalar depends on nothing else; cache it.
            let value = item(at: unit.lowerBound).value.value
            if let cached = singleFolds[value] {
                folded = cached
            } else {
                folded = canonicalFold(text(in: unit)).unicodeScalars.map(\.value)
                if singleFolds.count >= Self.foldCacheLimit { singleFolds.removeAll() }
                singleFolds[value] = folded
            }
        } else {
            folded = canonicalFold(text(in: unit)).unicodeScalars.map(\.value)
        }
        var start: Int?
        for (offset, value) in folded.enumerated() {
            if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
            start = pattern.append(value, sourceStart: offset == 0 ? unit.lowerBound : nil,
                                   canEndMatch: offset == folded.count - 1)
        }
        return start
    }

    mutating func finish() throws -> TextSearchResult {
        if !atLimit { try closeUnit(endsBeforeEOF: false) }
        while !pending.isEmpty { emitFirst() }
        return TextSearchResult(matches: matches, isTruncated: truncated)
    }

    private func item(at index: Int) -> SourceScalar { history[index % capacity] }

    private func text(in range: Range<Int>, flatten: Bool = false) -> String {
        var text = ""
        for index in range {
            let scalar = item(at: index).value
            let space = flatten && (scalar.value == 0x09 || CharacterSet.newlines.contains(scalar))
            text.unicodeScalars.append(space ? " " : scalar)
        }
        return text
    }

    private mutating func emitFirst() {
        let range = pending.removeFirst()
        let radius = Self.context
        let left = max(0, range.lowerBound - radius)
        let bodyEnd = range.lowerBound + min(radius, range.count)
        let right = range.upperBound + min(radius, end - range.upperBound)
        let prefix = text(in: left..<bodyEnd, flatten: true)
        let suffix = text(in: range.upperBound..<right, flatten: true)
        let middle = bodyEnd < range.upperBound ? "…" : ""
        var snippet = (prefix + middle + suffix).trimmingCharacters(in: .whitespacesAndNewlines)
        if left > 0 { snippet = "…" + snippet }
        if right < end { snippet += "…" }
        let first = item(at: range.lowerBound)
        matches.append(TextSearchMatch(byteOffset: first.byteOffset, lineNumber: first.line, snippet: snippet))
    }
}
