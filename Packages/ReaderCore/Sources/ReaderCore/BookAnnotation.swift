import Foundation

public enum HighlightColor: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case yellow, green, blue, pink, purple

    public var id: String { rawValue }
}

/// Evidence for reattaching a quote when EPUB text extraction changes.
public struct EPUBQuoteContext: Codable, Sendable, Hashable {
    /// Zero-based ordinal among exact quote matches, including overlapping matches.
    public let occurrence: Int
    public let occurrenceCount: Int
    /// Identifies the chapter text extraction in which the ordinal was measured.
    public let fingerprint: String
    public let prefix: String
    public let suffix: String
    public let contextIsUnique: Bool

    public init(
        occurrence: Int, occurrenceCount: Int, fingerprint: String, prefix: String, suffix: String,
        contextIsUnique: Bool
    ) {
        self.occurrence = occurrence
        self.occurrenceCount = occurrenceCount
        self.fingerprint = fingerprint
        self.prefix = prefix
        self.suffix = suffix
        self.contextIsUnique = contextIsUnique
    }
}

/// Reattachment evidence stored in a PDF annotation's tagged snippet.
public struct PDFQuoteAnchor: Codable, Sendable {
    private let occurrence: Int
    private let prefix: String
    private let suffix: String
    private let pageDigest: String
    /// Earlier tagged snippets did not record uniqueness and only safely use the digest path.
    private let contextIsUnique: Bool?

    public init?(quote: String, range: NSRange, pageText: String, pageDigest: String) {
        let text = pageText as NSString
        let candidates = Self.matches(of: quote, in: text)
        guard let occurrence = candidates.firstIndex(of: range) else { return nil }
        let end = NSMaxRange(range)
        let lower = text.rangeOfComposedCharacterSequence(at: max(0, range.location - 64)).location
        let upper = NSMaxRange(text.rangeOfComposedCharacterSequence(at: min(text.length - 1, end + 63)))
        let prefix = text.substring(with: NSRange(location: lower, length: range.location - lower))
        let suffix = text.substring(with: NSRange(location: end, length: upper - end))
        self.occurrence = occurrence
        self.prefix = prefix
        self.suffix = suffix
        self.pageDigest = pageDigest
        contextIsUnique = Self.contextMatches(candidates, in: text, prefix: prefix, suffix: suffix) == [range]
    }

    public func range(of quote: String, in pageText: String, pageDigest: String) -> NSRange? {
        let text = pageText as NSString
        if self.pageDigest == pageDigest {
            let candidates = Self.matches(of: quote, in: text)
            return candidates.indices.contains(occurrence) ? candidates[occurrence] : nil
        }
        // The only remaining match may be a different copy of an originally ambiguous passage.
        guard contextIsUnique == true else { return nil }
        let contextual = Self.contextMatches(Self.matches(of: quote, in: text), in: text, prefix: prefix, suffix: suffix)
        return contextual.count == 1 ? contextual.first : nil
    }

    private static func contextMatches(
        _ candidates: [NSRange], in text: NSString, prefix: String, suffix: String
    ) -> [NSRange] {
        let prefixLength = prefix.utf16.count
        let suffixLength = suffix.utf16.count
        return candidates.filter { range in
            let end = NSMaxRange(range)
            guard prefixLength <= range.location, suffixLength <= text.length - end else { return false }
            let before = NSRange(location: range.location - prefixLength, length: prefixLength)
            let after = NSRange(location: end, length: suffixLength)
            let prefixMatches = prefixLength == 0 ? range.location == 0
                : text.compare(prefix, options: .literal, range: before) == .orderedSame
            let suffixMatches = suffixLength == 0 ? end == text.length
                : text.compare(suffix, options: .literal, range: after) == .orderedSame
            return prefixMatches && suffixMatches
        }
    }

    private static func matches(of quote: String, in text: NSString) -> [NSRange] {
        guard !quote.isEmpty else { return [] }
        var ranges: [NSRange] = []
        var start = 0
        while start < text.length {
            let match = text.range(of: quote, options: .literal, range: NSRange(location: start, length: text.length - start))
            guard match.location != NSNotFound else { break }
            ranges.append(match)
            start = match.location + 1
        }
        return ranges
    }
}

/// Where an annotation sits in its book; the case follows the book's format.
public enum AnnotationAnchor: Codable, Sendable, Hashable {
    /// Byte range `start..<end` of a plain-text file.
    case textByteRange(start: UInt64, end: UInt64)
    /// UTF-16 offsets `startOffset..<endOffset` in the text of an EPUB spine item or HTML document.
    case epubChapter(chapterIndex: Int, startOffset: Int, endOffset: Int, context: EPUBQuoteContext? = nil)
    /// A 0-based PDF page and the selected text, which locates the selection again on that page.
    case pdfPage(pageIndex: Int, snippet: String)

    private enum Kind: String, Codable { case text, epub, pdf }

    private enum CodingKeys: String, CodingKey {
        case type, start, end, chapterIndex, startOffset, endOffset, pageIndex, snippet, context
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .type) {
        case .text:
            self = .textByteRange(
                start: try values.decode(UInt64.self, forKey: .start),
                end: try values.decode(UInt64.self, forKey: .end)
            )
        case .epub:
            self = .epubChapter(
                chapterIndex: try values.decode(Int.self, forKey: .chapterIndex),
                startOffset: try values.decode(Int.self, forKey: .startOffset),
                endOffset: try values.decode(Int.self, forKey: .endOffset),
                context: try values.decodeIfPresent(EPUBQuoteContext.self, forKey: .context)
            )
        case .pdf:
            self = .pdfPage(
                pageIndex: try values.decode(Int.self, forKey: .pageIndex),
                snippet: try values.decode(String.self, forKey: .snippet)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .textByteRange(start, end):
            try values.encode(Kind.text, forKey: .type)
            try values.encode(start, forKey: .start)
            try values.encode(end, forKey: .end)
        case let .epubChapter(chapterIndex, startOffset, endOffset, context):
            try values.encode(Kind.epub, forKey: .type)
            try values.encode(chapterIndex, forKey: .chapterIndex)
            try values.encode(startOffset, forKey: .startOffset)
            try values.encode(endOffset, forKey: .endOffset)
            try values.encodeIfPresent(context, forKey: .context)
        case let .pdfPage(pageIndex, snippet):
            try values.encode(Kind.pdf, forKey: .type)
            try values.encode(pageIndex, forKey: .pageIndex)
            try values.encode(snippet, forKey: .snippet)
        }
    }
}

/// A highlight or note on a passage of a book.
public struct BookAnnotation: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable, Hashable { case highlight, note }

    public let id: UUID
    public let bookID: UUID
    public var kind: Kind
    public var anchor: AnnotationAnchor
    public var selectedText: String
    public var noteText: String?
    public var color: HighlightColor
    public let createdAt: Date
    public var updatedAt: Date

    /// `updatedAt` defaults to `createdAt`.
    public init(
        id: UUID = UUID(), bookID: UUID, kind: Kind, anchor: AnnotationAnchor, selectedText: String,
        noteText: String? = nil, color: HighlightColor = .yellow, createdAt: Date = Date(), updatedAt: Date? = nil
    ) {
        self.id = id
        self.bookID = bookID
        self.kind = kind
        self.anchor = anchor
        self.selectedText = selectedText
        self.noteText = noteText
        self.color = color
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}
