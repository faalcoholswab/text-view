import Foundation

/// Why a model response does not match its batch.
public enum TranslationResponseError: Error, Equatable, Sendable {
    case noMarkers
    case missingMarker(Int)
    case duplicateMarker(Int)
    case unexpectedMarker(Int)
    case outOfOrder(expected: Int, found: Int)
    case emptySegment(Int)
}

/// Reads `[n] text` lines back from a model response and checks them against the batch: every
/// marker from 1 to the segment count exactly once, in order, each with text.
public enum TranslationResponseParser {
    public struct Marked: Equatable, Sendable {
        public let marker: Int
        public let text: String
    }

    /// The translations in batch order, or the first schema violation. Text before the first
    /// marker (a preamble such as "Here is the translation:") is ignored. A single-segment
    /// batch also accepts an unmarked answer.
    public static func parse(_ response: String, expectedCount: Int) -> Result<[String], TranslationResponseError> {
        let marked = markedLines(response)
        guard !marked.isEmpty else {
            let whole = response.trimmingCharacters(in: .whitespacesAndNewlines)
            if expectedCount == 1, !whole.isEmpty { return .success([whole]) }
            return .failure(.noMarkers)
        }
        if let error = validate(marked.map(\.marker), expectedCount: expectedCount) { return .failure(error) }
        for line in marked where line.text.isEmpty { return .failure(.emptySegment(line.marker)) }
        return .success(marked.map(\.text))
    }

    /// The marker sequence's first violation, checked as duplicates, then markers outside
    /// 1…`expectedCount`, then missing markers, then order.
    public static func validate(_ markers: [Int], expectedCount: Int) -> TranslationResponseError? {
        guard !markers.isEmpty else { return .noMarkers }
        var seen = Set<Int>()
        for marker in markers where !seen.insert(marker).inserted { return .duplicateMarker(marker) }
        if let outside = markers.first(where: { $0 < 1 || $0 > expectedCount }) { return .unexpectedMarker(outside) }
        if let missing = (1...max(expectedCount, 1)).first(where: { !seen.contains($0) }) { return .missingMarker(missing) }
        for (position, marker) in markers.enumerated() where marker != position + 1 {
            return .outOfOrder(expected: position + 1, found: marker)
        }
        return nil
    }

    /// Marked segments in response order. Every `[n]` (ASCII or full-width brackets, optionally
    /// followed by `:`, `.` or `)`) at the start of a line or after whitespace opens segment `n`,
    /// so markers a model runs together on one line ("[1] a [3] b [2] c") are all validated;
    /// unmarked lines continue the open segment. Source text never carries such markers:
    /// `TranslationBatcher` rewrites them before sending.
    public static func markedLines(_ response: String) -> [Marked] {
        var result: [(marker: Int, text: String)] = []
        let lines = response.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for rawLine in lines {
            let line = Substring(rawLine.trimmingCharacters(in: .whitespaces))
            let tokens = markerTokens(in: line)
            let leading = line[..<(tokens.first?.start ?? line.endIndex)].trimmingCharacters(in: .whitespaces)
            if !result.isEmpty, !leading.isEmpty { result[result.count - 1].text += "\n" + leading }
            for (position, token) in tokens.enumerated() {
                let end = position + 1 < tokens.count ? tokens[position + 1].start : line.endIndex
                result.append((token.marker, String(line[token.content..<end])))
            }
        }
        return result.map { Marked(marker: $0.marker, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private struct MarkerToken {
        let marker: Int
        /// Where the bracket opens.
        let start: String.Index
        /// Where the segment text begins.
        let content: String.Index
    }

    private static func markerTokens(in line: Substring) -> [MarkerToken] {
        var tokens: [MarkerToken] = []
        var index = line.startIndex
        while index < line.endIndex {
            if openers.contains(line[index]),
               index == line.startIndex || line[line.index(before: index)].isWhitespace,
               let (marker, rest) = leadingMarker(in: line[index...]) {
                tokens.append(MarkerToken(marker: marker, start: index, content: rest.startIndex))
                index = rest.startIndex
            } else {
                index = line.index(after: index)
            }
        }
        return tokens
    }

    /// Rewrites marker-like text in source paragraphs (footnote references such as "[12]") to
    /// "(12)", so the response parser can treat every bracketed number as a segment marker.
    public static func neutralizingMarkers(in text: String) -> String {
        let line = Substring(text)
        var result = ""
        var index = line.startIndex
        while index < line.endIndex {
            if openers.contains(line[index]), let number = markerNumber(at: index, in: line) {
                result += "(\(number.value))"
                index = number.end
            } else {
                result.append(line[index])
                index = line.index(after: index)
            }
        }
        return result
    }

    private static let openers: Set<Character> = ["[", "［"]
    private static let closers: Set<Character> = ["]", "］"]

    /// `[n]` at the start of `text` and what follows it.
    private static func leadingMarker(in text: Substring) -> (Int, Substring)? {
        guard let number = markerNumber(at: text.startIndex, in: text) else { return nil }
        var index = number.end
        if index < text.endIndex, [":", ".", ")", "："].contains(text[index]) { index = text.index(after: index) }
        return (number.value, text[index...].drop { $0 == " " || $0 == "\t" })
    }

    /// `[digits]` opening at `start`: its number and the index after the closing bracket.
    private static func markerNumber(at start: String.Index, in text: Substring) -> (value: Int, end: String.Index)? {
        guard start < text.endIndex, openers.contains(text[start]) else { return nil }
        var index = text.index(after: start)
        var digits = ""
        while index < text.endIndex, let value = digitValue(text[index]) {
            digits.append(Character(String(value)))
            index = text.index(after: index)
        }
        guard !digits.isEmpty, digits.count <= 6, index < text.endIndex, closers.contains(text[index]),
              let number = Int(digits) else { return nil }
        return (number, text.index(after: index))
    }

    private static func digitValue(_ character: Character) -> Int? {
        if let ascii = character.wholeNumberValue, character.isASCII { return ascii }
        // Full-width digits ０-９.
        guard let scalar = character.unicodeScalars.first, (0xFF10...0xFF19).contains(scalar.value) else { return nil }
        return Int(scalar.value - 0xFF10)
    }
}
