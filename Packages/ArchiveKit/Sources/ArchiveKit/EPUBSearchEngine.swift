import Foundation

public struct EPUBSearchResult: Sendable, Hashable, Identifiable {
    /// Running order across the whole search.
    public let id: Int
    public let chapterIndex: Int
    /// `chapter.title ?? "\(index + 1)장"`.
    public let chapterTitle: String
    /// About 40 characters each side of the match, taken from the NFC-normalized chapter text,
    /// on one line; "…" marks a cut.
    public let snippet: String
    /// 0-based occurrence within its chapter: counts non-overlapping case-insensitive matches of the
    /// NFC-normalized query in the NFC-normalized `EPUBTextExtractor` text of the chapter.
    public let occurrenceIndex: Int

    public init(id: Int, chapterIndex: Int, chapterTitle: String, snippet: String, occurrenceIndex: Int) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.snippet = snippet
        self.occurrenceIndex = occurrenceIndex
    }
}

public enum EPUBSearchEngine {
    public static let defaultMaxResults = 500
    static let snippetContext = 40

    /// Case-insensitive; one chapter's text in memory at a time; checks cancellation before and
    /// after loading each chapter, at every match and before returning.
    public static func search(
        _ query: String, in package: EPUBPackage, maxResults: Int = defaultMaxResults
    ) throws -> [EPUBSearchResult] {
        try search(
            query, chapterCount: package.chapters.count,
            chapterTitle: { package.chapters[$0].title ?? "\($0 + 1)장" },
            chapterText: { try package.chapterText(at: $0) },
            maxResults: maxResults
        )
    }

    /// Whitespace around `query` is ignored; an empty query finds nothing. Matches do not overlap.
    /// Query and chapter text are both NFC-normalized and compared with `[.caseInsensitive, .literal]`,
    /// so counting does not depend on Foundation's canonical-equivalence matching.
    public static func search(
        _ query: String, chapterCount: Int, chapterTitle: (Int) -> String,
        chapterText: (Int) throws -> String, maxResults: Int = defaultMaxResults
    ) throws -> [EPUBSearchResult] {
        let needle = normalized(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        for chapter in 0..<max(0, chapterCount) {
            try Task.checkCancellation()
            // The whole search is one synchronous job: without a pool per chapter, Foundation's
            // autoreleased bridges of every chapter's text would stay alive until it returns.
            let full = try drainingAutoreleasePool { () throws -> Bool in
                let text = try cancellablyNormalized(try chapterText(chapter))
                try Task.checkCancellation()
                var title: String?
                var occurrence = 0
                var searchStart = text.startIndex
                while searchStart < text.endIndex,
                      let match = text.range(of: needle, options: [.caseInsensitive, .literal],
                                             range: searchStart..<text.endIndex) {
                    try Task.checkCancellation()
                    let resolvedTitle = title ?? chapterTitle(chapter)
                    title = resolvedTitle
                    results.append(EPUBSearchResult(
                        id: results.count, chapterIndex: chapter, chapterTitle: resolvedTitle,
                        snippet: snippet(text, around: match), occurrenceIndex: occurrence
                    ))
                    if results.count >= maxResults { return true }
                    occurrence += 1
                    guard match.upperBound > searchStart else { break }
                    searchStart = match.upperBound
                }
                return false
            }
            if full { break }
        }
        try Task.checkCancellation()
        return results
    }

    /// The NFC form the search compares and snippets are cut from. Text made only of scalars that
    /// never compose (`MarkupText.isIsolatedScalar`) is already NFC and is returned as is.
    public static func normalized(_ text: String) -> String {
        normalized(text, checkpoint: {})
    }

    /// `normalized`, throwing `CancellationError` from inside the scan of a long chapter.
    static func cancellablyNormalized(_ text: String) throws -> String {
        try normalized(text, checkpoint: { try Task.checkCancellation() })
    }

    private static func normalized(_ text: String, checkpoint: () throws -> Void) rethrows -> String {
        try MarkupText.isIsolatedText(text, checkpoint: checkpoint) ? text : text.precomposedStringWithCanonicalMapping
    }

    private static func drainingAutoreleasePool<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    static func snippet(_ text: String, around match: Range<String.Index>) -> String {
        let start = text.index(match.lowerBound, offsetBy: -snippetContext, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: snippetContext, limitedBy: text.endIndex) ?? text.endIndex
        let body = text[start..<end].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + body + (end < text.endIndex ? "…" : "")
    }
}
