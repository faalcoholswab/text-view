import Foundation

/// Reads a series title and volume or episode number from a web-novel or comic filename.
///
/// The rules are fixed and order-independent of locale:
/// 1. The book extension is dropped, the text is NFKC-normalized (full-width digits and brackets become
///    ASCII) and `_` reads as a space.
/// 2. Bracketed groups (`[]`, `()`, `{}`, `【】`, `〔〕`) holding a volume marker are unwrapped; every other
///    group is an author/group/status tag and is removed.
/// 3. A volume needs an explicit marker: `N권`, `제N권`, `N巻`/`第N巻`, `N冊`, `Vol.N`, `Volume N`, `vN`; an
///    episode marker (`N화`, `제N화`, `N話`/`第N話`, `Ch.N`, `Chapter N`, `Ep.N`) is used only when no volume
///    marker exists. Numbers may be decimal (`12.5`) or a range (`1-5권`, `1~5권`). Among markers of the
///    same kind the leftmost wins. A bare number (`Fahrenheit 451`) is never a volume, so the result is nil.
/// 4. The series title is the text before the first marker, else the text after the chosen one, else the first removed
///    tag; status words (완결, 完, END, 합본, …) and separators are trimmed from it.
public enum FilenameSeriesParser {
    public static func parse(_ filename: String) -> SeriesInfo? {
        let lastComponent = filename.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        var name = droppingBookExtension(lastComponent.precomposedStringWithCompatibilityMapping)
            .replacingOccurrences(of: "_", with: " ")
        var tags: [String] = []
        name = unwrappingBrackets(in: name, tags: &tags)
        guard let (marker, titleEnd) = bestMarker(in: name) else { return nil }
        let candidates = [
            String(name[..<titleEnd]),
            String(name[marker.range.upperBound...]),
        ] + tags
        guard let title = candidates.lazy.map(cleanedTitle).first(where: { !$0.isEmpty }) else { return nil }
        return SeriesInfo(
            seriesTitle: title, volumeNumber: marker.number,
            volumeLabel: name[marker.range].trimmingCharacters(in: .whitespaces),
            volumeRangeEnd: marker.rangeEnd
        )
    }

    private enum MarkerKind: Int { case volume, episode }

    private struct Rule {
        let kind: MarkerKind
        let regex: NSRegularExpression
    }

    private struct Marker {
        let kind: MarkerKind
        let range: Range<String.Index>
        let number: Double
        let rangeEnd: Double?
    }

    private static let extraExtensions: Set<String> = ["cb7", "cbt", "rar", "7z", "tar", "mobi", "azw3"]

    private static let number = #"(\d+(?:\.\d+)?)"#
    private static let rangeTail = #"(?:\s*[-~〜]\s*"# + number + ")?"
    private static let statusWords = "완결|완|합본|完結|完结|完|合本|END|Fin"
    private static let volumeUnits = "권|巻|卷|冊|册"
    private static let episodeUnits = "화|話|话"
    /// A CJK unit may be followed directly by a status word (`12권완결`) but not by other letters or digits.
    private static let unitEnd = #"(?=$|[^\p{L}\p{N}]|"# + statusWords + ")"
    private static let latinEnd = #"(?![\p{L}\p{N}])"#

    private static func cjkRules(units: String, kind: MarkerKind) -> [Rule] {
        // `제` is only a prefix at a word start, so `황제 3권` keeps its title.
        // A range may repeat the unit and prefix on either end: `제1권-5권`, `第1巻-第5巻`.
        let prefix = #"(?:第|(?<![\p{L}\p{N}])제)\s*"#
        let prefixed = prefix + number + #"(?:\s*(?:"# + units + "))?"
            + #"(?:\s*[-~〜]\s*(?:"# + prefix + ")?" + number + #")?\s*(?:"# + units + ")" + unitEnd
        let suffixed = #"(?<![\p{N}.])"# + number + #"(?:\s*(?:"# + units + "))?"
            + #"(?:\s*[-~〜]\s*"# + number + #")?\s*(?:"# + units + ")" + unitEnd
        return [rule(prefixed, kind), rule(suffixed, kind)]
    }

    private static let rules: [Rule] = cjkRules(units: volumeUnits, kind: .volume)
        + cjkRules(units: episodeUnits, kind: .episode)
        + [
            rule(#"(?<![\p{L}\p{N}])(?:volume|vol\.?|v(?=\d))\s*"# + number + rangeTail + latinEnd, .volume),
            rule(#"(?<![\p{L}\p{N}])(?:chapter|chap\.?|ch\.?|episode|ep\.?)\s*"# + number + rangeTail + latinEnd, .episode),
        ]

    private static let bracketGroup = regex(#"\[[^\[\]]*\]|\([^()]*\)|\{[^{}]*\}|【[^【】]*】|〔[^〔〕]*〕"#)
    private static let leadingStatus = regex(#"^(?:"# + statusWords + #")(?=$|[\s\p{P}\p{S}])"#)
    private static let trailingStatus = regex(#"(?:^|(?<=[\s\p{P}\p{S}]))(?:"# + statusWords + ")$")
    private static let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-~〜_.,:;·・|+&"))

    private static func rule(_ pattern: String, _ kind: MarkerKind) -> Rule {
        Rule(kind: kind, regex: regex(pattern))
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants; a typo fails every parser test at once.
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func droppingBookExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return name }
        let suffix = String(name[name.index(after: dot)...]).lowercased()
        guard BookFormat(fileExtension: suffix) != nil || extraExtensions.contains(suffix) else { return name }
        return String(name[..<dot])
    }

    private static func unwrappingBrackets(in name: String, tags: inout [String]) -> String {
        var text = name
        // Innermost groups first; a nested group is reached on a later pass.
        while let match = bracketGroup.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) {
            let inner = String(text[text.index(after: range.lowerBound)..<text.index(before: range.upperBound)])
            if bestMarker(in: inner) != nil {
                text.replaceSubrange(range, with: " \(inner) ")
            } else {
                let tag = cleanedTitle(inner)
                if !tag.isEmpty { tags.append(tag) }
                text.replaceSubrange(range, with: " ")
            }
        }
        return text
    }

    /// The marker that supplies the number, and where the first marker of any kind starts (the title ends there).
    private static func bestMarker(in text: String) -> (marker: Marker, titleEnd: String.Index)? {
        var best: Marker?
        var titleEnd = text.endIndex
        let whole = NSRange(text.startIndex..., in: text)
        for rule in rules {
            guard let match = rule.regex.firstMatch(in: text, range: whole),
                  let range = Range(match.range, in: text),
                  let first = Range(match.range(at: 1), in: text).flatMap({ Double(text[$0]) }) else { continue }
            let last = Range(match.range(at: 2), in: text).flatMap { Double(text[$0]) }
            let marker = Marker(kind: rule.kind, range: range, number: first, rangeEnd: last.flatMap { $0 > first ? $0 : nil })
            titleEnd = min(titleEnd, range.lowerBound)
            if let current = best {
                guard (marker.kind.rawValue, marker.range.lowerBound) < (current.kind.rawValue, current.range.lowerBound)
                else { continue }
            }
            best = marker
        }
        return best.map { ($0, titleEnd) }
    }

    /// Trims separators and status words from both ends and collapses runs of spaces.
    private static func cleanedTitle(_ raw: String) -> String {
        var text = raw
        while true {
            let trimmed = text.trimmingCharacters(in: separators)
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            var stripped = leadingStatus.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "")
            stripped = trailingStatus.stringByReplacingMatches(
                in: stripped, range: NSRange(stripped.startIndex..., in: stripped), withTemplate: ""
            )
            if stripped == text { break }
            text = stripped
        }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
