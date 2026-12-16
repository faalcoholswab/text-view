import Foundation
import XCTest
@testable import RemoteKit

final class RemoteListingPagesTests: XCTestCase {
    private let serverID = UUID()

    private func id(_ key: String) -> RemoteItem.ID {
        RemoteItem.ID(serverID: serverID, key: key)
    }

    @MainActor
    func testOutOfOrderPageIsIgnoredUntilItsCursorIsCurrent() async {
        let first = RemoteListing(items: [], nextPage: id("B"))
        let pages = RemoteListingPages(first)
        let book = RemoteItem(id: id("book"), name: "Book")
        let third = RemoteListing(items: [book], isTruncated: true)

        pages.append(third, requested: id("C"))
        XCTAssertEqual(pages.listing, first)
        pages.append(.init(items: [], nextPage: id("C")), requested: id("B"))
        XCTAssertEqual(pages.listing.nextPage, id("C"))
        pages.append(third, requested: id("C"))
        XCTAssertEqual(pages.listing.items, [book])
    }

    @MainActor
    func testSecondResponseForTheSameCursorCannotReplaceTheNextPageOrAddBooks() async {
        let pages = RemoteListingPages(.init(items: [], nextPage: id("B")))
        let book = RemoteItem(id: id("book"), name: "Book")
        let late = RemoteItem(id: id("late"), name: "Late")
        pages.append(.init(items: [book], nextPage: id("C")), requested: id("B"))
        pages.append(.init(items: [late], nextPage: id("D")), requested: id("B"))

        XCTAssertEqual(pages.listing.items, [book])
        XCTAssertEqual(pages.listing.nextPage, id("C"))
    }

    @MainActor
    func testCycleBackToAnIntermediateCursorStopsAfterTheLastNewPage() async {
        let a = RemoteItem(id: id("1"), name: "One")
        let b = RemoteItem(id: id("2"), name: "Two")
        let c = RemoteItem(id: id("3"), name: "Three")
        var first = RemoteListing(items: [a], nextPage: id("B"))
        first.pageID = id("A")
        let pages = RemoteListingPages(first)

        pages.append(.init(items: [b], nextPage: id("C")), requested: id("B"))
        XCTAssertEqual(pages.listing.nextPage, id("C"))
        pages.append(.init(items: [b, c], nextPage: id("B")), requested: id("C"))
        XCTAssertEqual(pages.listing.items, [a, b, c])
        XCTAssertNil(pages.listing.nextPage)
    }

    @MainActor
    func testAppendedPageCannotOfferItsOwnResolvedIDAsTheNextPage() async {
        let pages = RemoteListingPages(.init(items: [], nextPage: id("alias")))
        let book = RemoteItem(id: id("book"), name: "Book")
        var page = RemoteListing(items: [book], nextPage: id("resolved"))
        page.pageID = id("resolved")
        pages.append(page, requested: id("alias"))

        XCTAssertEqual(pages.listing.items, [book])
        XCTAssertNil(pages.listing.nextPage)
    }

    @MainActor
    func testRepeatedIDsKeepTheFirstMetadataAndEncounterOrderAcrossPages() async {
        let first = RemoteItem(id: id("1"), name: "First")
        let second = RemoteItem(id: id("3"), name: "Second")
        let third = RemoteItem(id: id("2"), name: "Third")
        let pages = RemoteListingPages(.init(items: [first], nextPage: id("B")))
        let items: [RemoteItem] = [
            second, RemoteItem(id: first.id, name: "Renamed"), third, RemoteItem(id: second.id, name: "Revised"),
        ]
        pages.append(.init(items: items), requested: id("B"))
        XCTAssertEqual(pages.listing.items, [first, second, third])
    }

    @MainActor
    func testTruncationOnAnyPageSurvivesLaterCompletePages() async {
        for firstTruncated in [false, true] {
            let first = RemoteListing(items: [], nextPage: id("B"), isTruncated: firstTruncated)
            let pages = RemoteListingPages(first)
            pages.append(.init(items: [], nextPage: id("C"), isTruncated: !firstTruncated), requested: id("B"))
            XCTAssertTrue(pages.listing.isTruncated)
            pages.append(.init(items: []), requested: id("C"))
            XCTAssertTrue(pages.listing.isTruncated)
        }
    }

    @MainActor
    func testFirstListingWithoutANextPageIgnoresAppends() async {
        let first = RemoteListing(items: [])
        let pages = RemoteListingPages(first)
        let book = RemoteItem(id: id("book"), name: "Book")
        pages.append(.init(items: [book], nextPage: id("C"), isTruncated: true), requested: id("B"))
        XCTAssertEqual(pages.listing, first)
    }
}
