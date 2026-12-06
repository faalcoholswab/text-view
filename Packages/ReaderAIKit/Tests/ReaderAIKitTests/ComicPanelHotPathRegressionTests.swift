import XCTest
@testable import ReaderAIKit

final class ComicPanelHotPathRegressionTests: XCTestCase {
    private func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> AIRect {
        AIRect(x: x, y: y, width: width, height: height)
    }

    func testMaskComponentsKeepBoundsFillAndScanOrder() {
        let rows = [
            "##....#",
            "##....#",
            "..#....",
            "...###.",
            "...#.#.",
        ]
        let width = 7
        let mask = rows.flatMap { $0.map { $0 == "#" ? UInt8(255) : 0 } }
        let boxes = ComicMaskPanelExtractor.boxes(mask: mask, width: width, height: rows.count, minimumArea: 0)
        XCTAssertEqual(boxes.map(\.rect), [
            rect(0, 0, 2 / 7, 2 / 5), rect(6 / 7, 0, 1 / 7, 2 / 5), rect(2 / 7, 2 / 5, 1 / 7, 1 / 5),
            rect(3 / 7, 3 / 5, 3 / 7, 2 / 5),
        ])
        XCTAssertEqual(boxes.map(\.confidence), [1.0, 1.0, 1.0, 5.0 / 6.0])
    }

    func testMaskThresholdAndShortMaskEdges() {
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: [255, 255], width: 2, height: 2).isEmpty)
        let boxes = ComicMaskPanelExtractor.boxes(mask: [127, 128, 128, 127], width: 2, height: 2, minimumArea: 0)
        XCTAssertEqual(boxes.map(\.rect), [rect(0.5, 0, 0.5, 0.5), rect(0, 0.5, 0.5, 0.5)])
    }

    func testMaskRejectsOverflowingAndNonPositiveDimensions() {
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: [], width: .max, height: 2).isEmpty)
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: [], width: 2, height: .max).isEmpty)
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: [], width: .max, height: .max).isEmpty)
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: [255], width: 0, height: 1).isEmpty)
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: [255], width: -1, height: 1).isEmpty)
    }

    func testGridOrderFollowsRowsThenReadingDirection() {
        let grid = [
            rect(0.52, 0.52, 0.46, 0.46), rect(0.02, 0.02, 0.46, 0.46), rect(0.52, 0.02, 0.46, 0.46),
            rect(0.02, 0.52, 0.46, 0.46),
        ]
        XCTAssertEqual(ComicPanelLayout.ordered(grid, direction: .leftToRight), [grid[1], grid[2], grid[3], grid[0]])
        XCTAssertEqual(ComicPanelLayout.ordered(grid, direction: .rightToLeft), [grid[2], grid[1], grid[0], grid[3]])
    }

    func testColumnsSplitOnlyWhenNoRowSplitExists() {
        let tall = [rect(0.6, 0, 0.35, 1), rect(0.05, 0, 0.35, 0.45), rect(0.05, 0.55, 0.35, 0.45)]
        XCTAssertEqual(ComicPanelLayout.ordered(tall, direction: .leftToRight), [tall[1], tall[2], tall[0]])
        XCTAssertEqual(ComicPanelLayout.ordered(tall, direction: .rightToLeft), [tall[0], tall[1], tall[2]])
    }
}
