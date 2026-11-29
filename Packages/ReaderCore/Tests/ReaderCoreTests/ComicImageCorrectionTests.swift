import Foundation
import XCTest
import ReaderCore

final class ComicImageCorrectionTests: XCTestCase {
    func testLegacyComicSettingsKeepTheirValuesAndLeaveCorrectionOff() throws {
        let data = Data(#"{"comic":{"readingDirection":"rightToLeft","pageFit":"fitWidth","spreadMode":"twoPage","coverPageAlone":false,"widePageAlone":false,"marginCropMode":"aggressive","matchAdjacentCropScale":false}}"#.utf8)
        let settings = try JSONDecoder().decode(ViewerSettings.self, from: data)
        XCTAssertEqual(settings.comic, .init(
            readingDirection: .rightToLeft, fitMode: .fitWidth, spreadMode: .twoPage, coverPageAlone: false,
            widePageAlone: false, marginCropMode: .aggressive, matchAdjacentCropScale: false, imageCorrection: .off
        ))
        XCTAssertNil(settings.comic.imageCorrection.tone)
    }

    func testEachCorrectionPresetSurvivesSavingAndLoading() throws {
        for preset in ComicImageCorrectionPreset.allCases {
            let settings = ViewerSettings(comic: .init(imageCorrection: preset))
            let saved = try JSONEncoder().encode(settings)
            XCTAssertEqual(try JSONDecoder().decode(ViewerSettings.self, from: saved).comic.imageCorrection, preset)
        }
    }

    func testUnrecognizedOrMalformedCorrectionDoesNotResetOtherComicSettings() throws {
        for raw in [#""futurePreset""#, "17"] {
            let data = Data(#"{"comic":{"imageCorrection":\#(raw),"readingDirection":"vertical"}}"#.utf8)
            let comic = try JSONDecoder().decode(ViewerSettings.self, from: data).comic
            XCTAssertEqual(comic.imageCorrection, .off)
            XCTAssertEqual(comic.readingDirection, .vertical)
        }
    }

    func testFadedPaperWhitensYellowCastAndRestoresContrastWithoutRemovingColor() throws {
        let tone = try XCTUnwrap(ComicImageCorrectionPreset.fadedPaper.tone)
        XCTAssertEqual(tone.correctedRGB(SIMD3(0.96, 0.89, 0.80)), SIMD3(repeating: 1))
        XCTAssertLessThan(tone.correctedRGB(SIMD3(repeating: 0.18)).x, 0.18)
        let blueInk = tone.correctedRGB(SIMD3(0.2, 0.4, 0.7))
        XCTAssertGreaterThan(blueInk.z, blueInk.y)
        XCTAssertGreaterThan(blueInk.y, blueInk.x)
    }

    func testManuscriptPresetRendersGrayscaleWithCrispBlacksAndRetainsMidtones() throws {
        let tone = try XCTUnwrap(ComicImageCorrectionPreset.blackAndWhiteManuscript.tone)
        XCTAssertEqual(tone.correctedRGB(SIMD3(0.21, 0.17, 0.25)), .zero)
        let midtone = tone.correctedRGB(SIMD3(0.46, 0.55, 0.65))
        XCTAssertEqual(midtone.x, midtone.y)
        XCTAssertEqual(midtone.y, midtone.z)
        XCTAssertGreaterThan(midtone.x, 0)
        XCTAssertLessThan(midtone.x, 1)
    }

    func testSuccessfulCorrectionRetainsUnmodifiedPixelsForPanelDetection() {
        let original: [UInt8] = [248, 227, 209]
        let white: [UInt8] = [255, 255, 255]
        let rendered = ComicImageCorrectionPreset.fadedPaper.render(original) { _, _ in white }
        XCTAssertEqual(rendered.display, white)
        XCTAssertEqual(rendered.separateOriginal, original)
        XCTAssertFalse(rendered.isFallback)
    }

    func testFailedCorrectionDisplaysOriginalWithoutSatisfyingPreset() {
        let original: [UInt8] = [248, 227, 209]
        let rendered = ComicImageCorrectionPreset.blackAndWhiteManuscript.render(original) { _, _ in nil }
        XCTAssertEqual(rendered.display, original)
        XCTAssertTrue(rendered.isFallback)
    }

    func testPowerPolicySuspendsCorrectionInLowPowerOrAtSeriousHeat() {
        for preset in [ComicImageCorrectionPreset.fadedPaper, .blackAndWhiteManuscript] {
            XCTAssertEqual(preset.effective(under: .init(thermal: .fair)), preset)
            XCTAssertEqual(preset.effective(under: .init(lowPowerMode: true)), .off)
            XCTAssertEqual(preset.effective(under: .init(thermal: .serious)), .off)
            XCTAssertEqual(preset.effective(under: .init(thermal: .critical)), .off)
        }
    }
}
