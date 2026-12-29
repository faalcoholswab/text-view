import ReaderCore
import XCTest

final class ReaderPageReadoutTests: XCTestCase {
    func testPreviewAndPageJumpRoundTripOnEveryPage() {
        for count in [1, 2, 3, 4, 11, 1000, 10001] {
            for i in 0..<count {
                let position = ReaderPageReadout(index: i, count: count)
                XCTAssertEqual(ReaderPageReadout.index(at: position.fraction, count: count), i)
            }
        }
        for fraction: Double in [.nan, .infinity, -.infinity, -3, 0] {
            XCTAssertEqual(ReaderPageReadout.index(at: fraction, count: 10), 0)
        }
        XCTAssertEqual(ReaderPageReadout.index(at: 1, count: .max), .max - 1)
        XCTAssertEqual(ReaderPageReadout.index(at: 1.1, count: 27), 26)
        XCTAssertEqual(ReaderPageReadout.index(at: 0.5, count: 20), 10)
    }

    func testSpreadAndContentBounds() {
        let finalSpread = ReaderPageReadout(index: 4, count: 6, pagesPerScreen: 2)
        XCTAssertEqual(finalSpread.lastIndex, 5)
        XCTAssertEqual(finalSpread.fraction, 1)
        XCTAssertTrue(finalSpread.shows(4))
        XCTAssertTrue(finalSpread.shows(5))
        XCTAssertFalse(finalSpread.shows(3))
        XCTAssertFalse(finalSpread.shows(6))
        XCTAssertEqual(ReaderPageReadout(index: 4, count: 5, pagesPerScreen: 2).lastIndex, 4)
        XCTAssertEqual(ReaderPageReadout(index: -1, count: 0, pagesPerScreen: 0).lastIndex, 0)
        XCTAssertEqual(ReaderPageReadout.fraction(at: 2, start: 3, end: 103), 0)
        XCTAssertEqual(ReaderPageReadout.fraction(at: 53, start: 3, end: 103), 0.5)
        XCTAssertEqual(ReaderPageReadout.fraction(at: .max, start: 3, end: 103), 1)
        XCTAssertEqual(ReaderPageReadout.fraction(at: 65, start: 3, end: 3), 0)
    }

    func testPartialPaginationIsStableUntilMeasuredAndResetsOnReflow() throws {
        var preview = TextPageEstimate.Preview()
        func read(_ cuts: Int, end: UInt64, complete: Bool = false) throws -> TextPageEstimate {
            let window = TextPageEstimate.Window(
                byteRange: 3..<10_003, pageIndex: cuts - 1, pageCount: cuts,
                isComplete: complete, lastPageStartByte: end
            )
            return try XCTUnwrap(preview.resolve(window, measured: [], contentStart: 3, fileSize: 100_003))
        }
        XCTAssertEqual(try read(2, end: 1_003).count, 100)
        let more = try read(5, end: 6_003)
        XCTAssertEqual(more.count, 100)
        XCTAssertEqual(more.index, 4)
        XCTAssertEqual(try read(8, end: 9_003, complete: true).count, 80)
        preview = .init()
        XCTAssertEqual(try read(2, end: 503).count, 200)
    }

    func testScrubbingAndPageEntryUseTheSameChapterBoundaries() throws {
        let book = try XCTUnwrap(ChapterPageEstimate(chapterSizes: [1, 11, 99], measuredPages: [0: 1, 1: 2, 2: 98]))
        XCTAssertEqual(book.chapterFractions, [0, 0.01, 0.03])
        for page in 0..<book.pageCount {
            let fraction = Double(page) / Double(book.pageCount - 1)
            let target = book.location(at: fraction)
            XCTAssertEqual(book.pageIndex(chapter: target.chapter, progress: target.progress), page)
            XCTAssertEqual(ScrubberTickLayout.activeChapterIndex(
                for: fraction, chapterStarts: book.chapterFractions
            ), target.chapter)
        }
        XCTAssertEqual(book.location(at: 0.02).chapter, 1)
        XCTAssertEqual(book.location(at: 0.03).chapter, 2)
    }

    func testRotationAndFontChangesRememberOnlyCompatibleMeasurements() throws {
        let sizes: [UInt64] = [20, 80]
        var measurements = ChapterPageMeasurements<String>()
        XCTAssertTrue(measurements.select("phone"))
        var book = measurements.record(chapter: 0, count: 4, sizes: sizes)
        XCTAssertEqual(book?.pageCount, 20)
        book = measurements.record(chapter: 1, count: 11, sizes: sizes)
        XCTAssertEqual(book?.isComplete, true)
        XCTAssertFalse(measurements.select("phone"))
        XCTAssertEqual(measurements.record(chapter: 1, count: 11, sizes: sizes), book)
        XCTAssertTrue(measurements.select("spread"))
        XCTAssertNil(measurements.count(in: 1))
        XCTAssertEqual(measurements.record(chapter: 0, count: 2, sizes: sizes)?.pageCount, 10)
        measurements.select("larger")
        XCTAssertEqual(measurements.record(chapter: 0, count: 8, sizes: sizes)?.pageCount, 40)
        measurements.select("phone")
        XCTAssertEqual(measurements.record(chapter: 0, count: 4, sizes: sizes), book)
        let afterImage = measurements.record(chapter: 0, count: 5, sizes: sizes)
        XCTAssertEqual(afterImage?.pageCount, 16)
        measurements.discardInactiveLayouts()
        XCTAssertEqual(measurements.count(in: 1), 11)
        measurements.select("spread")
        XCTAssertNil(measurements.count(in: 0))
    }

    func testChapterEstimatesExcludeCoversAndBecomeExact() throws {
        let sizes: [UInt64] = [50, 10_000, 20_000]
        let cover = try XCTUnwrap(ChapterPageEstimate(chapterSizes: sizes, measuredPages: [0: 1]))
        XCTAssertFalse(cover.isComplete)
        XCTAssertFalse(cover.hasPageSample)
        let first = try XCTUnwrap(ChapterPageEstimate(chapterSizes: sizes, measuredPages: [0: 1, 1: 10, 6: 10]))
        XCTAssertEqual(first.pageCount, 31)
        XCTAssertFalse(first.isComplete)
        XCTAssertTrue(first.hasPageSample)
        XCTAssertEqual(first.pageIndex(chapter: 2, progress: 1), 30)
        XCTAssertNil(first.pageIndex(chapter: .max, localPage: 1))
        XCTAssertNil(first.pageIndex(chapter: .max, progress: 0.5))
        let final = try XCTUnwrap(ChapterPageEstimate(chapterSizes: sizes, measuredPages: [0: 1, 1: 10, 2: 18]))
        XCTAssertTrue(final.isComplete)
        XCTAssertEqual(final.pageCount, 29)
        XCTAssertEqual(final.pageIndex(chapter: 2, localPage: .max), 28)
        let single = try XCTUnwrap(ChapterPageEstimate(chapterSizes: [1], measuredPages: [0: 1]))
        XCTAssertTrue(single.isComplete)
        XCTAssertTrue(single.hasPageSample)
    }
}
