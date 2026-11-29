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
    /// 0-based occurrence within its chapter: counts non-overlapping scalar-lowercased matches of the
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

    /// Like the synchronous search, with a suspension point before each chapter is loaded.
    public static func search(
        _ query: String, in package: EPUBPackage, maxResults: Int = defaultMaxResults,
        beforeChapter: (Int) async throws -> Void
    ) async throws -> [EPUBSearchResult] {
        try await search(
            query, chapterCount: package.chapters.count,
            chapterTitle: { package.chapters[$0].title ?? "\($0 + 1)장" },
            chapterText: { try package.chapterText(at: $0) },
            maxResults: maxResults, beforeChapter: beforeChapter
        )
    }

    /// Whitespace around `query` is ignored; an empty query finds nothing. Matches do not overlap.
    /// Uses the reader locator's length-preserving scalar lowercase, then compares literal UTF-16.
    public static func search(
        _ query: String, chapterCount: Int, chapterTitle: (Int) -> String,
        chapterText: (Int) throws -> String, maxResults: Int = defaultMaxResults
    ) throws -> [EPUBSearchResult] {
        let needle = try folded(needleText(query))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        for chapter in 0..<max(0, chapterCount) {
            try scanChapter(chapter, for: needle, into: &results, limit: maxResults,
                            chapterTitle: chapterTitle, chapterText: chapterText)
            if results.count == maxResults { break }
        }
        try Task.checkCancellation()
        return results
    }

    public static func search(
        _ query: String, chapterCount: Int, chapterTitle: (Int) -> String,
        chapterText: (Int) async throws -> String, maxResults: Int,
        beforeChapter: (Int) async throws -> Void
    ) async throws -> [EPUBSearchResult] {
        let needle = try folded(needleText(query))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        for chapter in 0..<max(0, chapterCount) {
            try Task.checkCancellation()
            try await beforeChapter(chapter)
            let text = try await chapterText(chapter)
            try scanChapter(chapter, for: needle, into: &results, limit: maxResults,
                            chapterTitle: chapterTitle, chapterText: { _ in text })
            if results.count == maxResults { break }
        }
        try Task.checkCancellation()
        return results
    }

    public static func search(
        _ query: String, in source: ConvertedChapterSource, maxResults: Int,
        beforeChapter: (Int) async throws -> Void
    ) async throws -> [EPUBSearchResult] {
        let needle = try folded(needleText(query))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        var index = 0
        while results.count < maxResults {
            try await beforeChapter(index)
            guard let chapter = try await source.next() else { break }
            try scanChapter(index, for: needle, into: &results, limit: maxResults,
                            chapterTitle: { _ in chapter.title }, chapterText: { _ in
                try EPUBTextExtractor.plainText(fromMarkup: chapter.body, maxCharacters: .max)
            })
            index += 1
        }
        try Task.checkCancellation()
        return results
    }

    private static func scanChapter(
        _ chapter: Int, for needle: String, into results: inout [EPUBSearchResult], limit: Int,
        chapterTitle: (Int) -> String, chapterText: (Int) throws -> String
    ) throws {
        try Task.checkCancellation()
        // Drain Foundation's temporary text bridges at the end of each chapter.
        try drainingAutoreleasePool {
            let text = try cancellablyNormalized(try chapterText(chapter))
            let source = text as NSString
            let haystack = try folded(text) as NSString
            try Task.checkCancellation()
            var title: String?
            var occurrence = 0
            var start = 0
            while start < haystack.length {
                let match = haystack.range(of: needle, options: .literal,
                                           range: NSRange(location: start, length: haystack.length - start))
                guard match.location != NSNotFound else { break }
                try Task.checkCancellation()
                let resolvedTitle = title ?? chapterTitle(chapter)
                title = resolvedTitle
                results.append(EPUBSearchResult(
                    id: results.count, chapterIndex: chapter, chapterTitle: resolvedTitle,
                    snippet: snippet(text, around: source.rangeOfComposedCharacterSequences(for: match)),
                    occurrenceIndex: occurrence
                ))
                if results.count == limit { return }
                occurrence += 1
                start = NSMaxRange(match)
            }
        }
    }

    private static let locatorWhitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}" +
        "\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
    )

    private static func needleText(_ query: String) throws -> String {
        try cancellablyNormalized(query.trimmingCharacters(in: locatorWhitespace))
    }

    // Keep this in step with the bridge's scalar-by-scalar fold (not Unicode case folding).
    private static func folded(_ text: String) throws -> String {
        var result = String()
        let scalars = text.unicodeScalars
        var run = scalars.startIndex
        var index = run
        var steps = 0
        while index < scalars.endIndex {
            if steps.isMultiple(of: 65_536) { try Task.checkCancellation() }
            let scalar = scalars[index]
            let next = scalars.index(after: index)
            if (65...90).contains(scalar.value) {
                result.unicodeScalars.append(contentsOf: scalars[run..<index])
                result.unicodeScalars.append(Unicode.Scalar(scalar.value + 32)!)
                run = next
            } else if !scalar.isASCII, scalar.properties.changesWhenLowercased {
                let lower = scalar.properties.lowercaseMapping
                if lower.utf16.count == (scalar.value <= 0xFFFF ? 1 : 2) {
                    result.unicodeScalars.append(contentsOf: scalars[run..<index])
                    result += lower
                    run = next
                }
            }
            index = next
            steps += 1
        }
        if run == scalars.startIndex { return text }
        result.unicodeScalars.append(contentsOf: scalars[run..<scalars.endIndex])
        return result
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

    static func snippet(_ text: String, around range: NSRange) -> String {
        let match = String.Index(utf16Offset: range.location, in: text)..<String.Index(utf16Offset: NSMaxRange(range), in: text)
        let start = text.index(match.lowerBound, offsetBy: -snippetContext, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: snippetContext, limitedBy: text.endIndex) ?? text.endIndex
        let body = text[start..<end].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + body + (end < text.endIndex ? "…" : "")
    }
}
