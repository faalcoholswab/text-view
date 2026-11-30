import Foundation

public enum TextReflow {
    public enum Mode: Sendable { case original, automatic, removeBreaks }

    /// Resolve once per file and encoding; reuse it across display windows.
    public enum Plan: Sendable, Equatable {
        case preserve
        case hardWrapped(width: Int)
        case removeBreaks
    }

    private static let sampleBytes = 16 * 1024
    // Narrow clusters are more likely short verse, list items or dialogue than hard wrapping.
    private static let minimumPlausibleWrapWidth = 16

    /// Resolve `.automatic` from bounded, independently decoded front, middle
    /// and back samples. The other modes do not need to open the file.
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
        // A sample can start/end mid-line; avoid treating fragments as short lines.
        let start = chunk.byteRange.lowerBound == content.lowerBound ? 0 : chunk.lineStarts.dropFirst().first?.utf16Offset
        guard let start else { return "" }
        let end = chunk.byteRange.upperBound == content.upperBound ? units.count
            : (units.lastIndex(where: TextLineBreak.contains).map { $0 + 1 } ?? start)
        guard start < end else { return "" }
        return TextUnits.string(units[start..<end])
    }

    /// Samples are independent spans of complete lines (never joined to one another).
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
        // Estimate width from the densest [80%, 100%] band rather than the
        // maximum, which may be a single long line. Prefer the higher width on ties.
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

    /// Preserves the 1:1 display-unit/offset mapping. A space replacing a
    /// break points to that break's final source unit (LF for CRLF).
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
            if !isSpace(units[start - 1]) && !isSpace(units[end]) {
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
    private static func isSpace(_ unit: UInt16) -> Bool {
        if unit < 0x80 { return unit == 0x09 || unit == 0x20 }
        return Unicode.Scalar(unit).map { CharacterSet.whitespaces.contains($0) } ?? false
    }

    private static let structureStart = Set("\"'“‘「『〈《[(<{#*-=─━•·※★☆◆◇■□–—".utf16)
    private static let closingPunctuation = Set("\"'”’」』〉》)]}»".utf16)
    private static let sentenceEnd = Set(".!?。！？…．｡".utf16)
}
