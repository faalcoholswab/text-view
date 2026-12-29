import Foundation
import ReaderCore
import XCTest

final class FirstBookImportTests: XCTestCase {
    func testModesSurviveGuideDismissalAndCancelReturnsToFirstBook() {
        for mode in BookStorageMode.allCases {
            var flow = FirstBookImport.dismissingGuide(mode)
            let id = UUID()
            flow.pickerPresented(id)
            XCTAssertEqual(flow, .dismissingGuide(mode))
            flow.guideDismissed()
            XCTAssertEqual(flow, .ready(mode))
            flow.pickerPresented(id)
            flow.cancelled(UUID())
            XCTAssertEqual(flow, .picking(id))
            flow.cancelled(id)
            XCTAssertEqual(flow, .resumeGuide)
        }
    }

    func testFailureAndCopyRetryOfferTipsOnlyAfterSuccess() {
        let first = UUID(), retry = UUID()
        var flow = FirstBookImport.ready(.linked)
        flow.pickerPresented(nil)
        XCTAssertEqual(flow, .resumeGuide)
        flow.pickerPresented(first)
        flow.received(first)
        flow.cancelled(first)
        XCTAssertEqual(flow, .importing(first))
        flow.finished(first, added: false)
        XCTAssertEqual(flow, .resumeGuide)
        flow.pickerPresented(retry)
        flow.received(retry)
        flow.finished(first, added: true)
        XCTAssertEqual(flow, .importing(retry))
        flow.finished(retry, added: true)
        XCTAssertEqual(flow, .offerTips)
    }

    func testOrdinaryLibraryPickerCannotReopenOnboarding() {
        let id = UUID()
        var flow = FirstBookImport.idle
        flow.pickerPresented(id)
        flow.received(id)
        flow.cancelled(id)
        flow.finished(id, added: true)
        XCTAssertEqual(flow, .idle)
    }
}
