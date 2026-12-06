import Foundation

public struct TranslationSegment: Hashable, Codable, Sendable, Identifiable {
    public struct ID: Hashable, Codable, Sendable {
        public let paragraph: Int
        public let part: Int

        public init(paragraph: Int, part: Int) {
            self.paragraph = paragraph
            self.part = part
        }
    }

    public let paragraph: Int
    public let part: Int
    public let text: String

    public init(paragraph: Int, part: Int = 0, text: String) {
        self.paragraph = paragraph
        self.part = part
        self.text = text
    }

    public var id: ID { ID(paragraph: paragraph, part: part) }
}

public struct TranslationBatch: Hashable, Sendable {
    public let segments: [TranslationSegment]

    public init(segments: [TranslationSegment]) {
        self.segments = segments
    }

    public var markedText: String {
        segments.enumerated().map { "[\($0.offset + 1)] \($0.element.text)" }.joined(separator: "\n")
    }

    public var characterCount: Int { markedText.count }

    public func halves() -> (TranslationBatch, TranslationBatch)? {
        guard segments.count > 1 else { return nil }
        let middle = segments.count / 2
        return (TranslationBatch(segments: Array(segments[..<middle])), TranslationBatch(segments: Array(segments[middle...])))
    }
}

public enum TranslationBatcher {
    public static func segments(fromParagraphs paragraphs: [String], maxCharacters: Int) -> [TranslationSegment] {
        var result: [TranslationSegment] = []
        for (index, paragraph) in paragraphs.enumerated() {
            let line = TranslationResponseParser.neutralizingMarkers(in: singleLine(paragraph))
            guard !line.isEmpty else { continue }
            for (part, piece) in pieces(of: line, limit: max(1, maxCharacters)).enumerated() {
                result.append(TranslationSegment(paragraph: index, part: part, text: piece))
            }
        }
        return result
    }

    public static func batches(for segments: [TranslationSegment], maxCharacters: Int, maxSegments: Int) -> [TranslationBatch] {
        var result: [TranslationBatch] = []
        var current: [TranslationSegment] = []
        var length = 0
        let segmentLimit = max(1, maxSegments)
        for segment in segments {
            let cost = "[\(current.count + 1)] ".count + segment.text.count + (current.isEmpty ? 0 : 1)
            if !current.isEmpty, length + cost > maxCharacters || current.count >= segmentLimit {
                result.append(TranslationBatch(segments: current))
                current = []
                length = 0
            }
            length += "[\(current.count + 1)] ".count + segment.text.count + (current.isEmpty ? 0 : 1)
            current.append(segment)
        }
        if !current.isEmpty { result.append(TranslationBatch(segments: current)) }
        return result
    }

    public static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    public static func paragraphs(from translations: [TranslationSegment.ID: String]) -> [Int: String] {
        let grouped = Dictionary(grouping: translations, by: { $0.key.paragraph })
        return grouped.mapValues { parts in
            parts.sorted { $0.key.part < $1.key.part }.map(\.value).reduce(into: "") { joined, piece in
                if let last = joined.last, let first = piece.first, needsSpace(between: last, and: first) {
                    joined += " "
                }
                joined += piece
            }
        }
    }

    private static func needsSpace(between left: Character, and right: Character) -> Bool {
        guard !left.isWhitespace, !right.isWhitespace else { return false }
        return !(isCJK(left) || isCJK(right))
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF: return true
        default: return false
        }
    }

    private static func pieces(of line: String, limit: Int) -> [String] {
        guard line.count > limit else { return [line] }
        var sentences: [String] = []
        var sentence = ""
        for character in line {
            sentence.append(character)
            if sentenceEnders.contains(character) {
                sentences.append(sentence)
                sentence = ""
            }
        }
        if !sentence.isEmpty { sentences.append(sentence) }
        var result: [String] = []
        var current = ""
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { result.append(trimmed) }
            current = ""
        }
        for sentence in sentences {
            if current.count + sentence.count > limit { flush() }
            if sentence.count > limit {
                var rest = Substring(sentence)
                while rest.count > limit {
                    let window = rest.prefix(limit)
                    let cut = window.lastIndex(where: { $0 == " " }).map { rest.index(after: $0) } ?? window.endIndex
                    current = String(rest[..<cut])
                    flush()
                    rest = rest[cut...]
                }
                current = String(rest)
            } else {
                current += sentence
            }
        }
        flush()
        return result
    }

    private static let sentenceEnders: Set<Character> = [".", "!", "?", "。", "！", "？", "\u{2026}"]
}
