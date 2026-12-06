import XCTest
@testable import ReaderAIKit

final class ComicPanelLayoutTests: XCTestCase {
    private func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> AIRect {
        AIRect(x: x, y: y, width: width, height: height)
    }

    private lazy var topLeft = rect(0.02, 0.02, 0.47, 0.47)
    private lazy var topRight = rect(0.51, 0.02, 0.47, 0.47)
    private lazy var bottomLeft = rect(0.02, 0.51, 0.47, 0.47)
    private lazy var bottomRight = rect(0.51, 0.51, 0.47, 0.47)

    func testGridReadsRowsThenReadingDirection() {
        let shuffled = [bottomRight, topLeft, bottomLeft, topRight]
        XCTAssertEqual(ComicPanelLayout.ordered(shuffled, direction: .leftToRight),
                       [topLeft, topRight, bottomLeft, bottomRight])
        XCTAssertEqual(ComicPanelLayout.ordered(shuffled, direction: .rightToLeft),
                       [topRight, topLeft, bottomRight, bottomLeft])
    }

    func testTallPanelBesideStackReadsBeforeOrAfterTheWholeStack() {
        let tallRight = rect(0.52, 0.02, 0.46, 0.96)
        let stackTop = rect(0.02, 0.02, 0.48, 0.47)
        let stackBottom = rect(0.02, 0.51, 0.48, 0.47)
        XCTAssertEqual(ComicPanelLayout.ordered([stackBottom, tallRight, stackTop], direction: .rightToLeft),
                       [tallRight, stackTop, stackBottom])
        let rightTop = rect(0.52, 0.02, 0.46, 0.47)
        let rightBottom = rect(0.52, 0.51, 0.46, 0.47)
        let tallLeft = rect(0.02, 0.02, 0.48, 0.96)
        XCTAssertEqual(ComicPanelLayout.ordered([tallLeft, rightBottom, rightTop], direction: .rightToLeft),
                       [rightTop, rightBottom, tallLeft])
        XCTAssertEqual(ComicPanelLayout.ordered([tallLeft, rightBottom, rightTop], direction: .leftToRight),
                       [tallLeft, rightTop, rightBottom])
    }

    func testSlightlySkewedRowsStillSplitWithinTolerance() {
        let a = rect(0.02, 0.02, 0.46, 0.50)
        let b = rect(0.52, 0.03, 0.46, 0.50)
        let c = rect(0.02, 0.50, 0.46, 0.48)
        let d = rect(0.52, 0.51, 0.46, 0.47)
        XCTAssertEqual(ComicPanelLayout.ordered([d, c, b, a], direction: .leftToRight), [a, b, c, d])
        XCTAssertEqual(ComicPanelLayout.ordered([d, c, b, a], direction: .rightToLeft), [b, a, d, c])
    }

    func testOverlappingPanelsWithoutGutterFallBackToRowBanding() {
        let a = rect(0.0, 0.0, 0.6, 0.6)
        let b = rect(0.4, 0.05, 0.6, 0.6)
        let c = rect(0.2, 0.45, 0.6, 0.55)
        XCTAssertEqual(ComicPanelLayout.ordered([c, b, a], direction: .leftToRight), [a, b, c])
        XCTAssertEqual(ComicPanelLayout.ordered([c, b, a], direction: .rightToLeft), [b, a, c])
    }

    func testDeduplicationDropsDuplicatesNestedBoxesPageFrameAndNoise() {
        let candidates = [
            ComicPanelCandidate(rect: topLeft, confidence: 0.9),
            ComicPanelCandidate(rect: rect(0.03, 0.025, 0.46, 0.46), confidence: 0.7),
            ComicPanelCandidate(rect: rect(0.55, 0.05, 0.15, 0.1), confidence: 0.95),
            ComicPanelCandidate(rect: topRight, confidence: 0.8),
            ComicPanelCandidate(rect: rect(0, 0, 1, 1), confidence: 1),
            ComicPanelCandidate(rect: rect(0.5, 0.5, 0.02, 0.02), confidence: 1),
        ]
        let kept = ComicPanelLayout.deduplicated(candidates)
        XCTAssertEqual(Set(kept), [topLeft, topRight])
    }

    func testGroupingFrameAroundPanelsIsDroppedButPanelWithSmallCaptionKept() {
        let tier = rect(0.02, 0.02, 0.96, 0.47)
        let grouped = ComicPanelLayout.deduplicated([
            ComicPanelCandidate(rect: tier, confidence: 1),
            ComicPanelCandidate(rect: topLeft, confidence: 0.6),
            ComicPanelCandidate(rect: topRight, confidence: 0.6),
            ComicPanelCandidate(rect: bottomLeft, confidence: 0.6),
        ])
        XCTAssertEqual(Set(grouped), [topLeft, topRight, bottomLeft])
        let panel = rect(0.1, 0.1, 0.6, 0.6)
        let kept = ComicPanelLayout.deduplicated([
            ComicPanelCandidate(rect: panel, confidence: 0.5),
            ComicPanelCandidate(rect: rect(0.15, 0.15, 0.12, 0.1), confidence: 0.9),
            ComicPanelCandidate(rect: rect(0.5, 0.5, 0.12, 0.1), confidence: 0.9),
        ])
        XCTAssertEqual(kept, [panel])
    }

    func testCandidatesAreClampedToThePage() {
        let kept = ComicPanelLayout.deduplicated([
            ComicPanelCandidate(rect: rect(-0.125, 0.5, 0.625, 0.625)),
            ComicPanelCandidate(rect: rect(0.75, 0.875, -0.25, -0.125)),
            ComicPanelCandidate(rect: rect(.nan, 0, 1, 1)),
            ComicPanelCandidate(rect: rect(2, 2, 1, 1)),
        ])
        XCTAssertEqual(Set(kept), [rect(0, 0.5, 0.5, 0.5), rect(0.5, 0.75, 0.25, 0.125)])
        for panel in kept {
            XCTAssertGreaterThanOrEqual(panel.minX, 0)
            XCTAssertLessThanOrEqual(panel.maxY, 1 + 1e-12)
        }
    }

    func testPanelsCombinesCleanupAndOrder() {
        let candidates = [bottomRight, topLeft, topLeft, bottomLeft, topRight].map { ComicPanelCandidate(rect: $0) }
        XCTAssertEqual(ComicPanelLayout.panels(from: candidates, direction: .rightToLeft),
                       [topRight, topLeft, bottomRight, bottomLeft])
    }

    func testPanelSteppingTurnsPagesAtTheEnds() {
        XCTAssertEqual(ComicPanelStep.step(from: nil, count: 3, forward: true), .panel(0))
        XCTAssertEqual(ComicPanelStep.step(from: nil, count: 3, forward: false), .leavePage(forward: false))
        XCTAssertEqual(ComicPanelStep.step(from: 0, count: 3, forward: true), .panel(1))
        XCTAssertEqual(ComicPanelStep.step(from: 2, count: 3, forward: true), .leavePage(forward: true))
        XCTAssertEqual(ComicPanelStep.step(from: 0, count: 3, forward: false), .leavePage(forward: false))
        XCTAssertEqual(ComicPanelStep.step(from: 1, count: 3, forward: false), .panel(0))
        XCTAssertEqual(ComicPanelStep.step(from: 0, count: 0, forward: true), .leavePage(forward: true))
        XCTAssertEqual(ComicPanelStep.entryPanel(count: 4, forward: true), 0)
        XCTAssertEqual(ComicPanelStep.entryPanel(count: 4, forward: false), 3)
        XCTAssertNil(ComicPanelStep.entryPanel(count: 0, forward: true))
    }

    func testMaskExtractorFindsSeparatedRegions() {
        let width = 10
        var mask = [UInt8](repeating: 0, count: 100)
        for y in 0..<4 { for x in 0..<4 { mask[y * width + x] = 255 } }
        for y in 5..<10 { for x in 6..<10 { mask[y * width + x] = 200 } }
        mask[9 * width] = 255
        let boxes = ComicMaskPanelExtractor.boxes(mask: mask, width: width, height: 10, minimumArea: 0.05)
        XCTAssertEqual(Set(boxes.map(\.rect)), [rect(0, 0, 0.4, 0.4), rect(0.6, 0.5, 0.4, 0.5)])
        XCTAssertTrue(boxes.allSatisfy { $0.confidence == 1 })
        XCTAssertTrue(ComicMaskPanelExtractor.boxes(mask: mask, width: width, height: 11).isEmpty)
    }
}
