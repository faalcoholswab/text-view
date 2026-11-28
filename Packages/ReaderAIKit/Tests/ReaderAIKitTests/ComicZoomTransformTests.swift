import XCTest
@testable import ReaderAIKit

final class ComicZoomTransformTests: XCTestCase {
    private let viewport = AISize(width: 400, height: 800)

    private func assertInside(_ inner: AIRect, _ outer: AIRect, accuracy: Double = 1e-9, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(inner.minX, outer.minX - accuracy, file: file, line: line)
        XCTAssertGreaterThanOrEqual(inner.minY, outer.minY - accuracy, file: file, line: line)
        XCTAssertLessThanOrEqual(inner.maxX, outer.maxX + accuracy, file: file, line: line)
        XCTAssertLessThanOrEqual(inner.maxY, outer.maxY + accuracy, file: file, line: line)
    }

    func testAspectFitCentresContent() {
        let frame = AIRect.aspectFit(AISize(width: 1000, height: 1500), in: AIRect(x: 0, y: 0, width: 400, height: 800))
        XCTAssertEqual(frame, AIRect(x: 0, y: 100, width: 400, height: 600))
    }

    func testPanelFillsPaddedViewportCentredWithAspectKept() {
        let imageFrame = AIRect(x: 0, y: 100, width: 400, height: 600)
        let panel = AIRect(x: 0.25, y: 0.25, width: 0.5, height: 0.25)
        let transform = ComicZoomTransform.focusing(on: panel, imageFrame: imageFrame, viewport: viewport, padding: 20, clampsToImage: false)
        let shown = transform.apply(panel.denormalized(in: imageFrame))
        // Width-limited: 360 / 200 = 1.8.
        XCTAssertEqual(transform.scale, 1.8, accuracy: 1e-9)
        XCTAssertEqual(shown.width, 360, accuracy: 1e-9)
        XCTAssertEqual(shown.midX, 200, accuracy: 1e-9)
        XCTAssertEqual(shown.midY, 400, accuracy: 1e-9)
        XCTAssertEqual(shown.width / shown.height, 200.0 / 150.0, accuracy: 1e-9)
        assertInside(shown, AIRect(x: 20, y: 20, width: 360, height: 760))
    }

    func testEdgePanelKeepsImageCoveringViewportAndPanelVisible() {
        let imageFrame = AIRect(x: 0, y: 100, width: 400, height: 600)
        let panel = AIRect(x: 0, y: 0, width: 0.4, height: 0.3)
        let transform = ComicZoomTransform.focusing(on: panel, imageFrame: imageFrame, viewport: viewport, padding: 12)
        let image = transform.apply(imageFrame)
        let shown = transform.apply(panel.denormalized(in: imageFrame))
        // Zoomed image is wider than the viewport: it must cover it horizontally.
        XCTAssertGreaterThan(image.width, viewport.width)
        XCTAssertLessThanOrEqual(image.minX, 1e-9)
        XCTAssertGreaterThanOrEqual(image.maxX, viewport.width - 1e-9)
        assertInside(shown, AIRect(x: 0, y: 0, width: viewport.width, height: viewport.height))
    }

    func testScaleIsClampedBetweenOneAndMaximum() {
        let imageFrame = AIRect(x: 0, y: 0, width: 400, height: 800)
        let tiny = ComicZoomTransform.focusing(on: AIRect(x: 0.5, y: 0.5, width: 0.01, height: 0.01),
                                               imageFrame: imageFrame, viewport: viewport, maxScale: 3)
        XCTAssertEqual(tiny.scale, 3)
        let whole = ComicZoomTransform.focusing(on: .unit, imageFrame: imageFrame, viewport: viewport)
        XCTAssertEqual(whole.scale, 1)
        XCTAssertEqual(whole.translation, .zero)
        XCTAssertEqual(ComicZoomTransform.focusing(on: .zero, imageFrame: imageFrame, viewport: viewport), .identity)
    }

    func testReframingIntoCropAndBack() throws {
        let crop = AIRect(x: 0.1, y: 0.2, width: 0.8, height: 0.5)
        let panel = AIRect(x: 0.3, y: 0.45, width: 0.4, height: 0.25)
        let reframed = try XCTUnwrap(panel.reframed(into: crop))
        XCTAssertEqual(reframed.x, 0.25, accuracy: 1e-12)
        XCTAssertEqual(reframed.y, 0.5, accuracy: 1e-12)
        XCTAssertEqual(reframed.width, 0.5, accuracy: 1e-12)
        XCTAssertEqual(reframed.height, 0.5, accuracy: 1e-12)
        let back = reframed.denormalized(in: crop)
        XCTAssertEqual(back.x, panel.x, accuracy: 1e-12)
        XCTAssertEqual(back.maxY, panel.maxY, accuracy: 1e-12)
        XCTAssertNil(panel.reframed(into: .zero))
    }

    func testRectSetOperations() {
        let a = AIRect(x: 0, y: 0, width: 2, height: 2)
        let b = AIRect(x: 1, y: 1, width: 2, height: 2)
        XCTAssertEqual(a.intersection(b), AIRect(x: 1, y: 1, width: 1, height: 1))
        XCTAssertEqual(a.iou(b), 1.0 / 7.0, accuracy: 1e-12)
        XCTAssertEqual(a.union(b), AIRect(x: 0, y: 0, width: 3, height: 3))
        XCTAssertEqual(AIRect(x: 1, y: 1, width: 0.5, height: 0.5).containmentRatio(in: a), 1)
        XCTAssertNil(a.intersection(AIRect(x: 2, y: 0, width: 1, height: 1)))
    }
}
