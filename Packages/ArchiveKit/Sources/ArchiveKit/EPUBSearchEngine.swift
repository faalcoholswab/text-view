import Foundation

public struct EPUBSearchResult: Sendable, Hashable, Identifiable {
    public let id: Int
    public let chapterIndex: Int
    public let chapterTitle: String
    public let snippet: String
    /// The match in `snippet`, in UTF-16 units.
    public let matchRange: NSRange
    public let occurrenceIndex: Int
    /// Approximate location in the normalized chapter until WebKit lays out this match.
    public let chapterProgress: Double?

    public init(
        id: Int, chapterIndex: Int, chapterTitle: String, snippet: String, matchRange: NSRange,
        occurrenceIndex: Int, chapterProgress: Double? = nil
    ) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.snippet = snippet
        self.matchRange = matchRange
        self.occurrenceIndex = occurrenceIndex
        self.chapterProgress = chapterProgress
    }
}

public enum EPUBSearchEngine {
    public static let defaultMaxResults = 500
    static let snippetContext = 40

    struct PreparedChapter: Sendable {
        let text: String
        let foldedText: String

        init(_ plainText: String) throws {
            let text = try EPUBSearchEngine.cancellablyNormalized(plainText)
            self.text = text
            foldedText = try EPUBSearchEngine.folded(text)
        }
    }

    public static func search(
        _ query: String, in package: EPUBPackage, maxResults: Int = defaultMaxResults
    ) throws -> [EPUBSearchResult] {
        try search(
            query, chapterCount: package.chapters.count,
            chapterTitle: { package.chapters[$0].title ?? "챕터 \($0 + 1)" },
            preparedChapter: { try package.preparedSearchChapter(at: $0) },
            maxResults: maxResults
        )
    }

    public static func search(
        _ query: String, in package: EPUBPackage, maxResults: Int = defaultMaxResults,
        didReadChapter: ((_ foldedText: String) -> Void)? = nil, beforeChapter: (Int) async throws -> Void
    ) async throws -> [EPUBSearchResult] {
        try await search(
            query, chapterCount: package.chapters.count,
            chapterTitle: { package.chapters[$0].title ?? "챕터 \($0 + 1)" },
            preparedChapter: { index in
                try drainingAutoreleasePool { try package.preparedSearchChapter(at: index) }
            },
            maxResults: maxResults, didReadChapter: didReadChapter, beforeChapter: beforeChapter
        )
    }

    public static func search(
        _ query: String, chapterCount: Int, chapterTitle: (Int) -> String,
        chapterText: (Int) throws -> String, maxResults: Int = defaultMaxResults
    ) throws -> [EPUBSearchResult] {
        try search(query, chapterCount: chapterCount, chapterTitle: chapterTitle,
                   preparedChapter: { try PreparedChapter(chapterText($0)) }, maxResults: maxResults)
    }

    private static func search(
        _ query: String, chapterCount: Int, chapterTitle: (Int) -> String,
        preparedChapter: (Int) throws -> PreparedChapter, maxResults: Int
    ) throws -> [EPUBSearchResult] {
        let needle = try folded(needleText(query))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        for chapter in 0..<max(0, chapterCount) {
            try scanChapter(chapter, for: needle, into: &results, limit: maxResults,
                            chapterTitle: chapterTitle, preparedChapter: preparedChapter)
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
        try await search(query, chapterCount: chapterCount, chapterTitle: chapterTitle, preparedChapter: {
            let text = try await chapterText($0)
            try Task.checkCancellation()
            return try drainingAutoreleasePool { try PreparedChapter(text) }
        }, maxResults: maxResults, beforeChapter: beforeChapter)
    }

    private static func search(
        _ query: String, chapterCount: Int, chapterTitle: (Int) -> String,
        preparedChapter: (Int) async throws -> PreparedChapter, maxResults: Int,
        didReadChapter: ((String) -> Void)? = nil, beforeChapter: (Int) async throws -> Void
    ) async throws -> [EPUBSearchResult] {
        let needle = try folded(needleText(query))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        for chapter in 0..<max(0, chapterCount) {
            try Task.checkCancellation()
            try await beforeChapter(chapter)
            let prepared = try await preparedChapter(chapter)
            didReadChapter?(prepared.foldedText)
            try scanChapter(chapter, for: needle, into: &results, limit: maxResults,
                            chapterTitle: chapterTitle, preparedChapter: { _ in prepared })
            if results.count == maxResults { break }
        }
        try Task.checkCancellation()
        return results
    }

    public static func search(
        _ query: String, in source: ConvertedChapterSource, maxResults: Int,
        didReadChapter: ((_ foldedText: String) -> Void)? = nil, beforeChapter: (Int) async throws -> Void
    ) async throws -> [EPUBSearchResult] {
        let needle = try folded(needleText(query))
        guard !needle.isEmpty, maxResults > 0 else { return [] }
        var results: [EPUBSearchResult] = []
        var index = 0
        while results.count < maxResults {
            try await beforeChapter(index)
            guard let chapter = try await source.next() else { break }
            try scanChapter(index, for: needle, into: &results, limit: maxResults,
                            chapterTitle: { _ in chapter.title }, preparedChapter: { _ in
                let prepared = try PreparedChapter(
                    EPUBTextExtractor.plainText(fromMarkup: chapter.body, maxCharacters: .max)
                )
                didReadChapter?(prepared.foldedText)
                return prepared
            })
            index += 1
        }
        try Task.checkCancellation()
        return results
    }

    private static func scanChapter(
        _ chapter: Int, for needle: String, into results: inout [EPUBSearchResult], limit: Int,
        chapterTitle: (Int) -> String, preparedChapter: (Int) throws -> PreparedChapter
    ) throws {
        try Task.checkCancellation()
        // Drain Foundation's temporary text bridges at the end of each chapter.
        try drainingAutoreleasePool {
            let prepared = try preparedChapter(chapter)
            let text = prepared.text
            let source = text as NSString
            let haystack = prepared.foldedText as NSString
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
                let line = snippet(text, around: source.rangeOfComposedCharacterSequences(for: match))
                results.append(EPUBSearchResult(
                    id: results.count, chapterIndex: chapter, chapterTitle: resolvedTitle,
                    snippet: line.text, matchRange: line.match, occurrenceIndex: occurrence,
                    chapterProgress: Double(match.location) / Double(max(1, source.length - 1))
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

    /// The query as it is compared with the text passed to `didReadChapter`.
    public static func foldedQuery(_ query: String) throws -> String { try folded(needleText(query)) }

    private static func needleText(_ query: String) throws -> String {
        try cancellablyNormalized(query.trimmingCharacters(in: locatorWhitespace))
    }

    // Must match `EPUBBridgeScript`'s length-preserving scalar lowercase, not Unicode case folding.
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
                result += Substring(scalars[run..<index])
                result.unicodeScalars.append(Unicode.Scalar(scalar.value + 32)!)
                run = next
            } else if !scalar.isASCII, !isCaseless(scalar.value), scalar.properties.changesWhenLowercased {
                let lower = scalar.properties.lowercaseMapping
                if lower.utf16.count == (scalar.value <= 0xFFFF ? 1 : 2) {
                    result += Substring(scalars[run..<index])
                    result += lower
                    run = next
                }
            }
            index = next
            steps += 1
        }
        if run == scalars.startIndex { return text }
        result += Substring(scalars[run..<scalars.endIndex])
        return result
    }

    static func isCaseless(_ value: UInt32) -> Bool {
        switch value {
        case 0x2000...0x206F, 0x3000...0x30FF, 0x3130...0x318F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3:
            return true
        default:
            return false
        }
    }

    public static func normalized(_ text: String) -> String {
        normalized(text, checkpoint: {})
    }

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

    static func snippet(_ text: String, around range: NSRange) -> (text: String, match: NSRange) {
        let match = String.Index(utf16Offset: range.location, in: text)..<String.Index(utf16Offset: NSMaxRange(range), in: text)
        let start = text.index(match.lowerBound, offsetBy: -snippetContext, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: snippetContext, limitedBy: text.endIndex) ?? text.endIndex
        var line = start > text.startIndex ? "…" : ""
        var hasBody = false
        var needsSpace = false
        var matchStart: Int?
        var matchEnd = 0
        for index in text[start..<end].indices {
            let character = text[index]
            if character.isWhitespace {
                needsSpace = hasBody
                continue
            }
            if needsSpace { line.append(" ") }
            needsSpace = false
            hasBody = true
            if index >= match.lowerBound, matchStart == nil { matchStart = line.utf16.count }
            line.append(character)
            if index < match.upperBound { matchEnd = line.utf16.count }
        }
        let location = matchStart ?? line.utf16.count
        if end < text.endIndex { line += "…" }
        return (line, NSRange(location: location, length: max(0, matchEnd - location)))
    }
}
