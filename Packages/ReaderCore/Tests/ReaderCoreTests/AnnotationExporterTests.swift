import Foundation
import ReaderCore
import XCTest

final class AnnotationExporterTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 0)

    func testReadwiseCSVEscapesQuotesCommasAndEachNewlineForm() {
        let book = book("A, B", author: "\"Author\"")
        let first = annotation(
            book, anchor: .textByteRange(start: 1, end: 9), text: "one \"quote\"\r\ntwo", note: "A\rB\nC"
        )
        let second = annotation(book, anchor: .pdfPage(pageIndex: 0, snippet: ""), text: "Plain")
        let csv = AnnotationExporter.readwiseCSV([first, second], books: [book], urlsByBookID: [book.id: "https://a"])
        XCTAssertEqual(
            csv,
            "Highlight,Title,Author,URL,Note,Location,Date\r\n"
                + "\"one \"\"quote\"\"\r\ntwo\",\"A, B\",\"\"\"Author\"\"\",https://a,\"A\rB\nC\",1,1970-01-01T00:00:00Z\r\n"
                + "Plain,\"A, B\",\"\"\"Author\"\"\",https://a,,1,1970-01-01T00:00:00Z\r\n"
        )
    }

    func testReadwiseCSVLocationIsIntegerPageOrPositionOrder() {
        let book = book("Novel")
        let other = self.book("Other")
        let late = annotation(book, anchor: .epubChapter(chapterIndex: 3, startOffset: 0, endOffset: 4), text: "Late")
        let early = annotation(book, anchor: .textByteRange(start: 5, end: 9), text: "Early")
        let page = annotation(book, anchor: .pdfPage(pageIndex: 41, snippet: "p"), text: "Paged")
        let foreign = annotation(other, anchor: .textByteRange(start: 900, end: 901), text: "Foreign")
        let csv = AnnotationExporter.readwiseCSV([late, early, page, foreign], books: [book, other])
        let locations = csv.components(separatedBy: "\r\n").dropFirst().filter { !$0.isEmpty }
            .map { $0.components(separatedBy: ",")[5] }
        XCTAssertEqual(locations, ["2", "1", "42", "1"])
    }

    func testMarkdownQuotesYAMLAndRendersAllAnchorKindsAndNotes() throws {
        let book = book("Title: \"part\" \\ #tag\r\n---", author: "M\u{85}:\u{9}e", format: .epub)
        let other = self.book("Other")
        let values = [
            annotation(book, anchor: .textByteRange(start: 10, end: 20), text: "First\r\nSecond", note: "A note\nnext"),
            annotation(book, anchor: .epubChapter(chapterIndex: 2, startOffset: 4, endOffset: 7), text: "Chapter"),
            annotation(book, anchor: .pdfPage(pageIndex: 4, snippet: "passage"), text: "Page"),
            annotation(other, anchor: .pdfPage(pageIndex: 0, snippet: ""), text: "Foreign"),
        ]
        let markdown = try XCTUnwrap(AnnotationExporter.markdown(for: book, annotations: values, exportedAt: date))
        XCTAssertTrue(markdown.hasPrefix(
            "---\ntitle: \"Title: \\\"part\\\" \\\\ #tag\\r\\n---\"\nauthor: \"M\\u0085:\\te\"\n"
                + "format: \"epub\"\nexportDate: \"1970-01-01T00:00:00Z\"\n---\n"
        ))
        XCTAssertTrue(markdown.contains("**[Blue]** · Bytes 10–20\n> First\n> Second\n\n**Note:**\n> A note\n> next"))
        XCTAssertTrue(markdown.contains("Chapter 3, offsets 4–7\n> Chapter"))
        XCTAssertTrue(markdown.contains("Page 5\n> Page"))
        XCTAssertFalse(markdown.contains("Foreign"))
    }

    func testObsidianUsesQuoteCalloutsAndKeepsNotesInTheCallout() throws {
        let book = book("Obsidian")
        let note = annotation(book, anchor: .pdfPage(pageIndex: 1, snippet: "snippet"), text: "Selection", note: "Note\nAfter")
        let text = try XCTUnwrap(
            AnnotationExporter.markdown(for: book, annotations: [note], variant: .obsidian, exportedAt: date)
        )
        XCTAssertTrue(text.hasPrefix("---\ntitle: \"Obsidian\"\n"))
        XCTAssertTrue(text.hasSuffix("> [!quote] **[Blue]** · Page 2\n> Selection\n>\n> **Note:** Note\n> After\n"))
    }

    func testPlainTextIncludesNotesOnlyWhenPresentAndNormalizesLineEndings() {
        let book = book("Novel", author: "An Author")
        let note = annotation(book, anchor: .pdfPage(pageIndex: 2, snippet: ""), text: "First\r\nSecond",
                              note: "Line one\rLine two", kind: .note)
        let highlight = annotation(book, anchor: .epubChapter(chapterIndex: 1, startOffset: 4, endOffset: 5),
                                   text: "Highlight", note: "")
        XCTAssertEqual(
            AnnotationExporter.plainText([note, highlight], books: [book]),
            "Novel — An Author\n[Blue] · Page 3\nFirst\nSecond\n\nNote:\nLine one\nLine two\n\n"
                + "Novel — An Author\n[Blue] · Chapter 2, offsets 4–5\nHighlight\n"
        )
    }

    func testPlainTextPreservesCallerSortOrderAcrossBooks() {
        let first = book("First book")
        let second = book("Second book")
        let early = annotation(first, anchor: .textByteRange(start: 1, end: 2), text: "Early passage")
        let middle = annotation(second, anchor: .textByteRange(start: 2, end: 3), text: "Middle passage")
        let late = annotation(first, anchor: .textByteRange(start: 3, end: 4), text: "Late passage")
        let text = AnnotationExporter.plainText([late, middle, early], books: [first, second])
        XCTAssertEqual(
            text.components(separatedBy: "\n\n").map { $0.split(separator: "\n").last },
            ["Late passage", "Middle passage", "Early passage"]
        )
    }

    func testPlainTextExportsOnlyAuthorizedBooksAndTheirNotes() {
        let normal = book("Public title")
        let secret = book("Private title", author: "Private author", secret: true)
        let unknown = book("Unknown title")
        let anchor = AnnotationAnchor.textByteRange(start: 0, end: 1)
        let visible = annotation(normal, anchor: anchor, text: "Public passage")
        let hidden = annotation(secret, anchor: anchor, text: "Private passage", note: "Private note", kind: .note)
        let orphan = annotation(unknown, anchor: anchor, text: "Unknown passage")
        let values = [visible, hidden, orphan]
        let books = [normal, secret]
        XCTAssertEqual(AnnotationExporter.plainText(values, books: books), "Public title\n[Blue] · Bytes 0–1\nPublic passage\n")
        XCTAssertEqual(
            AnnotationExporter.plainText(values, books: books, scope: .vaultUnlocked),
            "Private title — Private author\n[Blue] · Bytes 0–1\nPrivate passage\n\nNote:\nPrivate note\n"
        )
        XCTAssertEqual(AnnotationExporter.plainText([hidden, orphan], books: books), "")
    }

    func testStructuredJSONRoundTripsCompleteAnnotationValuesAndOrder() throws {
        let book = book("A Book")
        let values = [
            annotation(book, anchor: .textByteRange(start: 42, end: UInt64.max), text: "one"),
            annotation(book, anchor: .epubChapter(chapterIndex: 5, startOffset: 18, endOffset: 82), text: "two"),
            BookAnnotation(bookID: book.id, kind: .note, anchor: .pdfPage(pageIndex: 8, snippet: "different snippet"),
                           selectedText: "three", noteText: "✦ \"Quoted\"\r\n", color: .purple,
                           createdAt: Date(timeIntervalSinceReferenceDate: 123.123456789),
                           updatedAt: Date(timeIntervalSinceReferenceDate: 456.987654321)),
        ]
        XCTAssertEqual(try AnnotationExporter.decodeJSON(AnnotationExporter.json(values)), values)
    }

    func testSearchMatchesSelectedAndNoteTextAndIntersectsAllCriteria() {
        let book = book("Normal")
        let other = self.book("Other")
        let anchor = AnnotationAnchor.textByteRange(start: 0, end: 3)
        let selected = annotation(book, anchor: anchor, text: "CAFE!")
        let note = annotation(book, anchor: anchor, text: "Passage", note: "café", kind: .note)
        let wrongColor = annotation(book, anchor: anchor, text: "café", color: .pink, kind: .note)
        let wrongBook = annotation(other, anchor: anchor, text: "cafe", kind: .note)
        let wrongQuery = annotation(book, anchor: anchor, text: "teahouse", kind: .note)
        let values = [selected, note, wrongColor, wrongBook, wrongQuery]
        let term = AnnotationSearchFilter(query: " \tCÀFE ")
        XCTAssertEqual(Set(term.apply(to: values, books: [book, other])), Set([selected, note, wrongColor, wrongBook]))
        let filter = AnnotationSearchFilter(query: "cafe", color: .blue, kind: .note, bookID: book.id)
        XCTAssertEqual(filter.apply(to: values, books: [book, other]), [note])
    }

    func testSortByAnchorPositionOrCreationDate() {
        let book = book("Global")
        let anchors: [AnnotationAnchor] = [
            .textByteRange(start: 1, end: 30),
            .textByteRange(start: 2, end: 3),
            .epubChapter(chapterIndex: 1, startOffset: 3, endOffset: 4),
            .epubChapter(chapterIndex: 1, startOffset: 5, endOffset: 6),
            .epubChapter(chapterIndex: 2, startOffset: 1, endOffset: 2),
            .pdfPage(pageIndex: 1, snippet: "z"),
            .pdfPage(pageIndex: 2, snippet: "a"),
        ]
        let expected = anchors.enumerated().map { index, anchor in
            BookAnnotation(bookID: book.id, kind: .highlight, anchor: anchor, selectedText: "",
                           createdAt: date.addingTimeInterval(Double(index)))
        }
        let input = [expected[5], expected[1], expected[3], expected[0], expected[6], expected[4], expected[2]]
        XCTAssertEqual(AnnotationSearchFilter(sortOrder: .position).apply(to: input, books: [book]), expected)
        XCTAssertEqual(AnnotationSearchFilter(sortOrder: .newest).apply(to: input, books: [book]), Array(expected.reversed()))
    }

    func testAnnotationsAtTheSamePositionSortByNewestThenID() throws {
        let book = book("Novel")
        let anchor = AnnotationAnchor.textByteRange(start: 1, end: 2)
        let older = BookAnnotation(
            id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
            bookID: book.id, kind: .highlight, anchor: anchor, selectedText: "Older", createdAt: date
        )
        let newer = date.addingTimeInterval(1)
        let first = BookAnnotation(
            id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")),
            bookID: book.id, kind: .highlight, anchor: anchor, selectedText: "First", createdAt: newer
        )
        let second = BookAnnotation(
            id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000003")),
            bookID: book.id, kind: .highlight, anchor: anchor, selectedText: "Second", createdAt: newer
        )
        for order in [AnnotationSearchFilter.SortOrder.position, .newest] {
            let sorted = AnnotationSearchFilter(sortOrder: order).apply(to: [older, second, first], books: [book])
            XCTAssertEqual(sorted.map(\.id), [first.id, second.id, older.id])
        }
    }

    func testSearchAndBookExportsScopeOutVaultAndUnknownBooks() throws {
        let normal = book("Normal")
        let secret = book("Secret", secret: true)
        let unknown = book("Unknown")
        let anchor = AnnotationAnchor.pdfPage(pageIndex: 0, snippet: "x")
        let visible = annotation(normal, anchor: anchor, text: "Normal passage")
        let hidden = annotation(secret, anchor: anchor, text: "Secret passage")
        let orphan = annotation(unknown, anchor: anchor, text: "Orphan passage")
        let values = [visible, hidden, orphan]
        let books = [normal, secret]
        let filter = AnnotationSearchFilter(query: "passage")
        XCTAssertEqual(filter.apply(to: values, books: books), [visible])
        XCTAssertEqual(filter.apply(to: values, books: books, scope: .vaultUnlocked), [hidden])
        XCTAssertEqual(AnnotationSearchFilter(bookID: secret.id).apply(to: values, books: books), [])

        let csv = AnnotationExporter.readwiseCSV(values, books: books)
        XCTAssertTrue(csv.contains("Normal passage"))
        XCTAssertFalse(csv.contains("Secret passage"))
        XCTAssertFalse(csv.contains("Orphan passage"))
        let vaultCSV = AnnotationExporter.readwiseCSV(values, books: books, scope: .vaultUnlocked)
        XCTAssertTrue(vaultCSV.contains("Secret passage"))
        XCTAssertFalse(vaultCSV.contains("Normal passage"))
        XCTAssertNil(AnnotationExporter.markdown(for: secret, annotations: values, exportedAt: date))
        XCTAssertNil(AnnotationExporter.markdown(for: normal, annotations: values, exportedAt: date, scope: .vaultUnlocked))
        let markdown = try XCTUnwrap(
            AnnotationExporter.markdown(for: secret, annotations: values, exportedAt: date, scope: .vaultUnlocked)
        )
        XCTAssertTrue(markdown.contains("Secret passage"))
        XCTAssertFalse(markdown.contains("Normal passage"))
    }

    private func book(_ title: String, author: String? = nil, format: BookFormat = .plainText, secret: Bool = false) -> Book {
        Book(title: title, format: format, relativePath: "", fileSizeBytes: 100, addedAt: date, author: author,
             isSecretVault: secret)
    }

    private func annotation(
        _ book: Book, anchor: AnnotationAnchor, text: String, note: String? = nil,
        color: HighlightColor = .blue, kind: BookAnnotation.Kind = .highlight
    ) -> BookAnnotation {
        BookAnnotation(bookID: book.id, kind: kind, anchor: anchor, selectedText: text,
                       noteText: note, color: color, createdAt: date)
    }
}
