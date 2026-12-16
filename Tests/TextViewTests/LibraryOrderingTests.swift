import ReaderCore
import XCTest
@testable import TextView

final class LibraryOrderingTests: XCTestCase {
    @MainActor
    func testProgressOrderChangesEvenWhenBothBooksRemainInReading() async {
        let scope = LibraryCatalogScope()
        let cache = LibraryView.LibraryFilterCache()
        let query = LibraryView.OrganizationQuery(
            scope: .library, folderID: nil, smart: .reading, collectionBookIDs: nil, tagIDs: [], tagMatch: .all
        )
        func row(_ title: String, page: Int) -> LibraryCatalogRow {
            let book = Book(title: title, format: .pdf, relativePath: title, fileSizeBytes: 100)
            return LibraryCatalogRow(ReadingSelection(
                book: book, progress: ReadingProgress(bookID: book.id, pageIndex: page, pageCount: 100)
            ))
        }
        func titles() -> [String] {
            cache.resolve(
                catalog: scope, search: "", sort: .progress, storedFormat: nil, organization: query, groupSeries: false
            ).visible.map(\.book.title)
        }
        let first = row("A", page: 9)
        let second = row("B", page: 49)
        scope.replaceRows([first, second])
        XCTAssertEqual(titles(), ["B", "A"])
        scope.updateProgress(ReadingProgress(bookID: first.id, pageIndex: 79, pageCount: 100), for: first)
        XCTAssertEqual(titles(), ["A", "B"])
    }

    @MainActor
    func testReplacingCatalogDropsRemovedNeighbor() async {
        let scope = LibraryCatalogScope()
        let rows = ["A", "B"].map { title in
            LibraryCatalogRow(ReadingSelection(
                book: Book(title: title, format: .pdf, relativePath: title, fileSizeBytes: 100), progress: nil
            ))
        }
        scope.replaceRows(rows)
        XCTAssertEqual(scope.neighbors(of: rows[0].id).next?.title, "B")
        scope.replaceRows([rows[0]])
        XCTAssertNil(scope.neighbors(of: rows[0].id).next)
    }
}
