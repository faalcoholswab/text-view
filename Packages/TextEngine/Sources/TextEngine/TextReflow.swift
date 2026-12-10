import Foundation

public enum TextReflow {
    public enum Mode: Sendable { case original, automatic, removeBreaks }

    // Reuse one plan across windows so their joins agree.
    public enum Plan: Sendable, Equatable {
        case preserve
        case hardWrapped(width: Int)
        case removeBreaks
    }

    private static let sampleBytes = 16 * 1024
    private static let minimumPlausibleWrapWidth = 16

    public static func plan(
        for mode: Mode, fileURL: URL, encodingOverride: TextEncodingKind? = nil
    ) async throws -> Plan {
        switch mode {
        case .original: return .preserve
        case .removeBreaks: return .removeBreaks
        case .automatic: break
        }
        let loader = try FileTextChunkLoader(fileURL: fileURL, encodingOverride: encodingOverride, chunkSize: sampleBytes)
        do {
            let range = await loader.contentRange
            let front = try await loader.chunk(at: range.lowerBound)
            var samples = [sample(from: front, in: range)]
            if front.byteRange.upperBound < range.upperBound {
                let width = UInt64(sampleBytes)
                let middle = range.lowerBound + (range.count >= sampleBytes * 3
                    ? (UInt64(range.count) - width) / 2 : width)
                let back = max(middle + width, range.upperBound - min(width, UInt64(range.count)))
                for offset in [middle, back] where offset < range.upperBound {
                    try Task.checkCancellation()
                    samples.append(sample(from: try await loader.chunk(at: offset), in: range))
                }
            }
            await loader.close()
            try Task.checkCancellation()
            return plan(for: mode, samples: samples)
        } catch {
            await loader.close()
            throw error
        }
    }

    private static func sample(from chunk: TextChunk, in content: Range<UInt64>) -> String {
        let units = TextUnits.utf16(chunk.text)
        let start = chunk.byteRange.lowerBound == content.lowerBound ? 0 : chunk.lineStarts.dropFirst().first?.utf16Offset
        guard let start else { return "" }
        let end = chunk.byteRange.upperBound == content.upperBound ? units.count
            : (units.lastIndex(where: TextLineBreak.contains).map { $0 + 1 } ?? start)
        guard start < end else { return "" }
        return TextUnits.string(units[start..<end])
    }

    public static func plan(for mode: Mode, samples: [String]) -> Plan {
        switch mode {
        case .original: return .preserve
        case .removeBreaks: return .removeBreaks
        case .automatic: break
        }
        var widths: [Int] = []
        var opportunities = 0
        for sample in samples {
            let units = TextUnits.utf16(sample)
            forEachBreak(in: units) { line, next in
                guard canJoin(line, next) else { return }
                opportunities += 1
                if let width = continuationWidth(line, next, in: units) { widths.append(width) }
            }
        }
        guard opportunities >= 4, widths.count >= (opportunities + 1) / 2 else { return .preserve }
        widths.sort()
        var left = 0
        var bestCount = 0
        var bestWidth = 0
        for (right, width) in widths.enumerated() where width >= minimumPlausibleWrapWidth {
            while widths[left] < minimumWidth(for: width) { left += 1 }
            let count = right - left + 1
            if count >= bestCount { (bestCount, bestWidth) = (count, width) }
        }
        return bestCount >= (opportunities + 1) / 2 ? .hardWrapped(width: bestWidth) : .preserve
    }

    // A space replacing CRLF maps to the LF byte.
    public static func apply(_ plan: Plan, units: inout [UInt16], byteOffsets: inout [UInt64]) {
        precondition(units.count == byteOffsets.count, "A source byte is required for every UTF-16 unit")
        guard plan != .preserve, !units.isEmpty else { return }
        var display: [UInt16] = []
        var offsets: [UInt64] = []
        var cursor = 0
        forEachBreak(in: units) { line, next in
            guard canJoin(line, next) else { return }
            if case .hardWrapped(let width) = plan {
                guard let actual = continuationWidth(line, next, in: units), actual >= minimumWidth(for: width) else { return }
            }
            let start = line.body.upperBound
            let end = next.body.lowerBound
            display.append(contentsOf: units[cursor..<start])
            offsets.append(contentsOf: byteOffsets[cursor..<start])
            if needsJoinSpace(before: start, after: end, in: units) {
                display.append(0x20)
                offsets.append(byteOffsets[end - 1])
            }
            cursor = end
        }
        guard cursor > 0 else { return }
        display.append(contentsOf: units[cursor...])
        offsets.append(contentsOf: byteOffsets[cursor...])
        units = display
        byteOffsets = offsets
    }

    private struct Line {
        let body: Range<Int>
        let paragraphEnd: Bool
        let trimmed: Range<Int>
    }

    private static func forEachBreak(in units: [UInt16], _ visit: (Line, Line) -> Void) {
        var start = 0
        var previous: Line?
        while start < units.count {
            var end = start
            while end < units.count, !TextLineBreak.contains(units[end]) { end += 1 }
            var left = start
            var right = end
            while left < right, isSpace(units[left]) { left += 1 }
            while right > left, isSpace(units[right - 1]) { right -= 1 }
            let paragraphEnd = end < units.count && units[end] == TextLineBreak.paragraphSeparator
            let line = Line(body: start..<end, paragraphEnd: paragraphEnd, trimmed: left..<right)
            if let previous { visit(previous, line) }
            previous = line
            start = end + 1
            if start < units.count, TextLineBreak.isCRLF(units[end], units[start]) { start += 1 }
        }
    }

    private static func canJoin(_ line: Line, _ next: Line) -> Bool {
        !line.paragraphEnd && !line.trimmed.isEmpty && !next.trimmed.isEmpty
    }

    private static func continuationWidth(_ line: Line, _ next: Line, in units: [UInt16]) -> Int? {
        guard next.body.lowerBound == next.trimmed.lowerBound,
              !structureStart.contains(units[next.trimmed.lowerBound]),
              !structureStart.contains(units[line.trimmed.lowerBound]) else { return nil }
        let trailing = units[line.trimmed].last { !closingPunctuation.contains($0) }
        guard let trailing, !sentenceEnd.contains(trailing) else { return nil }
        func isHeading(_ range: Range<Int>) -> Bool {
            TextChapterDetector.mayBeBuiltInHeading(units[range])
                && TextChapterDetector.heading(in: TextUnits.string(units[range])) != nil
        }
        guard !isHeading(line.trimmed), !isHeading(next.trimmed) else { return nil }
        return TextUnits.simpleCharacterCount(units[line.trimmed]) ?? TextUnits.string(units[line.trimmed]).count
    }

    private static func minimumWidth(for width: Int) -> Int { width - width / 5 }
    private static func needsJoinSpace(before start: Int, after end: Int, in units: [UInt16]) -> Bool {
        guard !isSpace(units[start - 1]), !isSpace(units[end]) else { return false }
        guard let left = scalarBefore(start, in: units), let right = scalarAt(end, in: units) else { return true }
        return !(isUnspacedCJK(left) && isUnspacedCJK(right))
    }

    private static func decodeSurrogatePair(_ lead: UInt16, _ trail: UInt16) -> UInt32 {
        0x10000 + ((UInt32(lead) - 0xD800) << 10) + (UInt32(trail) - 0xDC00)
    }

    private static func scalarBefore(_ index: Int, in units: [UInt16]) -> UInt32? {
        let last = units[index - 1]
        if UTF16.isTrailSurrogate(last), index >= 2, UTF16.isLeadSurrogate(units[index - 2]) {
            return decodeSurrogatePair(units[index - 2], last)
        }
        return UTF16.isLeadSurrogate(last) || UTF16.isTrailSurrogate(last) ? nil : UInt32(last)
    }

    private static func scalarAt(_ index: Int, in units: [UInt16]) -> UInt32? {
        let first = units[index]
        if UTF16.isLeadSurrogate(first), index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) {
            return decodeSurrogatePair(first, units[index + 1])
        }
        return UTF16.isLeadSurrogate(first) || UTF16.isTrailSurrogate(first) ? nil : UInt32(first)
    }

    private static func isUnspacedCJK(_ scalar: UInt32) -> Bool {
        switch scalar {
        case 0x3001...0x303F, 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFE10...0xFE1F,
             0xFE30...0xFE4F, 0xFF01...0xFF60, 0xFF61...0xFF9F, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        if unit < 0x80 { return unit == 0x09 || unit == 0x20 }
        return Unicode.Scalar(unit).map { CharacterSet.whitespaces.contains($0) } ?? false
    }

    private static let structureStart = Set("\"'“‘「『〈《[(<{#*-=─━•·※★☆◆◇■□–—".utf16)
    private static let closingPunctuation = Set("\"'”’」』〉》)]}»".utf16)
    private static let sentenceEnd = Set(".!?。！？…．｡".utf16)
}
