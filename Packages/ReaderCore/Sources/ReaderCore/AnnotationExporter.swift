import Foundation

public enum AnnotationExporter {
    public enum MarkdownVariant: String, Codable, Sendable, Hashable {
        case markdown, obsidian
    }

    public static func markdown(
        for book: Book, annotations: [BookAnnotation], variant: MarkdownVariant = .markdown,
        exportedAt: Date = Date(), scope: LibraryOrganizer.Scope = .library
    ) -> String? {
        guard scope.includes(book) else { return nil }
        var sections = [
            """
            ---
            title: \(yamlQuoted(book.title))
            author: \(yamlQuoted(book.author ?? ""))
            format: \(yamlQuoted(book.format.rawValue))
            exportDate: \(yamlQuoted(isoDate(exportedAt)))
            ---
            """
        ]
        for annotation in annotations where annotation.bookID == book.id {
            let badge = "**[\(annotation.color.rawValue.capitalized)]**"
            let position = location(for: annotation.anchor)
            var lines = [variant == .obsidian ? "> [!quote] \(badge) · \(position)" : "\(badge) · \(position)"]
            if !annotation.selectedText.isEmpty { lines.append(quote(annotation.selectedText)) }
            if let note = annotation.noteText, !note.isEmpty {
                if variant == .obsidian {
                    lines.append(">")
                    lines.append(quote("**Note:** \(note)"))
                } else {
                    lines.append("\n**Note:**\n\(quote(note))")
                }
            }
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    public static func plainText(
        _ entries: [BookAnnotation], books: [Book], scope: LibraryOrganizer.Scope = .library
    ) -> String {
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let blocks = entries.compactMap { annotation -> String? in
            guard let book = byID[annotation.bookID], scope.includes(book) else { return nil }
            let heading = book.author.map { $0.isEmpty ? book.title : "\(book.title) — \($0)" } ?? book.title
            var lines = [heading, "[\(annotation.color.rawValue.capitalized)] · \(location(for: annotation.anchor))"]
            if !annotation.selectedText.isEmpty { lines.append(annotation.selectedText) }
            if let note = annotation.noteText, !note.isEmpty { lines.append("\nNote:\n\(note)") }
            return lines.joined(separator: "\n")
        }
        guard !blocks.isEmpty else { return "" }
        return unixNewlines(blocks.joined(separator: "\n\n")) + "\n"
    }

    // Readwise's importer requires an integer Location.
    public static func readwiseCSV(
        _ annotations: [BookAnnotation], books: [Book], urlsByBookID: [UUID: String] = [:],
        scope: LibraryOrganizer.Scope = .library
    ) -> String {
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordinals: [UUID: Int] = [:]
        var nextOrdinal: [UUID: Int] = [:]
        for annotation in AnnotationSearchFilter(sortOrder: .position).apply(to: annotations, books: books, scope: scope) {
            let ordinal = (nextOrdinal[annotation.bookID] ?? 0) + 1
            nextOrdinal[annotation.bookID] = ordinal
            ordinals[annotation.id] = ordinals[annotation.id] ?? ordinal
        }
        var rows = ["Highlight,Title,Author,URL,Note,Location,Date"]
        for annotation in annotations {
            guard let book = byID[annotation.bookID], scope.includes(book) else { continue }
            let readwiseLocation: String
            if case let .pdfPage(pageIndex, _) = annotation.anchor {
                readwiseLocation = String(max(0, pageIndex).magnitude + 1)
            } else {
                readwiseLocation = String(ordinals[annotation.id] ?? 1)
            }
            rows.append([
                annotation.selectedText, book.title, book.author ?? "", urlsByBookID[book.id] ?? "",
                annotation.noteText ?? "", readwiseLocation, isoDate(annotation.createdAt)
            ].map(csvField).joined(separator: ","))
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    // Pre-filter to the authorized scope; this encoder writes every supplied annotation.
    public static func json(_ annotations: [BookAnnotation]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(annotations)
    }

    public static func decodeJSON(_ data: Data) throws -> [BookAnnotation] {
        try JSONDecoder().decodeUTF8([BookAnnotation].self, from: data)
    }

    public static func location(for anchor: AnnotationAnchor) -> String {
        switch anchor {
        case let .textByteRange(start, end): return "Bytes \(start)–\(end)"
        case let .epubChapter(chapterIndex, start, end, _):
            return "Chapter \(max(0, chapterIndex).magnitude + 1), offsets \(start)–\(end)"
        case let .pdfPage(pageIndex, _): return "Page \(max(0, pageIndex).magnitude + 1)"
        }
    }

    private static let isoStyle = Date.ISO8601FormatStyle()

    private static func isoDate(_ date: Date) -> String { isoStyle.format(date) }

    private static func quote(_ text: String) -> String {
        unixNewlines(text).components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
    }

    private static func unixNewlines(_ text: String) -> String {
        text.utf8.contains(0x0D)
            ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : text
    }

    private static func csvField(_ text: String) -> String {
        // CRLF is a single grapheme in Swift; RFC 4180 escaping operates on these ASCII bytes.
        guard text.utf8.contains(where: { $0 == 0x22 || $0 == 0x2C || $0 == 0x0D || $0 == 0x0A })
        else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func yamlQuoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0xFEFF, 0xFFFE, 0xFFFF:
                let hex = String(scalar.value, radix: 16, uppercase: true)
                result += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

public struct AnnotationSearchFilter: Codable, Sendable, Hashable {
    public enum SortOrder: String, Codable, Sendable, Hashable {
        case position
        case newest
    }

    public var query: String
    public var color: HighlightColor?
    public var kind: BookAnnotation.Kind?
    public var bookID: UUID?
    public var sortOrder: SortOrder

    public init(
        query: String = "", color: HighlightColor? = nil, kind: BookAnnotation.Kind? = nil,
        bookID: UUID? = nil, sortOrder: SortOrder = .newest
    ) {
        self.query = query
        self.color = color
        self.kind = kind
        self.bookID = bookID
        self.sortOrder = sortOrder
    }

    public func apply(
        to annotations: [BookAnnotation], books: [Book], scope: LibraryOrganizer.Scope = .library
    ) -> [BookAnnotation] {
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let term = ReadingSearchTerm(query)
        let byPosition = sortOrder == .position
        return annotations.compactMap { annotation -> (key: SortKey, annotation: BookAnnotation)? in
            guard let book = byID[annotation.bookID], scope.includes(book),
                  bookID == nil || annotation.bookID == bookID,
                  color == nil || annotation.color == color,
                  kind == nil || annotation.kind == kind,
                  term.matches(annotation.selectedText, annotation.noteText) else { return nil }
            return (SortKey(annotation, byPosition: byPosition), annotation)
        }
        .sorted { $0.key.precedes($1.key) }
        .map(\.annotation)
    }

    private struct SortKey {
        let position: (Int, Int, UInt64, UInt64, Int, Int)?
        let createdAt: Date
        let id: String

        init(_ annotation: BookAnnotation, byPosition: Bool) {
            position = byPosition ? AnnotationSearchFilter.position(of: annotation.anchor) : nil
            createdAt = annotation.createdAt
            id = annotation.id.uuidString
        }

        func precedes(_ other: SortKey) -> Bool {
            if let a = position, let b = other.position, a != b { return a < b }
            if createdAt != other.createdAt { return createdAt > other.createdAt }
            return id < other.id
        }
    }

    private static func position(of anchor: AnnotationAnchor) -> (Int, Int, UInt64, UInt64, Int, Int) {
        switch anchor {
        case let .textByteRange(start, end): return (0, 0, start, end, 0, 0)
        case let .epubChapter(index, start, end, _): return (1, index, 0, 0, start, end)
        case let .pdfPage(index, _): return (2, index, 0, 0, 0, 0)
        }
    }
}
