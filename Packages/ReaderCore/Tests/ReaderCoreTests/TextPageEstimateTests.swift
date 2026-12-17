import XCTest
@testable import ReaderCore

final class TextPageEstimateTests: XCTestCase {
    private func window(
        _ range: Range<UInt64>, page: Int = 0, count: Int, complete: Bool = false, lastStart: UInt64? = nil
    ) -> TextPageEstimate.Window {
        TextPageEstimate.Window(
            byteRange: range, pageIndex: page, pageCount: count, isComplete: complete, lastPageStartByte: lastStart
        )
    }

    func testPartialWindowUsesOnlyBytesCoveredByCutPages() throws {
        let estimate = try XCTUnwrap(TextPageEstimate.resolve(
            window(200_000..<300_000, page: 1, count: 3, lastStart: 204_000),
            measured: [], contentStart: 0, fileSize: 1_000_000
        ))
        XCTAssertEqual(estimate, TextPageEstimate(index: 101, count: 500))
    }

    func testPartialWindowStaysAtTrueCountAsMorePagesAreCut() throws {
        for cut in 2...50 {
            let estimate = try XCTUnwrap(TextPageEstimate.resolve(
                window(200_000..<300_000, page: cut - 1, count: cut, lastStart: 200_000 + UInt64(cut - 1) * 2_000),
                measured: [], contentStart: 0, fileSize: 1_000_000
            ))
            XCTAssertEqual(estimate.count, 500, "cut \(cut)")
            XCTAssertEqual(estimate.index, 100 + cut - 1, "cut \(cut)")
        }
    }

    func testPartialWindowWithoutCoveredPagesHasNoEstimate() {
        let book = (contentStart: UInt64(0), fileSize: UInt64(1_000_000))
        XCTAssertNil(TextPageEstimate.resolve(
            window(200_000..<300_000, count: 1, lastStart: 200_000), measured: [],
            contentStart: book.contentStart, fileSize: book.fileSize
        ))
        XCTAssertNil(TextPageEstimate.resolve(
            window(200_000..<300_000, count: 3), measured: [],
            contentStart: book.contentStart, fileSize: book.fileSize
        ))
        XCTAssertNil(TextPageEstimate.resolve(
            window(200_000..<300_000, count: 3, lastStart: 200_000), measured: [],
            contentStart: book.contentStart, fileSize: book.fileSize
        ))
    }

    func testMeasuredWindowsOutrankPartialCoverage() throws {
        let estimate = try XCTUnwrap(TextPageEstimate.resolve(
            window(100_000..<200_000, page: 2, count: 3, lastStart: 102_000),
            measured: [(range: 0..<100_000, count: 40)], contentStart: 0, fileSize: 1_000_000
        ))
        XCTAssertEqual(estimate, TextPageEstimate(index: 42, count: 400))
    }

    func testCompleteWindowKeepsMeasuredTotals() throws {
        let estimate = try XCTUnwrap(TextPageEstimate.resolve(
            window(100_000..<200_000, page: 7, count: 40, complete: true),
            measured: [(range: 100_000..<200_000, count: 40)], contentStart: 0, fileSize: 1_000_000
        ))
        XCTAssertEqual(estimate, TextPageEstimate(index: 47, count: 400))
    }

    func testMeasuredNeighboursCountExactlyAndTheRestByRatio() throws {
        let estimate = try XCTUnwrap(TextPageEstimate.resolve(
            window(100_000..<200_000, page: 0, count: 50, complete: true),
            measured: [(range: 0..<100_000, count: 30), (range: 100_000..<200_000, count: 50)],
            contentStart: 0, fileSize: 400_000
        ))
        XCTAssertEqual(estimate, TextPageEstimate(index: 30, count: 160))
    }

    func testIndexStaysInsideCutPagesAndBook() throws {
        let estimate = try XCTUnwrap(TextPageEstimate.resolve(
            window(3..<10_003, page: 10, count: 3, lastStart: 4_003),
            measured: [], contentStart: 3, fileSize: 10_003
        ))
        XCTAssertEqual(estimate, TextPageEstimate(index: 2, count: 5))
    }
}

final class ReaderPageFrameHoldTests: XCTestCase {
    func testFollowsCurrentFrameWhileNotHolding() {
        let hold = ReaderPageFrameHold<Int>()
        XCTAssertEqual(hold.resolve(1), 1)
        XCTAssertEqual(hold.resolve(2), 2)
    }

    func testHoldsTheFrameLaidOutBeforeTheHoldUntilReleased() {
        let hold = ReaderPageFrameHold<Int>()
        _ = hold.resolve(800)
        XCTAssertTrue(hold.setHolding(true))
        XCTAssertEqual(hold.resolve(764), 800)
        XCTAssertEqual(hold.resolve(500), 800)
        XCTAssertTrue(hold.setHolding(false))
        XCTAssertEqual(hold.resolve(800), 800)
        XCTAssertEqual(hold.resolve(764), 764)
    }

    func testHoldStartedBeforeAnyLayoutKeepsTheFirstFrame() {
        let hold = ReaderPageFrameHold<Int>()
        hold.setHolding(true)
        XCTAssertEqual(hold.resolve(764), 764)
        XCTAssertEqual(hold.resolve(800), 764)
    }

    func testRecaptureTakesTheNextFrameAndHoldsIt() {
        let hold = ReaderPageFrameHold<Int>()
        _ = hold.resolve(800)
        hold.setHolding(true)
        hold.recapture()
        XCTAssertEqual(hold.resolve(760), 760)
        XCTAssertEqual(hold.resolve(700), 760)
    }

    func testReportsOnlyChangesOfHolding() {
        let hold = ReaderPageFrameHold<Int>()
        XCTAssertFalse(hold.setHolding(false))
        XCTAssertTrue(hold.setHolding(true))
        XCTAssertFalse(hold.setHolding(true))
        XCTAssertTrue(hold.isHolding)
    }
}
