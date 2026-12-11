import Foundation
import ReaderCore
import XCTest

final class ReaderComfortAndTapZoneTests: XCTestCase {
    func testLegacySettingsKeepTheirAppearanceAndGetSafeDefaults() throws {
        let json = #"{"theme":"sepia","text":{"fontSize":24},"reader":{"tapZoneLayout":"topBottom"}}"#
        let settings = try JSONDecoder().decode(ViewerSettings.self, from: Data(json.utf8))

        XCTAssertEqual(settings.theme, .sepia)
        XCTAssertEqual(settings.text.fontSize, 24)
        XCTAssertEqual(settings.reader.tapZoneLayout, .topBottom)
        XCTAssertEqual(settings.comfort.warmthIntensity, 0)
        XCTAssertEqual(settings.comfort.extraDimOpacity, 0)
        XCTAssertTrue(settings.comfort.edgeBrightnessSwipeEnabled)
        XCTAssertTrue(settings.comfort.pinchFontSizeEnabled)
        XCTAssertTrue(settings.comfort.hapticsEnabled)
        XCTAssertFalse(settings.comfort.doubleTapForPrevious)
        XCTAssertFalse(settings.comfort.showsCornerBookmark)
        XCTAssertTrue(settings.comfort.showsJumpReturn)
        XCTAssertFalse(settings.epubPreferences.respectPublisherStyle)
        XCTAssertEqual(settings.epubPreferences.darkModeImageMode, .original)
        XCTAssertTrue(settings.epubPreferences.footnotePopupEnabled)
        XCTAssertEqual(settings.textCleanup.blankLineMode, .original)
        XCTAssertFalse(settings.textCleanup.trimTrailingWhitespace)
        XCTAssertFalse(settings.textCleanup.spaceAroundDialogue)
        XCTAssertTrue(settings.textCleanup.replacementRules.isEmpty)
    }

    func testSettingsSavedWithRetiredTextStylingTogglesStillOpen() throws {
        let cleanup = #"{"blankLineMode":"collapseExcess","spaceAroundDialogue":true,"#
            + #""highlightDialogue":true,"bionicReadingEnabled":true}"#
        let expected = ViewerSettings.TextCleanup(blankLineMode: .collapseExcess, spaceAroundDialogue: true)
        let decoder = JSONDecoder()
        let settings = try decoder.decode(
            ViewerSettings.self, from: Data(#"{"theme":"sepia","textCleanup":\#(cleanup)}"#.utf8)
        )
        XCTAssertEqual(settings.theme, .sepia)
        XCTAssertEqual(settings.textCleanup, expected)
        let layer = try decoder.decode(ViewerSettingsOverride.self, from: Data(#"{"textCleanup":\#(cleanup)}"#.utf8))
        XCTAssertEqual(layer.applied(to: ViewerSettings()).textCleanup, expected)
    }

    func testMalformedFieldsDoNotDiscardValidSiblings() throws {
        let json = """
            {"comfort":{"warmthIntensity":"NaN","extraDimOpacity":0.45,"hapticsEnabled":null,"pinchFontSizeEnabled":false,
                        "showsCornerBookmark":"true","showsJumpReturn":null},
             "epubPreferences":{"darkModeImageMode":"future","respectPublisherStyle":true,"footnotePopupEnabled":[]},
             "textCleanup":{"blankLineMode":3,"bionicReadingEnabled":true,"highlightDialogue":false,
              "replacementRules":[{"id":"invalid","pattern":"a+","replacement":false,"caseSensitive":null}]}}
            """
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf", negativeInfinity: "-Inf", nan: "NaN"
        )
        let settings = try decoder.decode(ViewerSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.comfort.warmthIntensity, 0)
        XCTAssertEqual(settings.comfort.extraDimOpacity, 0.45)
        XCTAssertTrue(settings.comfort.hapticsEnabled)
        XCTAssertFalse(settings.comfort.pinchFontSizeEnabled)
        XCTAssertFalse(settings.comfort.showsCornerBookmark)
        XCTAssertTrue(settings.comfort.showsJumpReturn)
        XCTAssertTrue(settings.epubPreferences.respectPublisherStyle)
        XCTAssertEqual(settings.epubPreferences.darkModeImageMode, .original)
        XCTAssertTrue(settings.epubPreferences.footnotePopupEnabled)
        XCTAssertEqual(settings.textCleanup.blankLineMode, .original)
        let rule = try XCTUnwrap(settings.textCleanup.replacementRules.first)
        XCTAssertEqual(rule.pattern, "a+")
        XCTAssertEqual(rule.replacement, "")
        XCTAssertFalse(rule.isRegex)
        XCTAssertTrue(rule.caseSensitive)
        XCTAssertTrue(rule.isEnabled)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    func testInvalidSectionsLeaveDefaultsAndKeepUnrelatedSettings() throws {
        let json = #"{"theme":"dark","comfort":[],"epubPreferences":false,"textCleanup":null}"#
        let settings = try JSONDecoder().decode(ViewerSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings, ViewerSettings(theme: .dark))
    }

    func testReaderOverlayChoicesSurviveSavingAndReopeningSettings() throws {
        let json = #"{"comfort":{"showsCornerBookmark":true,"showsJumpReturn":false}}"#
        let decoder = JSONDecoder()
        let original = try decoder.decode(ViewerSettings.self, from: Data(json.utf8))
        let reopened = try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(original))
        XCTAssertTrue(reopened.comfort.showsCornerBookmark)
        XCTAssertFalse(reopened.comfort.showsJumpReturn)
    }

    func testComfortClampsBothBoundsAndResetsNonFiniteValues() {
        var comfort = ViewerSettings.Comfort(warmthIntensity: 9, extraDimOpacity: -1)
        XCTAssertEqual(comfort.warmthIntensity, 0.6)
        XCTAssertEqual(comfort.extraDimOpacity, 0)
        comfort.warmthIntensity = -1
        comfort.extraDimOpacity = 9
        XCTAssertEqual(comfort.warmthIntensity, 0)
        XCTAssertEqual(comfort.extraDimOpacity, 0.7)
        for value in [Double.nan, .infinity, -.infinity] {
            comfort = .init(warmthIntensity: value, extraDimOpacity: value)
            XCTAssertEqual(comfort.warmthIntensity, 0)
            XCTAssertEqual(comfort.extraDimOpacity, 0)
            comfort = .init(warmthIntensity: 0.2, extraDimOpacity: 0.3)
            comfort.warmthIntensity = value
            comfort.extraDimOpacity = value
            XCTAssertEqual(comfort.warmthIntensity, 0)
            XCTAssertEqual(comfort.extraDimOpacity, 0)
        }
    }

    func testReplacementRulesKeepTheFirst64OnCreationMutationAndDecode() throws {
        let rules = (0..<70).map { ViewerSettings.TextDisplayReplacementRule(pattern: "\($0)", replacement: "x") }
        let expected = Array(rules.prefix(64))
        var cleanup = ViewerSettings.TextCleanup(replacementRules: rules)
        XCTAssertEqual(cleanup.replacementRules, expected)
        cleanup.replacementRules = Array(rules.reversed())
        XCTAssertEqual(cleanup.replacementRules, Array(rules.reversed().prefix(64)))
        cleanup.replacementRules = expected
        cleanup.replacementRules.append(rules[64])
        XCTAssertEqual(cleanup.replacementRules, expected)
        let data = try JSONEncoder().encode(["replacementRules": rules])
        XCTAssertEqual(try JSONDecoder().decode(ViewerSettings.TextCleanup.self, from: data).replacementRules, expected)
    }

    func testBookOverridesInheritGlobalComfortAndKeepFormatPreferences() throws {
        let defaults = ViewerSettings()
        let book = ViewerSettings(
            comfort: .init(warmthIntensity: 0.25, extraDimOpacity: 0.3,
                           edgeBrightnessSwipeEnabled: false, hapticsEnabled: false),
            epubPreferences: .init(darkModeImageMode: .invertDiagrams),
            textCleanup: .init(blankLineMode: .collapseExcess, replacementRules: [
                .init(pattern: "foo", replacement: "bar", isRegex: true, caseSensitive: false, isEnabled: false),
            ])
        )
        let layer = ViewerSettingsOverride(capturing: book, over: defaults)
        let decoded = try JSONDecoder().decode(ViewerSettingsOverride.self, from: JSONEncoder().encode(layer))
        var expected = book
        expected.comfort = defaults.comfort
        XCTAssertEqual(decoded.applied(to: defaults), expected)

        var updatedDefaults = defaults
        updatedDefaults.comfort.warmthIntensity = 0.1
        updatedDefaults.comfort.extraDimOpacity = 0.45
        updatedDefaults.comfort.hapticsEnabled = false
        updatedDefaults.epubPreferences.footnotePopupEnabled = false
        updatedDefaults.textCleanup.trimTrailingWhitespace = true
        expected.comfort = updatedDefaults.comfort
        expected.epubPreferences.footnotePopupEnabled = false
        expected.textCleanup.trimTrailingWhitespace = true
        XCTAssertEqual(decoded.applied(to: updatedDefaults), expected)
    }

    func testBrightnessSweepCrossesZeroInBothDirections() {
        for sample in [
            (0.25, 0.0, -100.0, 1.0, 0.0, 100),
            (0.25, 0.0, 24.0, 0.01, 0.0, 1),
            (0.25, 0.0, 25.0, 0.0, 0.0, 0),
            (0.25, 0.0, 26.0, 0.0, 0.01, -1),
            (0.25, 0.0, 100.0, 0.0, 0.7, -70),
            (0.0, 0.25, -24.0, 0.0, 0.01, -1),
            (0.0, 0.25, -25.0, 0.0, 0.0, 0),
            (0.0, 0.25, -26.0, 0.01, 0.0, 1),
            (0.3, 0.2, 0.0, 0.3, 0.2, -20),
            (0.3, 0.2, 10.0, 0.2, 0.2, -20),
            (0.3, 0.2, -10.0, 0.3, 0.1, -10),
        ] {
            let (start, dim, delta, brightness, extraDim, percent) = sample
            let result = EdgeSwipeBrightnessMath.adjustedBrightness(
                startBrightness: start, startExtraDim: dim, verticalDelta: delta, containerHeight: 100
            )
            XCTAssertEqual(result.brightness, brightness, accuracy: 0.000_001, "\(sample)")
            XCTAssertEqual(result.extraDim, extraDim, accuracy: 0.000_001, "\(sample)")
            XCTAssertEqual(result.displayPercent, percent, "\(sample)")
        }
    }

    func testBrightnessIgnoresInvalidMotionAndClampsInvalidStartValues() {
        for (delta, height) in [(10.0, 0.0), (10, -5), (10, .infinity), (10, .nan), (.nan, 100), (.infinity, 100)] {
            let result = EdgeSwipeBrightnessMath.adjustedBrightness(
                startBrightness: 0.4, startExtraDim: 0, verticalDelta: delta, containerHeight: height
            )
            XCTAssertEqual(result.brightness, 0.4)
            XCTAssertEqual(result.extraDim, 0)
            XCTAssertEqual(result.displayPercent, 40)
        }
        let invalid = EdgeSwipeBrightnessMath.adjustedBrightness(
            startBrightness: .infinity, startExtraDim: .nan, verticalDelta: 0, containerHeight: 100
        )
        XCTAssertEqual(invalid.brightness, 0)
        XCTAssertEqual(invalid.extraDim, 0)
        let clamped = EdgeSwipeBrightnessMath.adjustedBrightness(
            startBrightness: 2, startExtraDim: -1, verticalDelta: 0, containerHeight: 100
        )
        XCTAssertEqual(clamped.brightness, 1)
        XCTAssertEqual(clamped.extraDim, 0)
    }

    func testOnlyPositionsInsideTheLeftEdgeCanStartBrightnessSwipe() {
        XCTAssertTrue(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 0, width: 100))
        XCTAssertTrue(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 14, width: 100))
        XCTAssertTrue(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 20, width: 100, edgeFraction: 0.25))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 14.01, width: 100))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: -1, width: 100))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: .nan, width: 100))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 0, width: 0))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 0, width: .infinity))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 0, width: 100, edgeFraction: .nan))
        XCTAssertFalse(EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: 0, width: 100, edgeFraction: 1.1))
    }

    func testPinchRoundsAndClampsToTheRequestedRange() {
        let scale = PinchFontSizeMath.scaledFontSize(baseSize:magnification:range:step:)
        XCTAssertEqual(scale(18, 1.2, 8...72, 1), 22)
        XCTAssertEqual(scale(18, 1.25, 8...72, 2), 22)
        XCTAssertEqual(scale(15, 1.25, 8...72, 0.5), 19)
        XCTAssertEqual(scale(18, 0.1, 8...72, 1), 8)
        XCTAssertEqual(scale(18, .greatestFiniteMagnitude, 8...72, 1), 72)
        XCTAssertEqual(scale(18, 4, 8...71.5, 1), 71.5)
        XCTAssertEqual(scale(.nan, 1, 8...72, 1), 8)
        for invalid in [Double.nan, .infinity, -.infinity, 0, -1] {
            XCTAssertEqual(scale(18.25, invalid, 8...72, 1), 18.25)
            XCTAssertEqual(scale(18, 1.25, 8...72, invalid), 22.5)
        }
    }

    func testDiagonalSplitAndExactBoundaryRespectReversal() {
        let layout = ViewerSettings.ReaderBehavior.TapZoneLayout.diagonal
        let cases: [(Double, Double, ReaderTapAction, ReaderTapAction)] = [
            (0.8, 0.1, .previous, .next),
            (0.1, 0.8, .previous, .next),
            (0.25, 0.75, .next, .previous),
            (0.9, 0.2, .next, .previous),
            (0.2, 0.9, .next, .previous),
            (0.34, 0.31, .toggleChrome, .toggleChrome),
            (0.66, 0.69, .toggleChrome, .toggleChrome),
            (0.33, 0.4, .previous, .next),
            (.nan, -.infinity, .toggleChrome, .toggleChrome),
        ]
        for (x, y, normal, reversed) in cases {
            XCTAssertEqual(layout.action(x: x, y: y, reversed: false), normal)
            XCTAssertEqual(layout.action(x: x, y: y, reversed: true), reversed)
        }
    }
}
