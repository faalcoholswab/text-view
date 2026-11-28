import Foundation

enum TTSSpeechBoundary {
    private static let blankLines = try! NSRegularExpression(pattern: #"\R(?:[\p{Zs}\t]*\R)+"#)

    /// Blank lines are paragraph breaks; single hard wraps are deliberately not.
    static func paragraphBreaks(in text: String) -> [Int] {
        blankLines.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
            .map { NSMaxRange($0.range) }
    }

    private static let headingPattern = try! NSRegularExpression(
        pattern: #"^(?:#{1,6}[ \t]+\S.*|(?:(?i:chapter|part|section)[ \t]+"#
            + #"(?:[0-9]+|[IVXLCDM]+|(?i:one|two|three|four|five|six|seven|eight|nine|ten))"#
            + #"|(?:제[ \t]*)?[0-9]+[ \t]*[장절부화])(?:[ \t]*[:：.\-–—][ \t]*\S.*)?)$"#
    )

    /// Return an index into the original text; callers keep the source UTF-16 offsets when joining lines.
    static func first(
        in text: String, from start: String.Index, to limit: String.Index, startsAtLineBeginning: Bool
    ) -> String.Index? {
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "」", "』", "》", "〉"]
        let endings = ".!?。！？…~"
        var index = start
        var lineStart: String.Index? = startsAtLineBeginning ? start : nil
        while index < limit {
            let character = text[index]
            let next = text.index(after: index)
            if character.isNewline {
                let endOfLine = text[(lineStart ?? start)..<index].trimmingCharacters(in: .whitespaces)
                var nextContent = next
                while nextContent < text.endIndex, text[nextContent].isWhitespace, !text[nextContent].isNewline {
                    nextContent = text.index(after: nextContent)
                }
                if nextContent == text.endIndex || text[nextContent].isNewline { return index }
                if let last = endOfLine.last(where: { !closers.contains($0) && !$0.isWhitespace }),
                   endings.contains(last) { return index }
                if lineStart != nil {
                    if endOfLine.isEmpty { return index }
                    // Explicit Markdown is unambiguous; “Chapter one / of this book” is prose.
                    if endOfLine.first == "#" || !text[nextContent].isLowercase,
                       headingPattern.firstMatch(in: endOfLine, range: NSRange(endOfLine.startIndex..., in: endOfLine)) != nil {
                        return index
                    }
                }
                lineStart = next
            } else if ".!?。！？".contains(character) {
                var end = index
                var after = next
                while after < limit, ".!?。！？".contains(text[after]) {
                    end = after
                    after = text.index(after: after)
                }
                let fullWidth = "。！？".contains(text[end])
                while after < limit, closers.contains(text[after]) {
                    end = after
                    after = text.index(after: after)
                }
                if fullWidth || after == text.endIndex || text[after].isWhitespace {
                    return end
                }
            }
            index = next
        }
        return nil
    }
}
