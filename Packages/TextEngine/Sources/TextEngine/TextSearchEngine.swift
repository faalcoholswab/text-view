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
            let scalars = chunk.text.unicodeScalars
            let candidateWidths = (encoding.hasLegacyMultibyteUnits && encoding != .cp949)
                || ((encoding == .utf8 || encoding == .cp949) && scalars.contains("\u{FFFD}"))
                ? try await loader.sourceScalarWidths(in: chunk) : nil
            let rawWidths = candidateWidths.flatMap { $0.count == scalars.count ? $0 : nil }
            if candidateWidths != nil, rawWidths == nil { throw TextLoadingError.readFailed }
            for (index, scalar) in scalars.enumerated() {
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                let width = rawWidths.map { Int($0[index]) } ?? encodedWidth(of: scalar, as: encoding)
                try scan.append(scalar, at: byte)
                byte += min(UInt64(width), end - byte)
                if scan.isFinished { break }
            }
            didScanChunk?(chunk.byteRange)
            try Task.checkCancellation()
            if scan.isFinished || end == loader.fileSize { break }
            try await beforeChunk?()
            nextChunk = try await loader.chunk(after: chunk)
        }
        return try scan.finish()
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
    private var starts: [Int?]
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
        starts = Array(repeating: nil, count: pattern.count)
    }

    mutating func append(_ value: UInt32, sourceStart: Int?, canEndMatch: Bool) -> Int? {
        starts[slot] = sourceStart
        slot += 1
        if slot == count { slot = 0 }
        // KMP follows prefix links instead of rebuilding a candidate at every offset.
        while length > 0 && value != pattern[length] { length = fallback[length - 1] }
        if value == pattern[length] { length += 1 }
        guard length == count else { return nil }
        if canEndMatch, let start = starts[slot] {
            length = 0  // Accepted matches cannot overlap.
            return start
        }
        length = fallback[length - 1]
        return nil
    }

    mutating func skip() { length = 0 }
}

struct NormalizationBoundary {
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
        let decomposition = String(scalar).decomposedStringWithCanonicalMapping
        for (index, part) in decomposition.unicodeScalars.enumerated() {
            if part.properties.canonicalCombiningClass == .notReordered {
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

    private func compose(with next: Unicode.Scalar) -> Unicode.Scalar? {
        guard let starter else { return nil }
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
        marks.removeAll(keepingCapacity: true)
        markCount = 0
    }
}

private struct Scan {
    private static let context = 40

    private struct SourceScalar {
        let value: Unicode.Scalar
        let byteOffset: UInt64
        let line: Int
    }

    private var pattern: FoldedPattern
    private var boundary = NormalizationBoundary()
    private let limit: Int
    private let capacity: Int
    private var history: [SourceScalar] = []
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
        if scalar.value == 0x0A { line += 1 }

        if history.count < capacity {
            history.append(entry)
        } else {
            history[end % capacity] = entry
        }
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

        let first = item(at: unit.lowerBound).value
        let matchStart: Int?
        if unit.count == 1 {
            let value = first.value
            if first.isASCII {
                let folded = (0x41...0x5A).contains(value) ? value + 0x20 : value
                matchStart = pattern.append(folded, sourceStart: unit.lowerBound, canEndMatch: true)
            } else if (0xAC00...0xD7A3).contains(value) {
                let sIndex = value - 0xAC00
                let l = 0x1100 + sIndex / 588
                let v = 0x1161 + (sIndex % 588) / 28
                let tIndex = sIndex % 28
                _ = pattern.append(l, sourceStart: unit.lowerBound, canEndMatch: false)
                if tIndex == 0 {
                    matchStart = pattern.append(v, sourceStart: nil, canEndMatch: true)
                } else {
                    _ = pattern.append(v, sourceStart: nil, canEndMatch: false)
                    matchStart = pattern.append(0x11A7 + tIndex, sourceStart: nil, canEndMatch: true)
                }
            } else if (0x4E00...0x9FFF).contains(value) {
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
        let folded = canonicalFold(text(in: unit)).unicodeScalars
        var index = folded.startIndex
        var offset = 0
        var start: Int?
        while index < folded.endIndex {
            if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
            let next = folded.index(after: index)
            start = pattern.append(folded[index].value,
                                   sourceStart: offset == 0 ? unit.lowerBound : nil,
                                   canEndMatch: next == folded.endIndex)
            index = next
            offset += 1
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
