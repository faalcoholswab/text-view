import Foundation
import ReaderCore
import XCTest

final class PDFPageEndTests: XCTestCase {
    private let viewport = CGRect(x: 0, y: 0, width: 600, height: 800)

    func testSinglePageMustShowItsBottomBeforeCompleting() {
        XCTAssertFalse(PDFPageEnd.isVisible(lastPage: CGRect(x: 0, y: 780, width: 600, height: 400), viewport: viewport))
        XCTAssertTrue(PDFPageEnd.isVisible(lastPage: CGRect(x: 0, y: 400, width: 600, height: 400), viewport: viewport))
    }

    func testSpreadCompletesOnlyWhenFinalPagesOwnBottomIsVisible() {
        XCTAssertFalse(PDFPageEnd.isVisible(lastPage: CGRect(x: 300, y: 500, width: 300, height: 400), viewport: viewport))
        XCTAssertFalse(PDFPageEnd.isVisible(lastPage: CGRect(x: 600, y: 300, width: 300, height: 400), viewport: viewport))
        XCTAssertTrue(PDFPageEnd.isVisible(lastPage: CGRect(x: 300, y: 300, width: 300, height: 400), viewport: viewport))
    }
}
