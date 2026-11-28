import Foundation
import XCTest
@testable import ReaderCore

final class ViewerSettingsPhase1Tests: XCTestCase {
    private let decoder = JSONDecoder()

    func testSettingsWithoutPhaseOneKeysDecodeToTheNewDefaults() throws {
        let legacy = Data("""
            {"theme":"dark","readingMode":"paged","text":{"fontSize":20},
             "comic":{"readingDirection":"rightToLeft","fitMode":"fitWidth"},"reader":{}}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: legacy)
        XCTAssertEqual(decoded.text.writingDirection, .horizontal)
        XCTAssertEqual(decoded.comic.readingDirection, .rightToLeft)
        XCTAssertEqual(decoded.comic.fitMode, .fitWidth)
        XCTAssertEqual(decoded.comic.spreadMode, .automatic)
        XCTAssertTrue(decoded.comic.coverPageAlone)
        XCTAssertTrue(decoded.comic.widePageAlone)
        XCTAssertEqual(decoded.comic.marginCropMode, .off)
        XCTAssertTrue(decoded.comic.matchAdjacentCropScale)
        XCTAssertEqual(decoded.pdf, ViewerSettings.PDF())
        XCTAssertEqual(decoded.pdf.displayMode, .singleContinuous)
        XCTAssertEqual(decoded.pdf.fitMode, .fitWidth)
        XCTAssertTrue(decoded.pdf.showsThumbnails)
    }

    func testPhaseOneKeysRoundTrip() throws {
        var settings = ViewerSettings()
        settings.text.writingDirection = .vertical
        settings.comic = .init(
            readingDirection: .rightToLeft, fitMode: .fitScreen, spreadMode: .twoPage, coverPageAlone: false,
            widePageAlone: false, marginCropMode: .aggressive, matchAdjacentCropScale: false
        )
        settings.pdf = .init(displayMode: .twoUp, fitMode: .fitPage, showsThumbnails: false)
        let decoded = try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }

    func testUnknownOrMistypedPhaseOneValuesFallBackToDefaults() throws {
        let data = Data("""
            {"text":{"writingDirection":"diagonal"},
             "comic":{"spreadMode":3,"coverPageAlone":"yes","marginCropMode":"max"},
             "pdf":{"displayMode":"book","fitMode":true,"showsThumbnails":"no"},"reader":{}}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: data)
        XCTAssertEqual(decoded.text.writingDirection, .horizontal)
        XCTAssertEqual(decoded.comic, ViewerSettings.Comic())
        XCTAssertEqual(decoded.pdf, ViewerSettings.PDF())
    }

    func testPresetsLeaveTheWritingDirectionAlone() {
        var settings = ViewerSettings()
        settings.text.writingDirection = .vertical
        let applied = ReadingPreset.builtIns[0].applied(to: settings)
        XCTAssertEqual(applied.text.writingDirection, .vertical)
        XCTAssertEqual(settings.text.withDefaultTypography().writingDirection, .vertical)
    }

    func testVerticalWritingTurnsPagesRightToLeft() {
        XCTAssertTrue(ViewerSettings.Text.WritingDirection.vertical.turnsPagesRightToLeft)
        XCTAssertFalse(ViewerSettings.Text.WritingDirection.horizontal.turnsPagesRightToLeft)
    }

    func testSpreadModeDecidesFromTheViewShapeAndDirection() {
        XCTAssertFalse(ComicSpreadMode.single.showsSpreads(viewWidth: 1000, viewHeight: 500, direction: .leftToRight))
        XCTAssertTrue(ComicSpreadMode.twoPage.showsSpreads(viewWidth: 400, viewHeight: 800, direction: .rightToLeft))
        XCTAssertTrue(ComicSpreadMode.automatic.showsSpreads(viewWidth: 900, viewHeight: 600, direction: .leftToRight))
        XCTAssertFalse(ComicSpreadMode.automatic.showsSpreads(viewWidth: 600, viewHeight: 900, direction: .leftToRight))
        XCTAssertFalse(ComicSpreadMode.automatic.showsSpreads(viewWidth: 900, viewHeight: 0, direction: .leftToRight))
        XCTAssertFalse(ComicSpreadMode.twoPage.showsSpreads(viewWidth: 900, viewHeight: 600, direction: .vertical))
    }

    func testPDFDisplayModeFlags() {
        XCTAssertTrue(ViewerSettings.PDF.DisplayMode.singleContinuous.isContinuous)
        XCTAssertFalse(ViewerSettings.PDF.DisplayMode.singlePage.isContinuous)
        XCTAssertTrue(ViewerSettings.PDF.DisplayMode.twoUp.isTwoUp)
        XCTAssertTrue(ViewerSettings.PDF.DisplayMode.twoUpContinuous.isTwoUp)
        XCTAssertFalse(ViewerSettings.PDF.DisplayMode.singlePage.isTwoUp)
    }

    func testComicArchiveExtensionsCoverRARAnd7zWithoutChangingTheRawValue() {
        XCTAssertEqual(BookFormat.comicArchive.rawValue, "comicArchive")
        XCTAssertEqual(BookFormat.comicArchive.fileExtensions, ["cbz", "zip", "cbr", "rar", "cb7", "7z"])
        for suffix in ["cbr", "RAR", ".cb7", "7z", "CBZ"] {
            XCTAssertEqual(BookFormat(fileExtension: suffix), .comicArchive, suffix)
        }
    }
}
