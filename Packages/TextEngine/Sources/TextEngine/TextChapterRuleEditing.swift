import Foundation

public enum TextChapterRulePreset: String, CaseIterable, Sendable {
    case numberDot
    case numberDotExceptPeriodEnd
    case numberDotWithPartNumber
    case bracketedNumber
    case hashNumber
    case numberOnly

    public var rule: String {
        switch self {
        case .numberDot: return #"re:^\d+\.\s"#
        case .numberDotExceptPeriodEnd: return #"re:^\d+\.\s.*[^.]$"#
        case .numberDotWithPartNumber: return #"re:^\d+\.\s.+\(\d+\)$"#
        case .bracketedNumber: return #"re:^\[\s*\d+\s*\]"#
        case .hashNumber: return #"re:^#\d+"#
        case .numberOnly: return #"re:^\d+$"#
        }
    }
}

public enum TextChapterRuleSuggestion: Hashable, Sendable {
    case builtIn
    case builtInWhenSetApart
    case rule(String)
    case unrecognized
}

extension TextChapterRules {
    public static func editing(_ raw: String, adding added: [String] = [], removing removed: [String] = []) -> String {
        var result = entries(in: raw).filter { !removed.contains($0) }
        for entry in added where !result.contains(entry) {
            result.append(entry)
        }
        return result.joined(separator: "\n")
    }

    public static func suggestion(forHeading heading: String) -> TextChapterRuleSuggestion {
        let line = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return .unrecognized }
        let builtIn = TextChapterDetector.heading(in: line)
        if builtIn?.layout == .explicit { return .builtIn }
        let presets: [TextChapterRulePreset] = [
            .numberDotExceptPeriodEnd, .numberDot, .bracketedNumber, .hashNumber, .numberOnly,
        ]
        let candidates = presets.map(\.rule) + [inferredRule(for: line)].compactMap { $0 }
        for rule in candidates
        where TextChapterDetector.heading(in: line, rules: TextChapterRules(parsing: rule))?.layout == .explicit {
            return .rule(rule)
        }
        return builtIn == nil ? .unrecognized : .builtInWhenSetApart
    }

    private static func inferredRule(for line: String) -> String? {
        var markerEnd = line.firstIndex(where: \.isLetter) ?? line.endIndex
        if !line[..<markerEnd].contains(where: { !$0.isWhitespace }) {
            let word = line.prefix { $0.isLetter }
            let rest = line[word.endIndex...]
            let spacing = rest.prefix { $0.isWhitespace }
            let number = rest[spacing.endIndex...].prefix(while: isDecimalDigit)
            guard !number.isEmpty else { return nil }
            markerEnd = number.endIndex
        }
        if markerEnd > line.startIndex, isDecimalDigit(line[line.index(before: markerEnd)]) {
            let unit = line[markerEnd...].prefix { $0.isLetter }
            markerEnd = unit.endIndex == line.endIndex && !unit.isEmpty ? line.index(after: markerEnd) : unit.endIndex
            markerEnd = line[markerEnd...].firstIndex { $0.isLetter || $0.isWhitespace } ?? line.endIndex
        }
        markerEnd = line[markerEnd...].firstIndex { !$0.isWhitespace } ?? line.endIndex
        let marker = line[..<markerEnd]

        var pattern = "^"
        var index = marker.startIndex
        while index < marker.endIndex {
            let character = marker[index]
            if isDecimalDigit(character) {
                index = marker[index...].firstIndex { !isDecimalDigit($0) } ?? marker.endIndex
                pattern += #"\d+"#
            } else if character.isWhitespace {
                index = marker[index...].firstIndex { !$0.isWhitespace } ?? marker.endIndex
                pattern += #"\s+"#
            } else {
                // A literal comma would split the stored regex into two rules.
                pattern += character == "," ? #"\x2C"# : NSRegularExpression.escapedPattern(for: String(character))
                index = marker.index(after: index)
            }
        }
        if marker.endIndex == line.endIndex {
            pattern += "$"
        } else if line.last != "." {
            pattern += ".*[^.]$"
        }
        return "re:" + pattern
    }

    private static func isDecimalDigit(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.first?.properties.numericType == .decimal
    }
}

public struct TextChapterRuleHistory: Hashable, Sendable, RawRepresentable {
    public static let capacity = 3

    public private(set) var entries: [String]

    public init() {
        entries = []
    }

    public mutating func record(replacing previous: String, with current: String) {
        guard previous != current else { return }
        entries.removeAll { $0 == previous || $0 == current }
        entries.insert(previous, at: 0)
        entries = Array(entries.prefix(Self.capacity))
    }

    public init?(rawValue: String) {
        guard let entries = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)) else { return nil }
        self.entries = Array(entries.prefix(Self.capacity))
    }

    public var rawValue: String {
        guard let data = try? JSONEncoder().encode(entries) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}
