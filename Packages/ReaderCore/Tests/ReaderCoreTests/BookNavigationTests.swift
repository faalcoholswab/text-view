import Foundation
import ReaderCore
import XCTest

final class BookNavigationTests: XCTestCase {
    func testSeriesTakesPrecedenceAcrossFoldersAndUsesVolumeIndex() {
        let folder = UUID()
        let first = book("Zulu", format: .epub, series: "A Saga", index: 2)
        let current = book("Middle", format: .pdf, folder: folder, series: "a saga", index: 2.5)
        let last = book("Alpha", format: .comicArchive, series: "Ａ Saga", index: 10)
        let unnumbered = book("A", series: "A Saga")
        let unrelated = book("Middle 2", folder: folder)
        let vault = book("Vault volume", series: "A Saga", index: 3, isSecretVault: true)
        let books = [last, current, unrelated, unnumbered, first, vault]

        let neighbors = BookNeighbors.around(current.id, in: books)
        XCTAssertEqual(neighbors.previous?.id, first.id)
        XCTAssertEqual(neighbors.next?.id, last.id)
        XCTAssertEqual(BookNeighbors.around(last.id, in: books).next?.id, unnumbered.id)
    }

    func testFolderUsesNaturalTitlesAndDoesNotCrossBoundariesOrWrap() {
        let folder = UUID()
        let first = book("Book 1", folder: folder)
        let second = book("Book 2", folder: folder, series: "Only Volume", index: 1)
        let last = book("Book 10", folder: folder)
        let foreign = book("Book 3", folder: UUID())
        let vault = book("Book 4", folder: folder, series: "Only Volume", index: 2, isSecretVault: true)
        let books = [last, foreign, vault, second, first]

        XCTAssertNil(BookNeighbors.around(first.id, in: books).previous)
        let neighbors = BookNeighbors.around(second.id, in: books)
        XCTAssertEqual(neighbors.previous?.id, first.id)
        XCTAssertEqual(neighbors.next?.id, last.id)
        XCTAssertNil(BookNeighbors.around(last.id, in: books).next)
        XCTAssertEqual(BookNeighbors.around(vault.id, in: books), .none)
    }

    func testUnfiledBooksShareTheRootButMissingBooksHaveNoNeighbors() {
        let first = book("Book 2")
        let second = book("Book 10")
        let filed = book("Book 3", folder: UUID())
        let books = [second, filed, first]

        XCTAssertEqual(BookNeighbors.around(first.id, in: books).next?.id, second.id)
        XCTAssertEqual(BookNeighbors.around(UUID(), in: books), .none)
    }

    private func book(_ title: String, format: BookFormat = .plainText, folder: UUID? = nil,
                      series: String? = nil, index: Double? = nil, isSecretVault: Bool = false) -> Book {
        Book(title: title, format: format, relativePath: title, fileSizeBytes: 1,
             folderID: folder, seriesTitle: series, seriesIndex: index, isSecretVault: isSecretVault)
    }
}
