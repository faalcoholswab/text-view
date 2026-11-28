import Foundation
import XCTest
@testable import ReaderCore

final class ReaderBookmarkIntentTests: XCTestCase {
    func testQueuedBookmarkActionsCannotReverseWhenStateChangesDuringDismissal() {
        let bookID = UUID()
        let saved = Bookmark(bookID: bookID, byteOffset: 40, previewText: "Original")
        let replacement = Bookmark(bookID: bookID, byteOffset: 40, previewText: "Replacement")

        let add = ReaderBookmarkIntent(position: 40, bookmarks: [])
        XCTAssertEqual(add.revalidated(currentPosition: 40, bookmarks: []), .add(position: 40))
        XCTAssertNil(add.revalidated(currentPosition: 40, bookmarks: [saved]))
        XCTAssertNil(add.revalidated(currentPosition: 41, bookmarks: []))

        let remove = ReaderBookmarkIntent(position: 40, bookmarks: [saved])
        XCTAssertEqual(remove.revalidated(currentPosition: 41, bookmarks: [saved]), .remove(bookmarkID: saved.id))
        XCTAssertNil(remove.revalidated(currentPosition: 40, bookmarks: []))
        XCTAssertNil(remove.revalidated(currentPosition: 40, bookmarks: [replacement]))
    }
}
