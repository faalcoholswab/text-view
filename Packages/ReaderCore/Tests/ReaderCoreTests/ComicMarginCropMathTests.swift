import XCTest
@testable import ReaderCore

final class ComicMarginCropMathTests: XCTestCase {
    private let accuracy = 1e-9

    private func assertInsets(
        _ actual: ComicCropInsets?, _ expected: ComicCropInsets, accuracy: Double = 1e-9,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let actual else { return XCTFail("nil insets", file: file, line: line) }
        XCTAssertEqual(actual.top, expected.top, accuracy: accuracy, "top", file: file, line: line)
        XCTAssertEqual(actual.left, expected.left, accuracy: accuracy, "left", file: file, line: line)
        XCTAssertEqual(actual.bottom, expected.bottom, accuracy: accuracy, "bottom", file: file, line: line)
        XCTAssertEqual(actual.right, expected.right, accuracy: accuracy, "right", file: file, line: line)
    }

    // MARK: Clamping

    func testClampLimitsEachSideAndKeepsHalfOfThePage() {
        let clamped = ComicMarginCropMath.clamped(ComicCropInsets(top: 0.4, left: -0.1, bottom: 0.3, right: .nan))
        assertInsets(clamped, ComicCropInsets(top: 0.25, left: 0, bottom: 0.25, right: 0))
        XCTAssertGreaterThanOrEqual(clamped.remainingHeight, ComicMarginCropMath.minRemainingFraction)
        let modest = ComicCropInsets(top: 0.05, left: 0.1, bottom: 0.02, right: 0.2)
        XCTAssertEqual(ComicMarginCropMath.clamped(modest), modest)
    }

    func testRectUsesClampedInsets() {
        let rect = ComicMarginCropMath.rect(for: ComicCropInsets(top: 0.1, left: 0.5, bottom: 0.2, right: 0.05))
        XCTAssertEqual(rect.x, 0.25, accuracy: accuracy)
        XCTAssertEqual(rect.y, 0.1, accuracy: accuracy)
        XCTAssertEqual(rect.width, 0.7, accuracy: accuracy)
        XCTAssertEqual(rect.height, 0.7, accuracy: accuracy)
    }

    // MARK: Harmonization

    func testHarmonizedCropWithoutNeighboursIsTheClampedCrop() {
        let own = ComicCropInsets(top: 0.1, left: 0.3, bottom: 0.1, right: 0.1)
        assertInsets(
            ComicMarginCropMath.harmonizedCrop(current: own, previous: nil, next: nil),
            ComicMarginCropMath.clamped(own)
        )
    }

    func testHarmonizedCropUsesTheLeastAggressiveNeighbourScale() {
        let current = ComicCropInsets(top: 0.1, left: 0.2, bottom: 0.1, right: 0.2) // 60% wide, 80% tall
        let previous = ComicCropInsets(top: 0.05, left: 0.1, bottom: 0.05, right: 0.1) // 80% wide, 90% tall
        let next = ComicCropInsets(top: 0.15, left: 0.15, bottom: 0.15, right: 0.15) // 70% wide, 70% tall
        let result = ComicMarginCropMath.harmonizedCrop(current: current, previous: previous, next: next)
        assertInsets(result, ComicCropInsets(top: 0.05, left: 0.1, bottom: 0.05, right: 0.1))
        XCTAssertEqual(result.remainingWidth, 0.8, accuracy: accuracy)
        XCTAssertEqual(result.remainingHeight, 0.9, accuracy: accuracy)
    }

    func testHarmonizedCropShiftsTowardTheSideWithSpareMargin() {
        // Content hugs the left edge; widening to 90% must take everything from the right.
        let current = ComicCropInsets(top: 0, left: 0.02, bottom: 0, right: 0.2)
        let neighbour = ComicCropInsets(top: 0, left: 0.05, bottom: 0, right: 0.05)
        let result = ComicMarginCropMath.harmonizedCrop(current: current, previous: neighbour, next: nil)
        assertInsets(result, ComicCropInsets(top: 0, left: 0, bottom: 0, right: 0.1))
    }

    func testNeighboursAgreeOnScaleAfterHarmonizing() {
        let a = ComicCropInsets(top: 0.1, left: 0.1, bottom: 0.1, right: 0.1)
        let b = ComicCropInsets(top: 0.2, left: 0.2, bottom: 0.2, right: 0.2)
        let left = ComicMarginCropMath.harmonizedCrop(current: a, previous: nil, next: b)
        let right = ComicMarginCropMath.harmonizedCrop(current: b, previous: a, next: nil)
        XCTAssertEqual(left.remainingWidth, right.remainingWidth, accuracy: accuracy)
        XCTAssertEqual(left.remainingHeight, right.remainingHeight, accuracy: accuracy)
        // The harmonized crop never cuts into a page's own content.
        XCTAssertLessThanOrEqual(right.left, b.left + accuracy)
        XCTAssertLessThanOrEqual(right.top, b.top + accuracy)
    }

    func testHarmonizedCropClampsNeighbours() {
        let result = ComicMarginCropMath.harmonizedCrop(
            current: ComicCropInsets(top: 0.1, left: 0.1, bottom: 0.1, right: 0.1),
            previous: ComicCropInsets(top: 0.9, left: 0.9, bottom: 0.9, right: 0.9), next: nil
        )
        assertInsets(result, ComicCropInsets(top: 0.1, left: 0.1, bottom: 0.1, right: 0.1))
    }

    func testUnifiedCropsGiveFacingPagesOneScaleWithinTheirOwnCrops() {
        let left = ComicCropInsets(top: 0.1, left: 0.1, bottom: 0.1, right: 0.1) // 80% × 80%
        let right = ComicCropInsets(top: 0.2, left: 0.05, bottom: 0.2, right: 0.25) // 70% wide, 60% tall
        let unified = ComicMarginCropMath.unifiedCrops([left, right])
        XCTAssertEqual(unified.count, 2)
        assertInsets(unified[0], left)
        assertInsets(unified[1], ComicCropInsets(top: 0.1, left: 0, bottom: 0.1, right: 0.2))
        XCTAssertEqual(unified[0].remainingWidth, unified[1].remainingWidth, accuracy: accuracy)
        XCTAssertEqual(unified[0].remainingHeight, unified[1].remainingHeight, accuracy: accuracy)
        for (result, own) in zip(unified, [left, right]) {
            XCTAssertLessThanOrEqual(result.top, own.top + accuracy)
            XCTAssertLessThanOrEqual(result.left, own.left + accuracy)
            XCTAssertLessThanOrEqual(result.bottom, own.bottom + accuracy)
            XCTAssertLessThanOrEqual(result.right, own.right + accuracy)
        }
        assertInsets(ComicMarginCropMath.unifiedCrops([right]).first, right)
    }

    func testHorizontalOnlyKeepsLeftAndRight() {
        let result = ComicMarginCropMath.horizontalOnly(ComicCropInsets(top: 0.1, left: 0.3, bottom: 0.2, right: 0.05))
        assertInsets(result, ComicCropInsets(top: 0, left: 0.25, bottom: 0, right: 0.05))
    }

    // MARK: Detection

    /// A `width × height` page of `background` with a `content` block covering the given pixel ranges.
    private func page(
        width: Int, height: Int, background: UInt8 = 255, content: UInt8 = 0, rows: Range<Int>, columns: Range<Int>
    ) -> [UInt8] {
        var pixels = [UInt8](repeating: background, count: width * height)
        for y in rows {
            for x in columns { pixels[y * width + x] = content }
        }
        return pixels
    }

    func testDetectsWhiteMargins() {
        let pixels = page(width: 100, height: 200, rows: 21..<181, columns: 11..<91)
        let insets = ComicMarginCropMath.detectInsets(gray: pixels, width: 100, height: 200, aggressive: false)
        assertInsets(insets, ComicCropInsets(top: 0.1, left: 0.1, bottom: 0.09, right: 0.08))
    }

    func testDetectsBlackMargins() {
        let pixels = page(width: 100, height: 100, background: 0, content: 200, rows: 31..<71, columns: 31..<71)
        let insets = ComicMarginCropMath.detectInsets(gray: pixels, width: 100, height: 100, aggressive: false)
        assertInsets(insets, ComicCropInsets(top: 0.3, left: 0.3, bottom: 0.28, right: 0.28))
    }

    func testFullBleedAndBlankPagesAreNotCropped() {
        // Artwork runs off the left half of the page, so the border is not one background tone.
        let full = page(width: 64, height: 64, rows: 0..<64, columns: 0..<32)
        XCTAssertEqual(ComicMarginCropMath.detectInsets(gray: full, width: 64, height: 64, aggressive: true), .zero)
        let blank = [UInt8](repeating: 250, count: 64 * 64)
        XCTAssertEqual(ComicMarginCropMath.detectInsets(gray: blank, width: 64, height: 64, aggressive: false), .zero)
        XCTAssertNil(ComicMarginCropMath.detectInsets(gray: [1, 2, 3], width: 64, height: 64, aggressive: false))
    }

    func testAggressiveModeIgnoresLightNoise() {
        var pixels = page(width: 200, height: 200, rows: 41..<161, columns: 41..<161)
        // A few dust specks and a faint smudge in the top margin.
        for x in [5, 90, 150] { pixels[10 * 200 + x] = 0 }
        for x in 60..<70 { pixels[20 * 200 + x] = 215 }
        let normal = ComicMarginCropMath.detectInsets(gray: pixels, width: 200, height: 200, aggressive: false)
        let aggressive = ComicMarginCropMath.detectInsets(gray: pixels, width: 200, height: 200, aggressive: true)
        XCTAssertEqual(normal?.top ?? 0, 9.0 / 200, accuracy: accuracy)
        XCTAssertEqual(aggressive?.top ?? 0, 0.2, accuracy: accuracy)
    }

    func testTallPageMarginsAreSafeForEveryBand() {
        // An 800 × 30000 strip would be 7 × 256 px in one copy; bands keep 64 columns each.
        func band(_ columns: Range<Int>?, rows: Range<Int> = 0..<32) -> ComicGrayBand {
            let pixels = columns.map { page(width: 64, height: 32, rows: rows, columns: $0) }
                ?? [UInt8](repeating: 255, count: 64 * 32)
            return ComicGrayBand(gray: pixels, width: 64, height: 32)
        }
        let bands = [
            band(nil), band(10..<50, rows: 8..<32), band(nil), band(5..<56), band(20..<30, rows: 0..<20), band(nil),
        ]
        let insets = ComicMarginCropMath.detectBandedInsets(bands: bands, aggressive: false)
        // The widest band (columns 5…55) sets both sides; content runs from row 40 to row 147 of
        // 192. One analysis pixel of margin stays on every side.
        assertInsets(insets, ComicCropInsets(top: 39.0 / 192, left: 4.0 / 64, bottom: 43.0 / 192, right: 7.0 / 64))
        // Vertical reading keeps only the side margins.
        assertInsets(
            insets.map(ComicMarginCropMath.horizontalOnly),
            ComicCropInsets(top: 0, left: 4.0 / 64, bottom: 0, right: 7.0 / 64)
        )

        let fullBleed = ComicGrayBand(gray: page(width: 64, height: 32, rows: 0..<32, columns: 0..<32), width: 64, height: 32)
        XCTAssertEqual(ComicMarginCropMath.detectBandedInsets(bands: bands + [fullBleed], aggressive: false), .zero)
        XCTAssertEqual(ComicMarginCropMath.detectBandedInsets(bands: [band(nil)], aggressive: false), .zero)
        XCTAssertNil(ComicMarginCropMath.detectBandedInsets(bands: [], aggressive: false))
        XCTAssertNil(ComicMarginCropMath.detectBandedInsets(
            bands: [ComicGrayBand(gray: [0], width: 64, height: 32)], aggressive: false
        ))
    }

    func testThinRuleInAnOtherwiseBlankLeadingBandIsKept() {
        // One dark row in a 256-row band: every column holds a single differing pixel, within the
        // column test's noise allowance, but the row test sees it.
        let rule = ComicGrayBand(gray: page(width: 64, height: 256, rows: 100..<101, columns: 10..<54), width: 64, height: 256)
        let art = ComicGrayBand(gray: page(width: 64, height: 256, rows: 0..<256, columns: 5..<56), width: 64, height: 256)
        let insets = ComicMarginCropMath.detectBandedInsets(bands: [rule, art], aggressive: false)
        assertInsets(insets, ComicCropInsets(top: 99.0 / 512, left: 4.0 / 64, bottom: 0, right: 7.0 / 64))
        // The rule alone sets the sides from its own extent.
        assertInsets(
            ComicMarginCropMath.detectBandedInsets(bands: [rule], aggressive: false),
            ComicCropInsets(top: 99.0 / 256, left: 9.0 / 64, bottom: 154.0 / 256, right: 9.0 / 64)
        )
    }

    func testThinVerticalRuleStillCountsWhenNoRowPassesTheNoiseAllowance() {
        let pixels = page(width: 256, height: 64, rows: 10..<55, columns: 20..<21)
        let band = ComicGrayBand(gray: pixels, width: 256, height: 64)
        assertInsets(
            ComicMarginCropMath.detectBandedInsets(bands: [band], aggressive: false),
            ComicCropInsets(top: 9.0 / 64, left: 19.0 / 256, bottom: 8.0 / 64, right: 234.0 / 256)
        )
    }

    func testBandedScanDoesNotRequestAnyMoreProxiesAfterFullBleed() {
        let fullBleed = ComicGrayBand(
            gray: page(width: 256, height: 256, rows: 0..<256, columns: 0..<128), width: 256, height: 256
        )
        var rasterized = 0
        let insets = ComicMarginCropMath.detectBandedInsets(bandCount: 32, aggressive: false) { _ in
            rasterized += 1
            return fullBleed
        }
        XCTAssertEqual(insets, .zero)
        XCTAssertEqual(rasterized, 1)
    }
}
