import XCTest
@testable import ReaderCore

final class ComicSpreadPlannerTests: XCTestCase {
    private func pages(_ planner: ComicSpreadPlanner) -> [[Int]] { planner.slots.map(\.pages) }

    private func plan(
        _ count: Int, ratios: [Double?] = [], spreads: Bool = true, cover: Bool = true, wide: Bool = true,
        direction: ComicReadingDirection = .leftToRight
    ) -> ComicSpreadPlanner {
        ComicSpreadPlanner(
            pageCount: count, aspectRatios: ratios, spreads: spreads, coverPageAlone: cover, widePageAlone: wide,
            direction: direction
        )
    }

    func testSinglePageModeShowsEveryPageAlone() {
        XCTAssertEqual(pages(plan(4, spreads: false)), [[0], [1], [2], [3]])
        XCTAssertEqual(pages(plan(3, direction: .vertical)), [[0], [1], [2]])
    }

    func testCoverAloneThenPairs() {
        XCTAssertEqual(pages(plan(5)), [[0], [1, 2], [3, 4]])
        XCTAssertEqual(pages(plan(6)), [[0], [1, 2], [3, 4], [5]])
    }

    func testWithoutCoverAlonePairsFromTheFirstPage() {
        XCTAssertEqual(pages(plan(4, cover: false)), [[0, 1], [2, 3]])
        XCTAssertEqual(pages(plan(5, cover: false)), [[0, 1], [2, 3], [4]])
    }

    func testWideMiddlePageStandsAloneAndPairingRealigns() {
        // Page 3 is a printed spread: page 2 has no partner before it, page 4 opens a new pair.
        let ratios: [Double?] = [0.7, 0.7, 0.7, 1.4, 0.7, 0.7, 0.7]
        XCTAssertEqual(pages(plan(7, ratios: ratios)), [[0], [1, 2], [3], [4, 5], [6]])
        let afterOdd: [Double?] = [0.7, 0.7, 1.4, 0.7, 0.7]
        XCTAssertEqual(pages(plan(5, ratios: afterOdd)), [[0], [1], [2], [3, 4]])
    }

    func testWidePagesPairWhenNotKeptAlone() {
        let ratios: [Double?] = [0.7, 0.7, 1.4, 0.7]
        XCTAssertEqual(pages(plan(4, ratios: ratios, wide: false)), [[0], [1, 2], [3]])
    }

    func testThresholdIsStrictlyWiderThanOnePointOneFive() {
        XCTAssertEqual(pages(plan(3, ratios: [0.7, 1.15, 0.7])), [[0], [1, 2]])
        XCTAssertEqual(pages(plan(3, ratios: [0.7, 1.16, 0.7])), [[0], [1], [2]])
    }

    func testUnknownAndNonFiniteRatiosCountAsOrdinaryPages() {
        XCTAssertEqual(pages(plan(5, ratios: [nil, nil, .nan])), [[0], [1, 2], [3, 4]])
        XCTAssertEqual(pages(plan(5, ratios: [nil, nil, nil, 2.0])), [[0], [1, 2], [3], [4]])
    }

    func testRightToLeftListsPagesInVisualOrder() {
        let planner = plan(5, direction: .rightToLeft)
        XCTAssertEqual(pages(planner), [[0], [2, 1], [4, 3]])
        XCTAssertEqual(planner.anchorPage(forSlot: 1), 1)
        XCTAssertEqual(planner.slotIndex(forPage: 2), 1)
    }

    func testFinalSpreadCompletesProgressWithoutMovingItsSavedAnchor() throws {
        for direction in [ComicReadingDirection.leftToRight, .rightToLeft] {
            let planner = plan(10, cover: false, direction: direction)
            let prior = try XCTUnwrap(planner.anchorPage(forSlot: 3))
            let final = try XCTUnwrap(planner.anchorPage(forSlot: 4))
            let book = UUID()
            let before = ReadingProgress(bookID: book, pageIndex: prior, pageCount: 10)
            let anchor = try XCTUnwrap(planner.visibleFinalPageAnchor(
                screenPages: planner.slots[4].pages, lastPageFrame: CGRect(x: 240, y: 0, width: 240, height: 320),
                clip: CGRect(x: 0, y: 0, width: 480, height: 320)
            ))
            let finished = ReadingProgress(
                bookID: book, pageIndex: final, pageCount: 10, showsFinalPage: anchor == final
            ).validated(format: .comicArchive, fileSize: 10_000)
            XCTAssertEqual(before.fraction, 0.7)
            XCTAssertEqual(finished.pageIndex, 8)
            XCTAssertEqual(finished.fraction, 1)
        }
    }

    func testReanchoringCompletedSinglePageKeepsFinalSpreadAtOneHundredPercent() throws {
        let planner = plan(10, cover: false)
        let book = UUID()
        let single = ReadingProgress(bookID: book, pageIndex: 9, pageCount: 10)
        let anchor = try XCTUnwrap(planner.anchorPage(forPage: single.pageIndex))
        let reanchored = ReadingProgress(
            bookID: book, pageIndex: anchor, pageCount: 10,
            showsFinalPage: planner.preservesFinalSpreadCompletion(at: anchor, from: single.pageIndex)
        )
        XCTAssertEqual(reanchored.pageIndex, 8)
        XCTAssertEqual(reanchored.fraction, 1)
        XCTAssertFalse(planner.preservesFinalSpreadCompletion(at: anchor, from: nil))
        XCTAssertFalse(planner.preservesFinalSpreadCompletion(at: 6, from: single.pageIndex))
    }

    func testClippedFinalPageCompletesOnlyAfterPanningItIntoView() {
        let planner = plan(10, cover: false)
        let clip = CGRect(x: 0, y: 0, width: 400, height: 300)
        XCTAssertNil(planner.visibleFinalPageAnchor(
            screenPages: [8, 9], lastPageFrame: CGRect(x: 500, y: 0, width: 500, height: 300), clip: clip
        ))
        XCTAssertEqual(planner.visibleFinalPageAnchor(
            screenPages: [8, 9], lastPageFrame: CGRect(x: 250, y: 0, width: 500, height: 300), clip: clip
        ), 8)
    }

    func testWideFinalPageInvalidatesTheOldSpreadReport() {
        let planner = plan(10, ratios: Array(repeating: nil, count: 9) + [1.5], cover: false)
        XCTAssertNil(planner.visibleFinalPageAnchor(
            screenPages: [8, 9], lastPageFrame: CGRect(x: 200, y: 0, width: 200, height: 300),
            clip: CGRect(x: 0, y: 0, width: 400, height: 300)
        ))
    }

    func testVisibleUnpairedFinalPageCompletesInEveryLayout() {
        let clip = CGRect(x: 0, y: 0, width: 400, height: 300)
        let layouts: [(String, ComicSpreadPlanner)] = [
            ("single page", plan(5, spreads: false)),
            ("webtoon", plan(5, direction: .vertical)),
            ("unpaired spread", plan(5, cover: false, direction: .rightToLeft)),
        ]
        for (layout, planner) in layouts {
            XCTAssertEqual(planner.visibleFinalPageAnchor(
                screenPages: [4], lastPageFrame: CGRect(x: 0, y: 200, width: 400, height: 300), clip: clip
            ), 4, layout)
            XCTAssertNil(planner.visibleFinalPageAnchor(
                screenPages: [4], lastPageFrame: CGRect(x: 0, y: 300, width: 400, height: 300), clip: clip
            ), layout)
        }
    }

    func testSlotAndPageMappingRoundTrips() throws {
        let ratios: [Double?] = [0.7, nil, 1.3, 0.7, 0.7, 0.6, nil, 1.8, 0.7]
        for direction in [ComicReadingDirection.leftToRight, .rightToLeft] {
            for cover in [true, false] {
                let planner = plan(ratios.count, ratios: ratios, cover: cover, direction: direction)
                XCTAssertEqual(planner.slots.flatMap(\.pages).sorted(), Array(0..<ratios.count))
                for slot in planner.slots.indices {
                    let anchor = try XCTUnwrap(planner.anchorPage(forSlot: slot))
                    XCTAssertEqual(planner.slotIndex(forPage: anchor), slot)
                    for page in planner.slots[slot].pages {
                        XCTAssertEqual(planner.slotIndex(forPage: page), slot)
                        XCTAssertEqual(planner.anchorPage(forPage: page), anchor)
                    }
                }
            }
        }
    }

    func testOutOfRangeLookupsAndEmptyComics() {
        let planner = plan(3)
        XCTAssertNil(planner.slotIndex(forPage: -1))
        XCTAssertNil(planner.slotIndex(forPage: 3))
        XCTAssertNil(planner.anchorPage(forSlot: 2))
        XCTAssertEqual(plan(0).slots, [])
        XCTAssertEqual(pages(plan(1)), [[0]])
        XCTAssertEqual(pages(plan(2, cover: false)), [[0, 1]])
    }

    func testPlanIsDeterministic() {
        let ratios: [Double?] = [0.7, 1.2, nil, 0.7]
        XCTAssertEqual(plan(4, ratios: ratios), plan(4, ratios: ratios))
    }
}
