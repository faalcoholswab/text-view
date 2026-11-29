import Foundation

/// Ready-made rules for heading styles the built-in detection leaves out.
public enum TextChapterRulePreset: String, CaseIterable, Sendable {
    /// `12. Title`.
    case numberDot
    /// `12. Title`, except lines ending in a period, such as numbered choices in the text.
    case numberDotExceptPeriodEnd
    /// `12. Title(2)`: only lines ending in a part number in parentheses.
    case numberDotWithPartNumber
    /// `[12] Title`.
    case bracketedNumber
    /// `#12 Title`.
    case hashNumber
    /// A line with only a number.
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
    /// Built-in detection finds the heading wherever it appears.
    case builtIn
    /// Built-in detection finds the heading only when it is set apart from running text, and no rule fits it.
    case builtInWhenSetApart
    /// A rule that finds the heading.
    case rule(String)
    /// No rule could be built: the heading has no number or symbol before its title,
    /// or the detector never treats the line as a heading.
    case unrecognized
}

extension TextChapterRules {
    /// `raw` as one entry per line, without `removed`, then with each of `added` not already there.
    public static func editing(_ raw: String, adding added: [String] = [], removing removed: [String] = []) -> String {
        var result = entries(in: raw).filter { !removed.contains($0) }
        for entry in added where !result.contains(entry) {
            result.append(entry)
        }
        return result.joined(separator: "\n")
    }

    /// A rule for headings shaped like `heading`: a preset when one fits, otherwise one built from
    /// the number and symbols before the title. Unless `heading` ends in a period, the rule skips
    /// lines that do, which keeps numbered sentences in the text out of the contents.
    public static func suggestion(forHeading heading: String) -> TextChapterRuleSuggestion {
        let line = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return .unrecognized }
        let builtIn = TextChapterDetector.heading(in: line)
        // Other built-in headings are dropped next to some lines, such as a sentence continuing below.
        if builtIn?.layout == .explicit { return .builtIn }
        let presets: [TextChapterRulePreset] = [
            .numberDotExceptPeriodEnd, .numberDot, .bracketedNumber, .hashNumber, .numberOnly,
        ]
        let candidates = presets.map(\.rule) + [inferredRule(for: line)].compactMap { $0 }
        // A rule match is explicit; any other layout is the built-in detection, not the rule.
        for rule in candidates
        where TextChapterDetector.heading(in: line, rules: TextChapterRules(parsing: rule))?.layout == .explicit {
            return .rule(rule)
        }
        return builtIn == nil ? .unrecognized : .builtInWhenSetApart
    }

    private static func inferredRule(for line: String) -> String? {
        var markerEnd = line.firstIndex(where: \.isLetter) ?? line.endIndex
        if !line[..<markerEnd].contains(where: { !$0.isWhitespace }) {
            // A word and then a number, as in `Scene 3` or `막간 2`.
            let word = line.prefix { $0.isLetter }
            let rest = line[word.endIndex...]
            let spacing = rest.prefix { $0.isWhitespace }
            let number = rest[spacing.endIndex...].prefix(while: isDecimalDigit)
            guard !number.isEmpty else { return nil }
            markerEnd = number.endIndex
        }
        // A unit after the number such as `화` or `ch`, then marks such as `>` or `:`, and the space
        // before the title are part of the format; a word after them starts the title.
        if markerEnd > line.startIndex, isDecimalDigit(line[line.index(before: markerEnd)]) {
            let unit = line[markerEnd...].prefix { $0.isLetter }
            // Letters running to the line end are a title glued to a unit, as in `3화시작`.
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
                // A literal comma would split the rule into two entries.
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

    /// Characters `\d` matches.
    private static func isDecimalDigit(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.first?.properties.numericType == .decimal
    }
}

/// Chapter rules recently replaced by applying others, newest first, so a change can be undone.
public struct TextChapterRuleHistory: Hashable, Sendable, RawRepresentable {
    public static let capacity = 3

    public private(set) var entries: [String]

    public init() {
        entries = []
    }

    /// Notes that applying `current` replaced `previous`.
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
