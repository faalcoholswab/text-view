import Foundation
import XCTest
@testable import ReaderCore

final class ViewerSettingsAdditionsTests: XCTestCase {
    private let decoder = JSONDecoder()

    // MARK: Legacy JSON

    func testSettingsSavedBeforeThisRoundDecodeUnchangedApartFromTheTransitionMigration() throws {
        let legacy = Data("""
            {"theme":"sepia","readingMode":"scroll","epubRenderMode":"textOnly",
             "text":{"fontSize":21,"lineHeightMultiple":1.8,"horizontalMargin":30,"fontStyle":"serif",
                     "paragraphSpacing":4,"verticalMargin":16,"alignment":"justified","letterSpacing":0.02,
                     "firstLineIndent":1.5,"fontWeight":"medium","lineBreakMode":"automatic",
                     "unwrapHardLineBreaks":true,"autoDetectTextChapters":false,"customFontName":"Nanum"},
             "comic":{"readingDirection":"rightToLeft","fitMode":"fitWidth"},
             "reader":{"autoHideChrome":false,"showStatusFooter":true,"pageTransition":"slide",
                       "reverseTapZones":true,"keepScreenAwake":true,"imageZoomTrigger":"tap",
                       "showQuickNavigationButtons":false,"autoPageTurnInterval":12,"speechSkipSymbols":false,
                       "speechSkippedCharacters":"★","showClock":true,"showBattery":true}}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: legacy)
        let expected = ViewerSettings(
            theme: .sepia, readingMode: .scroll,
            text: .init(fontSize: 21, lineHeightMultiple: 1.8, horizontalMargin: 30, fontStyle: .serif,
                        customFontName: "Nanum", paragraphSpacing: 4, verticalMargin: 16, alignment: .justified,
                        letterSpacing: 0.02, firstLineIndent: 1.5, fontWeight: .medium, lineBreakMode: .automatic,
                        autoDetectTextChapters: false),
            comic: .init(readingDirection: .rightToLeft, fitMode: .fitWidth),
            epubRenderMode: .textOnly,
            reader: .init(autoHideChrome: false, showStatusFooter: true, pageTransition: .instant,
                          reverseTapZones: true, keepScreenAwake: true, imageZoomTrigger: .tap,
                          showQuickNavigationButtons: false, autoPageTurnInterval: 12, speechSkipSymbols: false,
                          speechSkippedCharacters: "★", showClock: true, showBattery: true)
        )
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.customColors, .default)
        XCTAssertEqual(decoded.userPresets, [])
        XCTAssertEqual(decoded.text.chapterKeywords, "")
        XCTAssertFalse(decoded.text.hyphenation)
        XCTAssertEqual(decoded.reader.tapZoneLayout, .leftRight)
        XCTAssertFalse(decoded.reader.speechDimScreen)
        XCTAssertTrue(decoded.reader.speechPauseOnHeadphoneDisconnect)
        XCTAssertTrue(decoded.reader.showFooterProgress)
        XCTAssertFalse(decoded.reader.speechKeepsScreenAwake)

        // Re-encoding and decoding again is stable.
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(decoded)), decoded)
    }

    func testReadAloudIgnoredSymbolsMigrateFromTheLegacySettingsKey() throws {
        func decodeReader(_ json: String) throws -> ViewerSettings.ReaderBehavior {
            try decoder.decode(ViewerSettings.self, from: Data("{\"reader\":\(json)}".utf8)).reader
        }

        let legacy = try decodeReader(#"{"speechSkippedCharacters":"§◆"}"#)
        XCTAssertEqual(legacy.speechSkippedCharacters, "§◆")
        let encoded = try JSONEncoder().encode(legacy)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(keys["readAloudIgnoredSymbols"] as? String, "§◆")
        XCTAssertNil(keys["speechSkippedCharacters"])
        XCTAssertEqual(try decoder.decode(ViewerSettings.ReaderBehavior.self, from: encoded), legacy)

        let both = try decodeReader(#"{"readAloudIgnoredSymbols":"","speechSkippedCharacters":"◆"}"#)
        XCTAssertEqual(both.speechSkippedCharacters, "")
        let malformed = try decodeReader(#"{"readAloudIgnoredSymbols":7,"speechSkippedCharacters":"◆"}"#)
        XCTAssertEqual(malformed.speechSkippedCharacters, "◆")
    }

    func testNewKeysRoundTripAndWrongTypesFallBack() throws {
        var settings = ViewerSettings(theme: .custom)
        settings.customColors = CustomThemeColors(backgroundHex: "#102030", textHex: "e0e0d0")
        settings.text.chapterKeywords = "외전, 프롤로그\nre:^막간 \\d+"
        settings.text.hyphenation = true
        settings.reader.tapZoneLayout = .topBottom
        settings.reader.speechDimScreen = true
        settings.reader.speechPauseOnHeadphoneDisconnect = false
        settings.reader.showFooterProgress = false
        settings.reader.speechKeepsScreenAwake = true
        settings.userPresets = [ReadingPreset(name: "밤", capturing: settings)]
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: data), settings)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["theme"] as? String, "custom")
        let colors = try XCTUnwrap(json["customColors"] as? [String: Any])
        XCTAssertEqual(colors["backgroundHex"] as? String, "#102030")
        XCTAssertEqual(colors["textHex"] as? String, "#E0E0D0")
        let reader = try XCTUnwrap(json["reader"] as? [String: Any])
        XCTAssertEqual(reader["tapZoneLayout"] as? String, "topBottom")
        XCTAssertEqual(reader["pageTransitionRevision"] as? Int, 1)
        XCTAssertEqual(reader["showFooterProgress"] as? Bool, false)
        XCTAssertEqual(reader["speechKeepsScreenAwake"] as? Bool, true)

        let wrong = Data("""
            {"theme":"custom","customColors":{"backgroundHex":12,"textHex":"zzz"},
             "text":{"fontSize":"big","chapterKeywords":["a"],"hyphenation":"yes"},
             "reader":{"tapZoneLayout":"diagonal","speechDimScreen":"on","speechPauseOnHeadphoneDisconnect":0,
                       "showFooterProgress":null,"keepScreenAwake":true,"speechKeepsScreenAwake":"on"},
             "userPresets":{"not":"an array"}}
            """.utf8)
        let lenient = try decoder.decode(ViewerSettings.self, from: wrong)
        XCTAssertEqual(lenient.theme, .custom)
        XCTAssertEqual(lenient.customColors, .default)
        XCTAssertEqual(lenient.text.fontSize, ViewerSettings.Text.defaultFontSize)
        XCTAssertEqual(lenient.text.chapterKeywords, "")
        XCTAssertFalse(lenient.text.hyphenation)
        XCTAssertEqual(lenient.reader.tapZoneLayout, .leftRight)
        XCTAssertFalse(lenient.reader.speechDimScreen)
        XCTAssertTrue(lenient.reader.speechPauseOnHeadphoneDisconnect)
        XCTAssertTrue(lenient.reader.showFooterProgress)
        XCTAssertTrue(lenient.reader.keepScreenAwake)
        XCTAssertFalse(lenient.reader.speechKeepsScreenAwake)
        XCTAssertEqual(lenient.userPresets, [])

        let badSections = Data(#"{"theme":"dark","text":[1],"comic":"x","customColors":"red"}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: badSections), ViewerSettings(theme: .dark))
    }

    // MARK: Page transition migration

    func testPageTransitionDefaultsToInstantAndOldSlideMigratesOnce() throws {
        XCTAssertEqual(ViewerSettings().reader.pageTransition, .instant)
        let old = Data(#"{"reader":{"pageTransition":"slide"}}"#.utf8)
        let migrated = try decoder.decode(ViewerSettings.self, from: old)
        XCTAssertEqual(migrated.reader.pageTransition, .instant)
        XCTAssertEqual(
            try decoder.decode(ViewerSettings.self, from: Data(#"{"reader":{"pageTransition":"instant"}}"#.utf8))
                .reader.pageTransition,
            .instant
        )

        // A slide chosen after the migration is written with the revision and survives.
        var chosen = migrated
        chosen.reader.pageTransition = .slide
        let saved = try JSONEncoder().encode(chosen)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: saved).reader.pageTransition, .slide)
        let explicit = Data(#"{"reader":{"pageTransition":"slide","pageTransitionRevision":1}}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: explicit).reader.pageTransition, .slide)
        let wrongRevision = Data(#"{"reader":{"pageTransition":"slide","pageTransitionRevision":"1"}}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: wrongRevision).reader.pageTransition, .instant)
    }

    // MARK: Hex colors

    func testCustomColorsNormalizeHexAndRejectInvalidInput() {
        XCTAssertEqual(CustomThemeColors.default.backgroundHex, "#FBFAF7")
        XCTAssertEqual(CustomThemeColors.default.textHex, "#26221F")
        XCTAssertEqual(CustomThemeColors.normalizedHex("#abcdef"), "#ABCDEF")
        XCTAssertEqual(CustomThemeColors.normalizedHex(" 0a0B0c\n"), "#0A0B0C")
        XCTAssertEqual(CustomThemeColors.normalizedHex("#fa3"), "#FFAA33")
        for invalid in ["", "#", "#12345", "#1234567", "#GG0000", "##123456", "12 345", "#１２３４５６", "-12345"] {
            XCTAssertNil(CustomThemeColors.normalizedHex(invalid), invalid)
        }
        var colors = CustomThemeColors(backgroundHex: "nope", textHex: "#000")
        XCTAssertEqual(colors.backgroundHex, CustomThemeColors.defaultBackgroundHex)
        XCTAssertEqual(colors.textHex, "#000000")
        colors.textHex = "bad"
        XCTAssertEqual(colors.textHex, "#BBAADD")
        colors.textHex = "red"
        XCTAssertEqual(colors.textHex, CustomThemeColors.defaultTextHex)
        colors.backgroundHex = "#123abc"
        XCTAssertEqual(colors.backgroundHex, "#123ABC")
        XCTAssertEqual(colors.backgroundRGB, 0x123ABC)
        XCTAssertEqual(CustomThemeColors(backgroundRGB: 0x0000FF, textRGB: 0xFFFFFF).backgroundHex, "#0000FF")
        XCTAssertEqual(CustomThemeColors.hex(0x01), "#000001")
    }

    // MARK: Chapter keywords

    func testChapterKeywordsStripControlCharactersAndCapLength() throws {
        var text = ViewerSettings.Text(chapterKeywords: "외전\r\n프롤로그\t,\u{0007}re:^막간")
        XCTAssertEqual(text.chapterKeywords, "외전\n프롤로그,re:^막간")
        text.chapterKeywords = String(repeating: "가", count: 2500)
        XCTAssertEqual(text.chapterKeywords.utf16.count, ViewerSettings.Text.maxChapterKeywordsLength)
        // A character never splits across the cap.
        text.chapterKeywords = String(repeating: "a", count: 1999) + "😀"
        XCTAssertEqual(text.chapterKeywords, String(repeating: "a", count: 1999))
        let decoded = try decoder.decode(ViewerSettings.Text.self, from: Data(#"{"chapterKeywords":"a\u0000b"}"#.utf8))
        XCTAssertEqual(decoded.chapterKeywords, "ab")
    }

    // MARK: Presets

    func testBuiltInPresetsAreStableAndDistinct() {
        XCTAssertEqual(Set(ReadingPreset.builtIns.map(\.name)).count, 4)
        XCTAssertEqual(
            ReadingPreset.builtIns.map(\.id.uuidString),
            [
                "5E7A0000-0000-4000-8000-000000000001", "5E7A0000-0000-4000-8000-000000000002",
                "5E7A0000-0000-4000-8000-000000000003", "5E7A0000-0000-4000-8000-000000000004",
            ]
        )
        XCTAssertTrue(ReadingPreset.builtIns.allSatisfy(\.isBuiltIn))
        XCTAssertEqual(Set(ReadingPreset.builtIns.map(\.text)).count, 4)
        XCTAssertGreaterThan(ReadingPreset.builtIns[3].text.fontSize, ViewerSettings.Text.defaultFontSize)
    }

    func testPresetCaptureAndApplyCopyOnlyLookAndTypography() {
        var source = ViewerSettings(theme: .custom, readingMode: .scroll)
        source.customColors = CustomThemeColors(backgroundHex: "#000000", textHex: "#C0C0C0")
        source.text = .init(fontSize: 30, lineHeightMultiple: 2, horizontalMargin: 40, fontStyle: .rounded,
                            customFontName: "MyFont", paragraphSpacing: 20, verticalMargin: 30,
                            alignment: .justified, letterSpacing: 0.1, firstLineIndent: 2, fontWeight: .bold,
                            lineBreakMode: .removeBreaks, autoDetectTextChapters: false,
                            chapterKeywords: "외전", hyphenation: true)
        let preset = ReadingPreset(name: "  내 \u{0007}프리셋  ", capturing: source)
        XCTAssertEqual(preset.name, "내 프리셋")
        XCTAssertFalse(preset.isBuiltIn)
        XCTAssertTrue(preset.matches(source))

        var target = ViewerSettings()
        target.readingMode = .paged
        target.text.lineBreakMode = .automatic
        target.text.chapterKeywords = "번외"
        target.reader.keepScreenAwake = true
        target.comic.readingDirection = .vertical
        XCTAssertFalse(preset.matches(target))
        let applied = preset.applied(to: target)
        XCTAssertTrue(preset.matches(applied))
        XCTAssertEqual(applied.theme, .custom)
        XCTAssertEqual(applied.customColors, source.customColors)
        XCTAssertEqual(applied.text.fontSize, 30)
        XCTAssertEqual(applied.text.lineHeightMultiple, 2)
        XCTAssertEqual(applied.text.horizontalMargin, 40)
        XCTAssertEqual(applied.text.verticalMargin, 30)
        XCTAssertEqual(applied.text.paragraphSpacing, 20)
        XCTAssertEqual(applied.text.alignment, .justified)
        XCTAssertEqual(applied.text.fontStyle, .rounded)
        XCTAssertEqual(applied.text.customFontName, "MyFont")
        XCTAssertEqual(applied.text.letterSpacing, 0.1)
        XCTAssertEqual(applied.text.firstLineIndent, 2)
        XCTAssertEqual(applied.text.fontWeight, .bold)
        XCTAssertTrue(applied.text.hyphenation)
        // Not part of a preset.
        XCTAssertEqual(applied.text.lineBreakMode, .automatic)
        XCTAssertTrue(applied.text.autoDetectTextChapters)
        XCTAssertEqual(applied.text.chapterKeywords, "번외")
        XCTAssertEqual(applied.readingMode, .paged)
        XCTAssertTrue(applied.reader.keepScreenAwake)
        XCTAssertEqual(applied.comic.readingDirection, .vertical)
        XCTAssertEqual(target.applying(preset), applied)

        XCTAssertEqual(ReadingPreset(name: " \n ", capturing: source).name, "내 설정")
        XCTAssertEqual(ReadingPreset(name: String(repeating: "가", count: 50), capturing: source).name.count, 24)
    }

    func testSavedLongReadingPresetNameSurvivesReloadAndAnUnchangedRename() throws {
        let legacyName = "My original long preset name 1"
        let data = Data("""
            {"userPresets":[{"id":"00000000-0000-4000-8000-000000000001","name":"\(legacyName)"}]}
            """.utf8)
        var settings = try decoder.decode(ViewerSettings.self, from: data)
        let preset = try XCTUnwrap(settings.userPresets.first)
        XCTAssertEqual(preset.name, legacyName)
        settings.userPresets[0].name = legacyName
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(settings.userPresets[0], preset)

        settings.userPresets[0].name = String(repeating: "글", count: 25)
        XCTAssertEqual(settings.userPresets[0].name, String(repeating: "글", count: 24))
    }

    func testPresetNamesRoundTripAfterTruncationExposesALineSeparator() throws {
        let expected = String(repeating: "가", count: 23)
        let input = expected + "\u{2028}나"
        let created = ReadingPreset(name: input, capturing: ViewerSettings())
        var renamed = ReadingPreset(name: "원래 이름", capturing: ViewerSettings())
        renamed.name = input

        let presets = [created, renamed]
        XCTAssertEqual(presets.map(\.name), [expected, expected])
        XCTAssertEqual(try decoder.decode([ReadingPreset].self, from: JSONEncoder().encode(presets)), presets)
    }

    func testUserPresetsAreCappedDeduplicatedAndToleratePerElementFailures() throws {
        let presets = (0..<15).map { ReadingPreset(name: "프리셋 \($0)", capturing: ViewerSettings()) }
        var settings = ViewerSettings(userPresets: presets)
        XCTAssertEqual(settings.userPresets.count, ViewerSettings.maxUserPresets)
        XCTAssertEqual(settings.userPresets.first?.name, "프리셋 0")
        settings.userPresets = presets + presets
        XCTAssertEqual(settings.userPresets, Array(presets.prefix(12)))
        settings.userPresets = [presets[0], presets[0], presets[1]]
        XCTAssertEqual(settings.userPresets, [presets[0], presets[1]])

        let id1 = UUID().uuidString, id2 = UUID().uuidString
        let json = Data("""
            {"userPresets":[
              {"id":"\(id1)","name":"좋음","theme":"dark","text":{"fontSize":24}},
              {"name":"아이디 없음","theme":"dark"},
              42,
              {"id":"not-a-uuid","name":"잘못된 아이디"},
              {"id":"\(id2)","theme":"future","customColors":{"backgroundHex":"#111"},"text":"bad"}
            ]}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: json).userPresets
        XCTAssertEqual(decoded.map(\.id.uuidString), [id1, id2])
        XCTAssertEqual(decoded[0].name, "좋음")
        XCTAssertEqual(decoded[0].theme, .dark)
        XCTAssertEqual(decoded[0].text.fontSize, 24)
        XCTAssertEqual(decoded[1].name, "내 설정")
        XCTAssertEqual(decoded[1].theme, .light)
        XCTAssertEqual(decoded[1].customColors.backgroundHex, "#111111")
        XCTAssertEqual(decoded[1].text, ViewerSettings.Text())

        let many = (0..<20).map { #"{"id":"\#(UUID().uuidString)","name":"p\#($0)"}"# }.joined(separator: ",")
        let capped = try decoder.decode(ViewerSettings.self, from: Data(#"{"userPresets":[\#(many)]}"#.utf8))
        XCTAssertEqual(capped.userPresets.count, 12)
        XCTAssertEqual(capped.userPresets.last?.name, "p11")
    }

    // MARK: Typography reset

    func testTypographyResetKeepsLineBreakAndChapterSettings() {
        let text = ViewerSettings.Text(
            fontSize: 30, lineHeightMultiple: 2, horizontalMargin: 40, fontStyle: .serif, customFontName: "MyFont",
            paragraphSpacing: 20, verticalMargin: 30, alignment: .justified, letterSpacing: 0.1,
            firstLineIndent: 2, fontWeight: .bold, lineBreakMode: .removeBreaks, autoDetectTextChapters: false,
            chapterKeywords: "외전", hyphenation: true
        )
        XCTAssertFalse(text.hasDefaultTypography)
        let reset = text.withDefaultTypography()
        XCTAssertTrue(reset.hasDefaultTypography)
        XCTAssertEqual(
            reset,
            ViewerSettings.Text(lineBreakMode: .removeBreaks, autoDetectTextChapters: false, chapterKeywords: "외전")
        )
        XCTAssertTrue(ViewerSettings.Text(lineBreakMode: .automatic, chapterKeywords: "x").hasDefaultTypography)
    }

    // MARK: Reading guide

    func testReadingGuideDefaultsRoundTripAndDecodeLeniently() throws {
        let defaults = ViewerSettings().reader
        XCTAssertFalse(defaults.readingGuideEnabled)
        XCTAssertEqual(defaults.readingGuideDimming, .medium)
        XCTAssertEqual(ViewerSettings.ReaderBehavior.ReadingGuideDimming.allCases, [.low, .medium, .high])
        for dimming in ViewerSettings.ReaderBehavior.ReadingGuideDimming.allCases {
            let settings = ViewerSettings(reader: .init(readingGuideEnabled: true, readingGuideDimming: dimming))
            XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(settings)), settings)
        }
        let on = Data(#"{"reader":{"readingGuideEnabled":true,"readingGuideDimming":"high"}}"#.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: on).reader
        XCTAssertTrue(decoded.readingGuideEnabled)
        XCTAssertEqual(decoded.readingGuideDimming, .high)
        let wrong = Data(#"{"reader":{"readingGuideEnabled":"yes","readingGuideDimming":5,"showClock":true}}"#.utf8)
        let lenient = try decoder.decode(ViewerSettings.self, from: wrong).reader
        XCTAssertFalse(lenient.readingGuideEnabled)
        XCTAssertEqual(lenient.readingGuideDimming, .medium)
        XCTAssertTrue(lenient.showClock)
    }

    // MARK: Tap layouts

    private typealias Layout = ViewerSettings.ReaderBehavior.TapZoneLayout

    func testLeftRightLayoutMatchesTheClassicTapZones() {
        let layout = Layout.leftRight
        let cases: [(x: Double, y: Double, normal: ReaderTapAction, reversed: ReaderTapAction)] = [
            (0.5, 0.5, .toggleChrome, .toggleChrome),
            (0.1, 0.5, .previous, .next),
            (0.33, 0.5, .previous, .next),
            (0.331, 0.5, .toggleChrome, .toggleChrome),
            (0.669, 0.2, .toggleChrome, .toggleChrome),
            (0.67, 0.2, .next, .previous),
            (0.95, 0.0, .next, .previous),
            (0.1, 0.779, .previous, .next),
            (0.1, 0.78, .next, .next),
            (0.5, 0.9, .next, .next),
            (0.9, 1.0, .next, .next),
            (-3, 0.5, .previous, .next),
            (7, 0.5, .next, .previous),
            (0.5, 7, .next, .next),
            (.nan, 0.5, .toggleChrome, .toggleChrome),
            (0.1, .infinity, .previous, .next),
            (0.5, -.infinity, .toggleChrome, .toggleChrome),
        ]
        for item in cases {
            XCTAssertEqual(layout.action(x: item.x, y: item.y, reversed: false), item.normal, "\(item)")
            XCTAssertEqual(layout.action(x: item.x, y: item.y, reversed: true), item.reversed, "\(item)")
        }
        XCTAssertEqual(Layout.allCases, [.leftRight, .topBottom, .allNext])
    }

    func testTopBottomAndAllNextLayoutsUseTheCenterBox() {
        let cases: [(x: Double, y: Double, topBottom: ReaderTapAction, allNext: ReaderTapAction)] = [
            (0.5, 0.5, .toggleChrome, .toggleChrome),
            (0.34, 0.31, .toggleChrome, .toggleChrome),
            (0.66, 0.69, .toggleChrome, .toggleChrome),
            (0.33, 0.4, .previous, .next),
            (0.67, 0.6, .next, .next),
            (0.5, 0.30, .previous, .next),
            (0.5, 0.70, .next, .next),
            (0.1, 0.1, .previous, .next),
            (0.9, 0.49, .previous, .next),
            (0.1, 0.5, .next, .next),
            (0.9, 0.95, .next, .next),
            (.nan, .nan, .toggleChrome, .toggleChrome),
        ]
        for item in cases {
            XCTAssertEqual(Layout.topBottom.action(x: item.x, y: item.y, reversed: false), item.topBottom, "\(item)")
            XCTAssertEqual(Layout.allNext.action(x: item.x, y: item.y, reversed: false), item.allNext, "\(item)")
            XCTAssertEqual(Layout.allNext.action(x: item.x, y: item.y, reversed: true), item.allNext, "\(item)")
            let swapped: ReaderTapAction = switch item.topBottom {
            case .previous: .next
            case .next: .previous
            case .toggleChrome: .toggleChrome
            }
            XCTAssertEqual(Layout.topBottom.action(x: item.x, y: item.y, reversed: true), swapped, "\(item)")
        }
    }
}
