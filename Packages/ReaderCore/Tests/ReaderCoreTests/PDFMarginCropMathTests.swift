import Foundation
import XCTest
import ReaderCore
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class PDFMarginCropMathTests: XCTestCase {
    private let box = CGRect(x: 0, y: 0, width: 256, height: 256)

    private func page(_ ink: CGRect) -> PDFMarginCropMath.Page {
        PDFMarginCropMath.Page(box: box, rotation: 0, rasterInk: ink)
    }

    private var book: [PDFMarginCropMath.Page?] {
        [
            page(CGRect(x: 0.25, y: 0.125, width: 0.5, height: 0.75)),
            page(CGRect(x: 0.125, y: 0.25, width: 0.75, height: 0.5)),
            page(CGRect(x: 0.375, y: 0.25, width: 0.5, height: 0.5)),
            page(.null)
        ]
    }

    func testUniformUsesOneCropThatKeepsEveryPagesInk() {
        let crops = PDFMarginCropMath.crops(for: .uniform, pages: book).mapValues(\.bounds)
        let expected = CGRect(x: 32, y: 32, width: 192, height: 192)
        XCTAssertEqual(crops, [0: expected, 1: expected, 2: expected, 3: expected])
    }

    func testModeSwitchResumesAfterUnmeasurablePageWithoutRepeatingMeasurements() throws {
        let sample: [PDFMarginCropMath.Page?] = [nil, book[1], book[2]]
        let source = PDFMarginCropMath.MeasurementSource(beforeOpen: "A", afterOpen: "A", pageCount: sample.count)
        let scan = try XCTUnwrap(source.measurements(for: "A", pageCount: sample.count))
        var requests: [Int] = []
        func measure(_ i: Int) -> PDFMarginCropMath.Page? {
            requests.append(i)
            return sample[i]
        }
        XCTAssertNil(scan.advance(measuring: measure))
        XCTAssertNil(scan.advance(measuring: measure))
        XCTAssertThrowsError(try scan.advance { _ in throw CancellationError() })
        XCTAssertNil(source.measurements(for: "B", pageCount: sample.count))
        XCTAssertNil(source.measurements(for: nil, pageCount: sample.count))
        XCTAssertNil(source.measurements(for: "A", pageCount: sample.count + 1))
        let resumed = try XCTUnwrap(source.measurements(for: "A", pageCount: sample.count))
        let ready = try XCTUnwrap(resumed.advance(measuring: measure))
        XCTAssertEqual(PDFMarginCropMath.crops(for: .uniform, pages: ready), [:])
        let reused = try XCTUnwrap(scan.advance(measuring: measure))
        XCTAssertEqual(PDFMarginCropMath.crops(for: .oddEven, pages: reused).mapValues(\.bounds),
                       [1: CGRect(x: 32, y: 64, width: 192, height: 128)])
        XCTAssertEqual(requests, [0, 1, 2])
    }

    func testUnidentifiedOrReplacedFileAtOpenCannotSupplyMeasurements() {
        typealias Source = PDFMarginCropMath.MeasurementSource<String>
        let unidentified = Source(beforeOpen: nil, afterOpen: nil, pageCount: 1)
        XCTAssertNil(unidentified.measurements(for: nil, pageCount: 1))
        let replaced = Source(beforeOpen: "A", afterOpen: "B", pageCount: 1)
        XCTAssertNil(replaced.measurements(for: "A", pageCount: 1))
        XCTAssertNil(replaced.measurements(for: "B", pageCount: 1))
    }

    func testOddAndEvenUseSeparateCropsStartingWithPageOne() {
        let crops = PDFMarginCropMath.crops(for: .oddEven, pages: book).mapValues(\.bounds)
        let odd = CGRect(x: 64, y: 32, width: 160, height: 192)
        let even = CGRect(x: 32, y: 64, width: 192, height: 128)
        XCTAssertEqual(crops, [0: odd, 1: even, 2: odd, 3: even])
    }

    func testPerPageUsesOnlyItsOwnInkAndLeavesBlankPagesAlone() {
        let crops = PDFMarginCropMath.crops(for: .perPage, pages: book).mapValues(\.bounds)
        XCTAssertEqual(crops, [
            0: CGRect(x: 64, y: 32, width: 128, height: 192),
            1: CGRect(x: 32, y: 64, width: 192, height: 128),
            2: CGRect(x: 96, y: 64, width: 128, height: 128)
        ])
    }

    func testSharedCropUsesDisplayedOrientationAndKeepsOriginalBoxOrigin() {
        let rotatedBox = CGRect(x: 32, y: 64, width: 256, height: 128)
        let rotated = PDFMarginCropMath.Page(
            box: rotatedBox, rotation: 90, rasterInk: CGRect(x: 0.25, y: 0.125, width: 0.5, height: 0.5)
        )
        let upright = PDFMarginCropMath.Page(
            box: CGRect(x: 0, y: 0, width: 128, height: 256), rotation: 0,
            rasterInk: CGRect(x: 0.25, y: 0.375, width: 0.5, height: 0.5)
        )
        let crops = PDFMarginCropMath.crops(for: .uniform, pages: [rotated, upright])
        XCTAssertEqual(crops[0]?.original, rotatedBox)
        XCTAssertEqual(crops[0]?.bounds, CGRect(x: 64, y: 80, width: 160, height: 80))
        XCTAssertEqual(crops[1]?.bounds, CGRect(x: 16, y: 64, width: 80, height: 160))
    }

    func testCropPreservesSelectableTextAndLinkHitAreasOutsideInk() {
        let measured = PDFMarginCropMath.Page(
            box: box, rotation: 0, rasterInk: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
            protectedBounds: CGRect(x: -16, y: 32, width: 64, height: 32)
        )
        let crops = PDFMarginCropMath.crops(for: .perPage, pages: [measured])
        XCTAssertEqual(crops[0]?.bounds, CGRect(x: 0, y: 32, width: 192, height: 160))
    }

    func testDisabledAndUnmeasurableOrFullBleedGroupsDoNotCrop() {
        XCTAssertTrue(PDFMarginCropMath.crops(for: .off, pages: book).isEmpty)
        XCTAssertTrue(PDFMarginCropMath.crops(for: .uniform, pages: [book[0], nil]).isEmpty)
        XCTAssertTrue(PDFMarginCropMath.crops(
            for: .uniform, pages: [book[0], page(CGRect(x: 0, y: 0, width: 1, height: 1))]
        ).isEmpty)
        XCTAssertTrue(PDFMarginCropMath.crops(for: .uniform, pages: [page(.null)]).isEmpty)
    }

    func testTinyCropThatCollapsesInPageCoordinatesKeepsOriginalBox() {
        let ink = CGRect(x: 0.125, y: 0.25, width: 0.25, height: 0.5)
        let measured = PDFMarginCropMath.Page(
            box: CGRect(x: 1, y: 0, width: CGFloat(1).ulp, height: 256), rotation: 0, rasterInk: ink
        )
        XCTAssertTrue(PDFMarginCropMath.crops(for: .perPage, pages: [measured]).isEmpty)
        XCTAssertTrue(PDFMarginCropMath.crops(for: .uniform, pages: [page(ink), measured]).isEmpty)
        XCTAssertEqual(
            PDFMarginCropMath.crops(for: .oddEven, pages: [page(ink), page(ink), measured]).mapValues(\.bounds),
            [1: CGRect(x: 32, y: 64, width: 64, height: 128)]
        )
    }

    func testInvalidPageGeometryPreventsSharedCrops() {
        let ink = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cases = [
            PDFMarginCropMath.Page(box: .zero, rotation: 0, rasterInk: ink),
            PDFMarginCropMath.Page(box: CGRect(x: CGFloat.nan, y: 0, width: 256, height: 256), rotation: 0, rasterInk: ink),
            PDFMarginCropMath.Page(box: CGRect(x: 0, y: 0, width: 256, height: CGFloat.infinity), rotation: 0, rasterInk: ink),
            PDFMarginCropMath.Page(box: box, rotation: .min, rasterInk: ink)
        ]
        for measured in cases {
            XCTAssertTrue(PDFMarginCropMath.crops(for: .uniform, pages: [book[0], measured]).isEmpty)
        }
    }

    func testInkDetectionKeepsColoredMarksAndConvertsTopDownRowsToPDFCoordinates() {
        var pixels = [UInt8](repeating: 255, count: 16 * 16 * 4)
        pixels[(2 * 16 + 6) * 4 + 3] = 0
        XCTAssertTrue(pixels.withUnsafeBufferPointer {
            PDFMarginCropMath.inkBounds(inRGBX: $0, width: 16, height: 16)
        }.isNull)
        pixels[(3 * 16 + 5) * 4 + 2] = 0
        let ink = pixels.withUnsafeBufferPointer {
            PDFMarginCropMath.inkBounds(inRGBX: $0, width: 16, height: 16)
        }
        XCTAssertEqual(ink, CGRect(x: 3.0 / 16, y: 10.0 / 16, width: 5.0 / 16, height: 5.0 / 16))
    }

    func testEveryCropModeKeepsAPaleMarkOutsideTheMainContent() throws {
        var pixels = [UInt8](repeating: 255, count: 32 * 32 * 4)
        pixels[(16 * 32 + 16) * 4] = 0
        pixels[(8 * 32 + 3) * 4 + 2] = 254
        let ink = pixels.withUnsafeBufferPointer {
            PDFMarginCropMath.inkBounds(inRGBX: $0, width: 32, height: 32)
        }
        let pages = [page(ink), book[1], book[2]]
        // The pale pixel at column 3, row 8 occupies 8 × 8 PDF points at (24, 184).
        let mark = CGRect(x: 24, y: 184, width: 8, height: 8)
        for mode in [ViewerSettings.PDF.MarginCropMode.uniform, .oddEven, .perPage] {
            let crop = try XCTUnwrap(PDFMarginCropMath.crops(for: mode, pages: pages)[0])
            XCTAssertTrue(crop.bounds.contains(mark), "\(mode) clipped the pale mark")
        }
    }

    func testLegacyPDFSettingsKeepLayoutAndDefaultToUncropped() throws {
        let legacy = Data(#"{"pdf":{"displayMode":"twoUp","fitMode":"fitPage","showsThumbnails":false}}"#.utf8)
        let decoded = try JSONDecoder().decode(ViewerSettings.self, from: legacy)
        XCTAssertEqual(decoded.pdf.displayMode, .twoUp)
        XCTAssertEqual(decoded.pdf.fitMode, .fitPage)
        XCTAssertFalse(decoded.pdf.showsThumbnails)
        XCTAssertEqual(decoded.pdf.marginCropMode, .off)

        var updated = decoded
        updated.pdf.marginCropMode = .oddEven
        let encoded = try JSONEncoder().encode(updated)
        XCTAssertEqual(try JSONDecoder().decode(ViewerSettings.self, from: encoded).pdf, updated.pdf)
    }
}
