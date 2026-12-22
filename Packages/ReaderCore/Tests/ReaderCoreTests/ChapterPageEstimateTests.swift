import ReaderCore
import XCTest

final class ChapterPageEstimateTests: XCTestCase {
    func testUnmeasuredChaptersFollowTheirShareOfTheText() throws {
        let estimate = try XCTUnwrap(ChapterPageEstimate(chapterSizes: [1_000, 3_000, 10, 2_000], measuredPages: [0: 10]))
        XCTAssertEqual(estimate.pageCount, 10 + 30 + 1 + 20)
        XCTAssertEqual(estimate.pageIndex(chapter: 1, localPage: 0), 10)
        XCTAssertEqual(estimate.pageIndex(chapter: 3, progress: 1), 60)
        XCTAssertNil(estimate.pageIndex(chapter: 4, localPage: 0))
        XCTAssertNil(estimate.pageIndex(chapter: -1, progress: 0))
    }

    func testEveryPageNumberLeadsToThatPage() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let sizes = (0..<Int.random(in: 1...40, using: &random)).map { _ in UInt64.random(in: 1...60_000, using: &random) }
            var measured: [Int: Int] = [:]
            for chapter in sizes.indices where chapter == 0 || Bool.random(using: &random) {
                measured[chapter] = Int.random(in: 1...50, using: &random)
            }
            let estimate = try XCTUnwrap(ChapterPageEstimate(chapterSizes: sizes, measuredPages: measured))
            for page in 0..<min(estimate.pageCount, 400) {
                let target = estimate.location(ofPage: page)
                XCTAssertEqual(estimate.pageIndex(chapter: target.chapter, progress: target.progress), page)
            }
            let last = estimate.location(ofPage: .max)
            XCTAssertEqual(last.chapter, sizes.count - 1)
            XCTAssertEqual(estimate.pageIndex(chapter: last.chapter, progress: last.progress), estimate.pageCount - 1)
            XCTAssertEqual(estimate.location(ofPage: -5).chapter, 0)
        }
    }

    func testNeedsAMeasuredChapterAndSurvivesExtremeInput() throws {
        XCTAssertNil(ChapterPageEstimate(chapterSizes: [], measuredPages: [0: 3]))
        XCTAssertNil(ChapterPageEstimate(chapterSizes: [100], measuredPages: [:]))
        XCTAssertNil(ChapterPageEstimate(chapterSizes: [100], measuredPages: [0: 0, 5: 4]))
        let estimate = try XCTUnwrap(ChapterPageEstimate(chapterSizes: [1, .max, .max], measuredPages: [0: .max]))
        XCTAssertEqual(estimate.pageCount, 3_000_000)
        XCTAssertEqual(estimate.pageIndex(chapter: 1, progress: .nan), 1_000_000)
    }
}
