import Foundation

public enum TranslationResponseError: Error, Equatable, Sendable {
    case noMarkers
    case missingMarker(Int)
    case duplicateMarker(Int)
    case unexpectedMarker(Int)
    case outOfOrder(expected: Int, found: Int)
    case emptySegment(Int)
}

public enum TranslationResponseParser {
    public struct Marked: Equatable, Sendable {
        public let marker: Int
        public let text: String
    }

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
        let start: String.Index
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

    // Footnotes in source text must not be echoed as translation segment markers.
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

    private static func leadingMarker(in text: Substring) -> (Int, Substring)? {
        guard let number = markerNumber(at: text.startIndex, in: text) else { return nil }
        var index = number.end
        if index < text.endIndex, [":", ".", ")", "："].contains(text[index]) {
            let next = text.index(after: index)
            if text[index] != "." || next == text.endIndex || text[next] == " " || text[next] == "\t" {
                index = next
            }
        }
        return (number.value, text[index...].drop { $0 == " " || $0 == "\t" })
    }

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
        guard let scalar = character.unicodeScalars.first, (0xFF10...0xFF19).contains(scalar.value) else { return nil }
        return Int(scalar.value - 0xFF10)
    }
}
