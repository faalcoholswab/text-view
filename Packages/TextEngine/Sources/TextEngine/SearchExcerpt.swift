import Foundation

/// A search result line cut to the matched sentence, or to a few words around the match when that is long.
public struct SearchExcerpt: Sendable, Hashable {
    static let beforeLimit = 16
    static let afterLimit = 30
    private static let minimumLength = 12
    private static let elision: Character = "…"
    private static let sentenceEnds = Set<Character>(".!?。！？")
    private static let fullWidthEnds = Set<Character>("。！？")
    private static let closers = Set<Character>("\"'”’」』)）]】»")

    public let before: String
    public let match: String
    public let after: String

    public var text: String { before + match + after }

    public init(_ context: String, match range: NSRange) {
        guard range.length > 0, let bounds = Range(range, in: context) else {
            before = ""
            match = ""
            after = Self.clippedAfter(Self.collapsed(context[...]), lengthBefore: 0)
            return
        }
        let matched = Self.collapsed(context[bounds])
        var leading = Self.collapsed(context[..<bounds.lowerBound])
        if leading.first == " " { leading.removeFirst() }
        let clipped = Self.clippedBefore(leading)
        before = clipped
        match = String(matched)
        after = Self.clippedAfter(
            Self.collapsed(context[bounds.upperBound...]), lengthBefore: clipped.count + matched.count
        )
    }

    /// Reads only the page text near the match.
    public init(page: String, match range: NSRange) {
        let source = page as NSString
        guard range.location >= 0, range.length > 0, NSMaxRange(range) <= source.length else {
            self.init(page, match: NSRange(location: NSNotFound, length: 0))
            return
        }
        let start = max(0, range.location - 120)
        let end = min(source.length, NSMaxRange(range) + 120)
        let window = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let prefix = window.location > 0 ? String(Self.elision) : ""
        let suffix = NSMaxRange(window) < source.length ? String(Self.elision) : ""
        let offset = (prefix as NSString).length - window.location
        self.init(
            prefix + source.substring(with: window) + suffix,
            match: NSRange(location: range.location + offset, length: range.length)
        )
    }

    private static func collapsed(_ text: Substring) -> [Character] {
        var result: [Character] = []
        for character in text {
            if !character.isWhitespace {
                result.append(character)
            } else if result.last != " " {
                result.append(" ")
            }
        }
        return result
    }

    private static func sentenceEnd(_ text: [Character], at index: Int) -> Int? {
        guard sentenceEnds.contains(text[index]) else { return nil }
        var end = index + 1
        while end < text.count, sentenceEnds.contains(text[end]) || closers.contains(text[end]) { end += 1 }
        guard end == text.count || text[end] == " " || fullWidthEnds.contains(text[index]) else { return nil }
        return end
    }

    private static func clippedBefore(_ text: [Character]) -> String {
        for index in text.indices.reversed() {
            guard text.count - index <= beforeLimit + 1 else { break }
            guard var start = sentenceEnd(text, at: index) else { continue }
            if start < text.count, text[start] == " " { start += 1 }
            return String(text[start...])
        }
        guard text.count > beforeLimit else { return String(text) }
        var start = text.count - beforeLimit
        if text[start - 1] != " ", let space = text[start..<(text.count - 1)].firstIndex(of: " "), space - start < 8 {
            start = space + 1
        }
        return String(elision) + String(text[start...])
    }

    private static func clippedAfter(_ text: [Character], lengthBefore: Int) -> String {
        var index = 0
        while index < min(text.count, afterLimit) {
            if let end = sentenceEnd(text, at: index) {
                if lengthBefore + end >= minimumLength || end == text.count { return String(text[..<end]) }
                index = end
            } else {
                index += 1
            }
        }
        guard text.count > afterLimit else { return String(text) }
        var end = afterLimit
        if text[end] != " ", let space = text[1..<end].lastIndex(of: " "), end - space < 8 { end = space }
        return String(text[..<end]) + String(elision)
    }
}
