import Foundation
import XCTest
@testable import ReaderCore

final class LibraryHotPathRegressionTests: XCTestCase {
    private let locale = Locale(identifier: "en_US_POSIX")
    private let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
    private let seriesOptions: String.CompareOptions = [.caseInsensitive, .widthInsensitive]

    private struct Generator {
        var state: UInt64

        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }

        mutating func pick<T>(_ values: [T]) -> T { values[next(values.count)] }
    }

    func testFastFoldMatchesFoundationForEveryASCIIAndHangulScalar() {
        for value in Array(0..<0x80) + Array(0xAC00...0xD7A3) {
            let text = String(Unicode.Scalar(UInt32(value))!)
            XCTAssertEqual(ReadingFold.asciiHangulLowercased(text).map { Array($0.unicodeScalars) },
                           Array(text.folding(options: searchOptions, locale: locale).unicodeScalars))
            XCTAssertEqual(Array(LibraryOrganizer.normalizedSeriesTitle(text + "X").unicodeScalars),
                           Array(text.folding(options: seriesOptions, locale: locale)
                               .split(whereSeparator: \.isWhitespace).joined().unicodeScalars) + ["x"])
        }
    }

    func testFastFoldDeclinesScalarsOutsideASCIIAndHangul() {
        for text in ["Café", "Ｗｉｄｅ", "한\u{11A8}", "😀", "ㄱ", "ß"] {
            XCTAssertNil(ReadingFold.asciiHangulLowercased(text), text)
            XCTAssertEqual(ReadingSearchTerm.fold(text), text.folding(options: searchOptions, locale: locale))
        }
        XCTAssertNil(ReadingFold.printableLowercased("a\tb"))
        XCTAssertEqual(ReadingFold.asciiHangulLowercased("A\tB"), "a\tb")
    }

    func testPrintableByteSearchAgreesWithFoundationContains() {
        var generator = Generator(state: 7)
        let alphabet = ["가", "나", "한", "글", "A", "b", "C", " ", "-", "~", "Z", "z", "1"]
        for _ in 0..<3_000 {
            let field = (0..<generator.next(12)).map { _ in generator.pick(alphabet) }.joined()
            let query = (0..<(1 + generator.next(3))).map { _ in generator.pick(alphabet) }.joined()
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: searchOptions, locale: locale)
            let expected = needle.isEmpty || field.folding(options: searchOptions, locale: locale).contains(needle)
            XCTAssertEqual(ReadingSearchTerm(query).matches(field), expected, "\(query) in \(field)")
        }
    }

    func testSearchTermStillFoldsDiacriticsAndWidthOutsideTheFastPath() {
        XCTAssertTrue(ReadingSearchTerm("cafe").matches("Café Story"))
        XCTAssertTrue(ReadingSearchTerm("wide").matches("Ｗｉｄｅ 만화"))
        XCTAssertTrue(ReadingSearchTerm("CAFÉ").matches(nil, "the cafe"))
        XCTAssertFalse(ReadingSearchTerm("카페").matches(nil, "cafe"))
    }

    func testPrintableByteSearchHandlesRepetitiveMismatchInLinearTime() {
        let repeatedA = String(repeating: "a", count: 40_000)
        let mismatchNeedle = String(repeating: "A", count: 2_000) + "b"
        let matchNeedle = String(repeating: "A", count: 2_000) + "b"
        XCTAssertFalse(ReadingSearchTerm(mismatchNeedle).matches(repeatedA))
        XCTAssertTrue(ReadingSearchTerm(matchNeedle).matches(repeatedA + "B"))

        let repeatedHangul = String(repeating: "가", count: 10_000)
        XCTAssertFalse(ReadingSearchTerm(String(repeating: "가", count: 1_000) + "나").matches(repeatedHangul))
        XCTAssertTrue(ReadingSearchTerm(String(repeating: "가", count: 1_000) + "나").matches(repeatedHangul + "나"))
    }

    func testNeighborsMatchAStableSortOfTheSameGroup() {
        var generator = Generator(state: 42)
        let folders = [UUID(), UUID()]
        for round in 0..<60 {
            let books: [Book] = (0..<(2 + generator.next(30))).map { index in
                Book(
                    id: index > 0 && generator.next(9) == 0 ? UUID(uuidString: "00000000-0000-0000-0000-000000000001")! : UUID(),
                    title: generator.pick(["1권", "2권", "10권", "Alpha", "alpha", "Ünïcödé", "제목"]),
                    format: .epub, relativePath: "\(index)", fileSizeBytes: 1,
                    folderID: generator.next(3) == 0 ? nil : generator.pick(folders),
                    seriesTitle: generator.pick([nil, "", "시리즈", "  시리즈 ", "Ｓａｇａ", "saga", "Café"]),
                    seriesIndex: generator.pick([nil, 1, 2, 2, .infinity, .nan]),
                    isSecretVault: generator.next(8) == 0
                )
            }
            for book in books {
                let actual = BookNeighbors.around(book.id, in: books)
                let expected = referenceNeighbors(book.id, books)
                XCTAssertEqual(actual.previous?.relativePath, expected.previous?.relativePath, "round \(round)")
                XCTAssertEqual(actual.next?.relativePath, expected.next?.relativePath, "round \(round)")
            }
        }
    }

    private func referenceNeighbors(_ bookID: UUID, _ books: [Book]) -> BookNeighbors {
        guard let current = books.first(where: { $0.id == bookID }) else { return .none }
        let scope: LibraryOrganizer.Scope = current.isSecretVault ? .vaultUnlocked : .library
        let key = current.seriesTitle.map(seriesKey) ?? ""
        let series = key.isEmpty ? [] : books.filter { scope.includes($0) && ($0.seriesTitle.map(seriesKey) ?? "") == key }
        let ordered = series.count > 1
            ? series.sorted(by: LibraryOrganizer.volumePrecedes)
            : books.filter { scope.includes($0) && $0.folderID == current.folderID }
                .sorted(by: LibraryOrganizer.naturalTitlePrecedes)
        guard let index = ordered.firstIndex(where: { $0.id == bookID }) else { return .none }
        return BookNeighbors(previous: index > 0 ? ordered[index - 1] : nil,
                             next: index + 1 < ordered.count ? ordered[index + 1] : nil)
    }

    private func seriesKey(_ title: String) -> String {
        title.folding(options: seriesOptions, locale: locale).split(whereSeparator: \.isWhitespace).joined()
    }

    func testCanonicallyEquivalentTitlesWithDifferentFoldsStaySeparateSeries() {
        let titles = ["α\u{301}\u{345}", "α\u{345}\u{301}"]
        XCTAssertNotEqual(Array(LibraryOrganizer.normalizedSeriesTitle(titles[0]).unicodeScalars),
                          Array(LibraryOrganizer.normalizedSeriesTitle(titles[1]).unicodeScalars))
        let books = titles.map { Book(title: "1", format: .epub, relativePath: $0, fileSizeBytes: 1, seriesTitle: $0) }
        let items = LibraryOrganizer.groupSeries(books)
        XCTAssertEqual(items.count, 2)
        for item in items {
            guard case .standalone = item else { return XCTFail("expected standalone, got \(item)") }
        }
    }

    func testFolderChildrenSortByOrderFoldedNameNameThenID() {
        let parent = UUID()
        let names = ["b", "B", "Ｂ", "a", "é", "e", "가", "A"]
        let folders = names.enumerated().map { index, name in
            BookFolder(name: name, parentID: parent, sortOrder: index % 2)
        }
        let expected = folders.sorted {
            ($0.sortOrder, $0.name.folding(options: searchOptions, locale: locale), $0.name, $0.id.uuidString)
                < ($1.sortOrder, $1.name.folding(options: searchOptions, locale: locale), $1.name, $1.id.uuidString)
        }
        XCTAssertEqual(LibraryOrganizer.FolderTree(folders).children(of: parent), expected)
    }

    func testAnnotationSortKeysOrderLikeTheFullComparator() {
        let book = Book(title: "Book", format: .epub, relativePath: "b", fileSizeBytes: 1)
        let base = Date(timeIntervalSince1970: 1_000)
        var generator = Generator(state: 9)
        let annotations: [BookAnnotation] = (0..<300).map { _ in
            let anchor: AnnotationAnchor
            switch generator.next(3) {
            case 0: anchor = .textByteRange(start: UInt64(generator.next(5)), end: 9)
            case 1: anchor = .epubChapter(chapterIndex: generator.next(3), startOffset: generator.next(4), endOffset: 9)
            default: anchor = .pdfPage(pageIndex: generator.next(3), snippet: "")
            }
            return BookAnnotation(bookID: book.id, kind: .highlight, anchor: anchor, selectedText: "바람 wind",
                                  createdAt: base.addingTimeInterval(Double(generator.next(4))))
        }
        func position(_ anchor: AnnotationAnchor) -> (Int, Int, UInt64, UInt64, Int, Int) {
            switch anchor {
            case let .textByteRange(start, end): return (0, 0, start, end, 0, 0)
            case let .epubChapter(index, start, end, _): return (1, index, 0, 0, start, end)
            case let .pdfPage(index, _): return (2, index, 0, 0, 0, 0)
            }
        }
        for order in [AnnotationSearchFilter.SortOrder.position, .newest] {
            let expected = annotations.sorted { lhs, rhs in
                if order == .position, position(lhs.anchor) != position(rhs.anchor) {
                    return position(lhs.anchor) < position(rhs.anchor)
                }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let actual = AnnotationSearchFilter(query: "WIND", sortOrder: order).apply(to: annotations, books: [book])
            XCTAssertEqual(actual.map(\.id), expected.map(\.id))
        }
    }

    func testMarkdownQuoteNormalizesEveryLineBreakForm() throws {
        let book = Book(title: "Book", format: .plainText, relativePath: "b", fileSizeBytes: 1)
        let annotation = BookAnnotation(bookID: book.id, kind: .highlight, anchor: .textByteRange(start: 0, end: 1),
                                        selectedText: "a\r\nb\rc\nd")
        let markdown = try XCTUnwrap(AnnotationExporter.markdown(for: book, annotations: [annotation],
                                                                exportedAt: Date(timeIntervalSince1970: 0)))
        XCTAssertTrue(markdown.contains("> a\n> b\n> c\n> d\n"))
    }
}
