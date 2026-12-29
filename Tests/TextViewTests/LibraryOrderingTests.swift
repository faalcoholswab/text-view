import ReaderCore
import XCTest
@testable import TextView

final class LibraryOrderingTests: XCTestCase {
    func testShelfProgressDistinguishesRoundingFromReachingTheEndOfTheFile() {
        let text = Book(title: "바다", format: .plainText, relativePath: "sea.txt", fileSizeBytes: 1000)
        func progress(offset: UInt64, fraction: Double) -> ShelfReadingProgress {
            let value = ReadingProgress(bookID: text.id, byteOffset: offset, fraction: fraction)
            return ShelfReadingProgress(ReadingSelection(book: text, progress: value))
        }
        let fresh = ShelfReadingProgress(ReadingSelection(book: text, progress: nil))
        XCTAssertNil(fresh.fraction)
        XCTAssertEqual(fresh.state, .unread)
        XCTAssertEqual(progress(offset: 999, fraction: 0.999).fraction, 0.99)
        XCTAssertEqual(progress(offset: 999, fraction: 0.999).state, .reading)
        XCTAssertEqual(progress(offset: 1000, fraction: 0.999).fraction, 1)
        XCTAssertEqual(progress(offset: 1000, fraction: 0.999).state, .finished)
        let pdf = Book(title: "지도", format: .pdf, relativePath: "map.pdf", fileSizeBytes: 100)
        let last = ReadingProgress(bookID: pdf.id, pageIndex: 12, pageCount: 13)
        XCTAssertEqual(ShelfReadingProgress(ReadingSelection(book: pdf, progress: last)).fraction, 1)
        XCTAssertNil(ShelfReadingProgress(ReadingSelection(book: text, progress: last)).fraction)
    }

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

    @MainActor
    private func query(_ scope: LibraryOrganizer.Scope = .library) -> LibraryView.OrganizationQuery {
        .init(scope: scope, folderID: nil, smart: .all, collectionBookIDs: nil, tagIDs: [], tagMatch: .all)
    }

    @MainActor
    private func catalogRow(
        _ title: String, author: String? = nil, format: BookFormat = .plainText, series: String? = nil,
        folder: UUID? = nil, tags: [UUID] = [], secret: Bool = false
    ) -> LibraryCatalogRow {
        let book = Book(title: title, format: format, relativePath: title, fileSizeBytes: 100, folderID: folder,
                        tagIDs: tags, seriesTitle: series, author: author, isSecretVault: secret)
        return LibraryCatalogRow(ReadingSelection(book: book, progress: nil))
    }

    @MainActor
    func testSearchRefinementsClearingAndScopeChangesPreserveRowsAndFacets() async {
        let cache = LibraryView.LibraryFilterCache()
        let first = LibraryCatalogScope()
        let second = LibraryCatalogScope()
        let tag = UUID(), folder = UUID()
        let a = catalogRow("산 10", author: "윤", series: "바다", folder: folder, tags: [tag])
        let b = catalogRow("산 2", author: "최", format: .pdf, series: "바다", folder: folder)
        let c = catalogRow("서점", author: "윤", format: .pdf, tags: [tag])
        let secret = catalogRow("바다 비밀", secret: true)
        first.replaceRows([c, b, secret, a])
        second.replaceRows([a])
        var options = query()
        func load(_ term: String, _ format: BookFormat? = nil, _ grouped: Bool = false) -> LibraryView.FilteredLibrary {
            cache.resolve(catalog: first, search: term, sort: .title, storedFormat: format,
                          organization: options, groupSeries: grouped)
        }
        let original = load("", nil, true)
        XCTAssertEqual(original.seriesRows?.count, 2)
        XCTAssertEqual(original.folderBookCounts, [folder: 2])
        XCTAssertEqual(original.formatCounts.reduce(0) { $0 + $1.count }, 3)
        XCTAssertEqual(load("바").visible.map(\.id), [b.id, a.id])
        XCTAssertEqual(load(" 산 10 ", nil, true).seriesRows?.count, 1)
        XCTAssertEqual(load("윤").visibleIDs, [a.id, c.id])
        XCTAssertEqual(load("바다", .pdf).visibleIDs, [b.id])
        XCTAssertEqual(load("산", .epub).visibleIDs, [a.id, b.id])
        XCTAssertEqual(load("   ", nil, true).visible.map(\.id), original.visible.map(\.id))
        options.tagIDs = [tag]
        XCTAssertEqual(load("").visibleIDs, [a.id, c.id])
        options.folderID = folder
        XCTAssertEqual(load("윤").visibleIDs, [a.id])
        options = query()
        options.collectionBookIDs = [a.id, secret.id, UUID(), b.id]
        XCTAssertEqual(load("바다").visible.map(\.id), [a.id, b.id])
        options = query(.vaultUnlocked)
        XCTAssertEqual(load("바다").visible.map(\.id), [secret.id])
        options = query()
        XCTAssertEqual(load("바다").visibleIDs, [a.id, b.id])
        // Two catalogs can both be at version one.
        let switched = cache.resolve(catalog: second, search: "바다", sort: .title,
                                     storedFormat: nil, organization: options, groupSeries: false)
        XCTAssertEqual(switched.visibleIDs, [a.id])
        first.replaceRows([c])
        XCTAssertTrue(load("산").visibleIDs.isEmpty)
        XCTAssertEqual(load("").visibleIDs, [c.id])
    }

    @MainActor
    func testClearingAnUnlockedShelfReleasesCachedBookReferences() async {
        let cache = LibraryView.LibraryFilterCache()
        let catalog = LibraryCatalogScope()
        weak var released: LibraryCatalogRow?
        do {
            let secret = catalogRow("탐색", secret: true)
            released = secret
            catalog.replaceRows([secret])
            _ = cache.resolve(catalog: catalog, search: "탐", sort: .author, storedFormat: nil,
                              organization: query(.vaultUnlocked), groupSeries: true)
            catalog.replaceRows([])
        }
        cache.clear()
        XCTAssertNil(released)
    }

    @MainActor
    func testPreparedAlphabeticOrderMatchesLocaleOrderingAndRejectsStaleCatalog() async throws {
        let catalog = LibraryCatalogScope()
        let authors: [String?] = [" 윤 ", nil, "최", "Á", "Á", "윤", "  ", "Author 20", "Author 2", "Ａ"]
        let rows = (0..<380).map { i in
            catalogRow("기록 \(380 - i)", author: authors[i % authors.count], format: i % 3 == 0 ? .epub : .plainText)
        }
        catalog.replaceRows(rows)
        let options = query()
        for sort in [LibraryView.LibrarySort.title, .author] {
            let request = try XCTUnwrap(LibraryView.PreparedOrder.Request(catalog: catalog, sort: sort, organization: options))
            let order = try await LibraryView.PreparedOrder.prepare(request, catalog: catalog)
            let expected = rows.map(\.book).sorted { lhs, rhs in
                if sort == .author {
                    let left = lhs.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let right = rhs.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if left.isEmpty != right.isEmpty { return right.isEmpty }
                    let result = left.localizedStandardCompare(right)
                    if result != .orderedSame { return result == .orderedAscending }
                }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            XCTAssertEqual(order.ids, expected.map(\.id))
            let cache = LibraryView.LibraryFilterCache()
            for term in ["", "기록 2", "  기 ", "윤", "", "Author"] {
                let result = cache.resolve(catalog: catalog, search: term, sort: sort, storedFormat: .plainText,
                                           organization: options, groupSeries: false, prepared: order)
                let filtered = LibraryOrganizer.books(expected, in: .format(.plainText), search: term)
                XCTAssertEqual(result.visible.map(\.id), filtered.map(\.id))
                XCTAssertEqual(result.visibleIDs, Set(filtered.map(\.id)))
            }
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await LibraryView.PreparedOrder.prepare(request, catalog: catalog)
            }
            do {
                _ = try await cancelled.value
                XCTFail("Cancelled sort was published")
            } catch is CancellationError {}
        }
        let request = try XCTUnwrap(LibraryView.PreparedOrder.Request(catalog: catalog, sort: .title, organization: options))
        let order = try await LibraryView.PreparedOrder.prepare(request, catalog: catalog)
        let switchToAuthor = try XCTUnwrap(LibraryView.PreparedOrder.Request(
            catalog: catalog, sort: .author, organization: options
        ))
        XCTAssertEqual(switchToAuthor.displayOrder(whilePreparing: order)?.ids, order.ids)
        catalog.replaceRows(Array(rows.reversed()))
        let updated = try XCTUnwrap(LibraryView.PreparedOrder.Request(catalog: catalog, sort: .author, organization: options))
        XCTAssertNil(updated.displayOrder(whilePreparing: order))
        catalog.replaceRows([catalogRow("새 책")])
        let result = LibraryView.LibraryFilterCache().resolve(
            catalog: catalog, search: "", sort: .title, storedFormat: nil,
            organization: options, groupSeries: false, prepared: order
        )
        XCTAssertEqual(result.visible.map(\.book.title), ["새 책"])
        do {
            _ = try await LibraryView.PreparedOrder.prepare(request, catalog: catalog)
            XCTFail("Stale sort was published")
        } catch is CancellationError {}
    }
}
