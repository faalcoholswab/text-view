import Foundation
import XCTest
@testable import ReaderCore

final class ViewerSettingsLayersTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let bookID = UUID(uuidString: "7D4C0E52-1B6A-4C1F-9A55-2E0B3F6D8A10")!

    // MARK: Decoding

    func testSettingsSavedBeforeThemePolicyAndWordSpacingKeepAFixedThemeAndNoWordSpacing() throws {
        let saved = Data("""
            {"theme":"sepia","readingMode":"scroll","epubRenderMode":"textOnly",
             "text":{"fontSize":21,"letterSpacing":0.02,"lineBreakMode":"removeBreaks","unwrapHardLineBreaks":true},
             "reader":{"autoHideChrome":false}}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: saved)

        XCTAssertEqual(decoded.themePolicy, .fixed)
        XCTAssertEqual(decoded.theme, .sepia)
        XCTAssertEqual(decoded.displayedTheme(systemIsDark: true), .sepia)
        XCTAssertEqual(decoded.displayedTheme(systemIsDark: false), .sepia)
        XCTAssertEqual(decoded.readingMode, .scroll)
        XCTAssertEqual(decoded.text.fontSize, 21)
        XCTAssertEqual(decoded.text.letterSpacing, 0.02)
        XCTAssertEqual(decoded.text.lineBreakMode, .removeBreaks)
        XCTAssertEqual(decoded.text.wordSpacing, 0)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(decoded)), decoded)
    }

    func testThemePolicyDarkThemeAndWordSpacingRoundTripAndUnknownValuesFallBack() throws {
        var settings = ViewerSettings(theme: .sepia, themePolicy: .followSystem, darkTheme: .amoled)
        settings.text.wordSpacing = 0.25
        let decoded = try decoder.decode(ViewerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)

        let odd = try decoder.decode(ViewerSettings.self, from: Data("""
            {"themePolicy":"sometimes","darkTheme":42,"text":{"wordSpacing":"wide"}}
            """.utf8))
        XCTAssertEqual(odd.themePolicy, .fixed)
        XCTAssertEqual(odd.darkTheme, .dark)
        XCTAssertEqual(odd.text.wordSpacing, 0)
    }

    func testWordSpacingClampsToItsRange() {
        var text = ViewerSettings.Text(wordSpacing: 3)
        XCTAssertEqual(text.wordSpacing, 0.5)
        text.wordSpacing = -1
        XCTAssertEqual(text.wordSpacing, -0.1)
        text.wordSpacing = .nan
        XCTAssertEqual(text.wordSpacing, 0)
    }

    // MARK: Theme following the system

    func testFollowingTheSystemShowsTheLightOrDarkChoice() {
        let settings = ViewerSettings(theme: .sepia, themePolicy: .followSystem, darkTheme: .amoled)
        XCTAssertEqual(settings.displayedTheme(systemIsDark: false), .sepia)
        XCTAssertEqual(settings.displayedTheme(systemIsDark: true), .amoled)
    }

    func testAPresetFillsTheDarkSlotWithADarkThemeWhileFollowingTheSystem() {
        let following = ViewerSettings(theme: .light, themePolicy: .followSystem, darkTheme: .amoled)
        let dawn = ReadingPreset.builtIns[2]
        let ink = ReadingPreset.builtIns[1]

        let dark = dawn.applied(to: following)
        XCTAssertEqual(dark.darkTheme, .dark)
        XCTAssertEqual(dark.theme, .light)
        XCTAssertTrue(dawn.matches(dark))

        let light = ink.applied(to: following)
        XCTAssertEqual(light.theme, .sepia)
        XCTAssertEqual(light.darkTheme, .amoled)

        let fixed = dawn.applied(to: ViewerSettings(theme: .light))
        XCTAssertEqual(fixed.theme, .dark)
    }

    func testALightPresetLeavesACustomDarkChoiceAndItsColorsAlone() {
        let night = CustomThemeColors(backgroundHex: "#101010", textHex: "#E0E0E0")
        let following = ViewerSettings(theme: .sepia, themePolicy: .followSystem, darkTheme: .custom, darkCustomColors: night)
        let applied = ReadingPreset.builtIns[0].applied(to: following)

        XCTAssertEqual(applied.theme, .light)
        XCTAssertEqual(applied.darkTheme, .custom)
        XCTAssertEqual(applied.darkCustomColors, night)
        XCTAssertEqual(applied.displayedCustomColors(systemIsDark: true), night)
    }

    func testSavingAPresetInDarkModeCapturesTheDarkChoiceShown() {
        let night = CustomThemeColors(backgroundHex: "#101010", textHex: "#E0E0E0")
        let following = ViewerSettings(theme: .sepia, themePolicy: .followSystem, darkTheme: .custom, darkCustomColors: night)

        let dark = ReadingPreset(name: "Night", capturing: following, systemIsDark: true)
        XCTAssertEqual(dark.theme, .custom)
        XCTAssertEqual(dark.customColors, night)

        let light = ReadingPreset(name: "Day", capturing: following, systemIsDark: false)
        XCTAssertEqual(light.theme, .sepia)
    }

    func testAPresetSavedFromAChoiceReappliesToThatChoice() throws {
        let following = ViewerSettings(theme: .light, themePolicy: .followSystem, darkTheme: .sepia)
        let sepiaAtNight = ReadingPreset(name: "Night sepia", capturing: following, systemIsDark: true)
        let stored = try decoder.decode(ReadingPreset.self, from: JSONEncoder().encode(sepiaAtNight))
        XCTAssertEqual(stored, sepiaAtNight)

        let elsewhere = ViewerSettings(theme: .light, themePolicy: .followSystem, darkTheme: .amoled)
        let applied = stored.applied(to: elsewhere)
        XCTAssertEqual(applied.darkTheme, .sepia)
        XCTAssertEqual(applied.theme, .light)

        let darkByDay = ViewerSettings(theme: .dark, themePolicy: .followSystem, darkTheme: .amoled)
        let dayPreset = ReadingPreset(name: "Dark day", capturing: darkByDay, systemIsDark: false)
        let dayApplied = dayPreset.applied(to: ViewerSettings(theme: .sepia, themePolicy: .followSystem, darkTheme: .amoled))
        XCTAssertEqual(dayApplied.theme, .dark)
        XCTAssertEqual(dayApplied.darkTheme, .amoled)
    }

    func testPresetsSavedBeforeTheirChoiceWasRecordedTargetByBrightness() throws {
        let saved = Data("""
            {"id":"5E7A0000-0000-4000-8000-0000000000AA","name":"Old","theme":"dark","text":{}}
            """.utf8)
        let preset = try decoder.decode(ReadingPreset.self, from: saved)
        XCTAssertNil(preset.capturedSlot)
        let applied = preset.applied(to: ViewerSettings(theme: .sepia, themePolicy: .followSystem, darkTheme: .amoled))
        XCTAssertEqual(applied.darkTheme, .dark)
        XCTAssertEqual(applied.theme, .sepia)
    }

    func testTheDarkChoiceStartsWithTheSavedCustomColors() throws {
        let saved = Data(##"{"theme":"custom","customColors":{"backgroundHex":"#223344","textHex":"#EEEEEE"},"reader":{}}"##.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: saved)
        XCTAssertEqual(decoded.darkCustomColors, decoded.customColors)
        XCTAssertEqual(decoded.customColors.backgroundHex, "#223344")
    }

    func testACustomThemeIsDarkWhenItsBackgroundIsDarkerThanItsText() {
        XCTAssertTrue(ViewerSettings.Theme.custom.isDark(custom: CustomThemeColors(backgroundHex: "#101010", textHex: "#E0E0E0")))
        XCTAssertFalse(ViewerSettings.Theme.custom.isDark(custom: .default))
    }

    func testPresetsCarryWordSpacing() {
        var source = ViewerSettings()
        source.text.wordSpacing = 0.3
        let preset = ReadingPreset(name: "Wide", capturing: source)
        XCTAssertEqual(preset.applied(to: ViewerSettings()).text.wordSpacing, 0.3)
        XCTAssertEqual(source.text.withDefaultTypography().wordSpacing, 0)
    }

    // MARK: Book layer

    private func bookResolution(_ defaults: ViewerSettings = ViewerSettings()) -> ViewerSettingsResolution {
        ViewerSettingsResolution(defaults: defaults, layers: [.init(scope: .book(bookID), override: .init())])
    }

    func testAnEmptyBookLayerShowsTheDefaults() {
        var defaults = ViewerSettings(theme: .sepia)
        defaults.text.fontSize = 22
        XCTAssertEqual(bookResolution(defaults).effective, defaults)
        XCTAssertEqual(ViewerSettingsResolution(defaults: defaults).effective, defaults)
    }

    func testBookEditsStayWithTheBookAndOtherFieldsKeepFollowingTheDefault() {
        var resolution = bookResolution()
        var edited = resolution.effective
        edited.text.fontSize = 26
        edited.text.lineBreakMode = .removeBreaks
        edited.theme = .dark
        resolution.apply(edited)

        XCTAssertEqual(resolution.defaults, ViewerSettings())
        XCTAssertEqual(resolution.effective, edited)

        resolution.defaults.text.letterSpacing = 0.05
        resolution.defaults.text.fontSize = 14
        let shown = resolution.effective
        XCTAssertEqual(shown.text.fontSize, 26)
        XCTAssertEqual(shown.text.lineBreakMode, .removeBreaks)
        XCTAssertEqual(shown.theme, .dark)
        XCTAssertEqual(shown.text.letterSpacing, 0.05)
    }

    func testSharedFieldsEditedInABookScopeGoToTheDefault() {
        var resolution = bookResolution()
        var edited = resolution.effective
        edited.reader.autoHideChrome.toggle()
        edited.speech.pitchMultiplier = 1.3
        edited.text.fontSize = 30
        resolution.apply(edited)

        XCTAssertEqual(resolution.defaults.reader.autoHideChrome, edited.reader.autoHideChrome)
        XCTAssertEqual(resolution.defaults.speech, edited.speech)
        XCTAssertEqual(resolution.defaults.text.fontSize, ViewerSettings.Text.defaultFontSize)
        XCTAssertEqual(resolution.effective, edited)
    }

    func testABookValueSetToTheDefaultsValueStaysTheBooksOwn() {
        var resolution = bookResolution()
        var edited = resolution.effective
        edited.text.fontSize = 26
        resolution.apply(edited)
        edited.text.fontSize = ViewerSettings.Text.defaultFontSize
        resolution.apply(edited)
        XCTAssertFalse(resolution.layers[0].override.isEmpty)

        resolution.defaults.text.fontSize = 19
        XCTAssertEqual(resolution.effective.text.fontSize, ViewerSettings.Text.defaultFontSize)
    }

    func testAnUnrelatedEditKeepsABookFieldThatMatchesTheDefaultForTheMoment() {
        var resolution = bookResolution()
        var edited = resolution.effective
        edited.text.fontSize = 26
        resolution.apply(edited)

        resolution.defaults.text.fontSize = 26
        edited = resolution.effective
        edited.reader.autoHideChrome.toggle()
        resolution.apply(edited)
        resolution.defaults.text.fontSize = 18

        XCTAssertEqual(resolution.effective.text.fontSize, 26)
        XCTAssertEqual(resolution.effective.reader.autoHideChrome, edited.reader.autoHideChrome)
    }

    func testABookCanClearAnOptionalDefault() {
        var defaults = ViewerSettings()
        defaults.text.customFontName = "Nanum"
        var resolution = bookResolution(defaults)
        var edited = resolution.effective
        edited.text.customFontName = nil
        resolution.apply(edited)

        XCTAssertNil(resolution.effective.text.customFontName)
        XCTAssertEqual(resolution.defaults.text.customFontName, "Nanum")
    }

    func testWithoutALayerEditsChangeTheDefault() {
        var resolution = ViewerSettingsResolution(defaults: ViewerSettings())
        var edited = resolution.effective
        edited.text.fontSize = 24
        edited.comic.readingDirection = .rightToLeft
        resolution.apply(edited)
        XCTAssertEqual(resolution.defaults, edited)
        XCTAssertNil(resolution.editedScope)
    }

    func testSavingTheBookAsTheDefaultKeepsWhatItShows() {
        var resolution = bookResolution()
        var edited = resolution.effective
        edited.text.wordSpacing = 0.2
        edited.themePolicy = .followSystem
        edited.darkTheme = .amoled
        resolution.apply(edited)

        resolution.promoteEditedLayerToDefaults()
        XCTAssertEqual(resolution.effective, edited)
        XCTAssertEqual(resolution.defaults, edited)
        XCTAssertTrue(resolution.layers[0].override.isEmpty)
        XCTAssertEqual(resolution.editedScope, .book(bookID))
    }

    // MARK: Series layer

    func testABookLayerSitsOnItsSeriesLayer() {
        var series = ViewerSettings()
        series.comic.readingDirection = .rightToLeft
        let seriesLayer = ViewerSettingsOverride(capturing: series, over: ViewerSettings())
        var resolution = ViewerSettingsResolution(defaults: ViewerSettings(), layers: [
            .init(scope: .series("One Piece"), override: seriesLayer),
            .init(scope: .book(bookID), override: .init()),
        ])
        XCTAssertEqual(resolution.inherited.comic.readingDirection, .rightToLeft)

        var edited = resolution.effective
        edited.comic.fitMode = .fitWidth
        resolution.apply(edited)

        XCTAssertEqual(resolution.layers[0].override, seriesLayer)
        let bookAlone = resolution.layers[1].override.applied(to: ViewerSettings())
        XCTAssertEqual(bookAlone.comic.readingDirection, ViewerSettings().comic.readingDirection)
        XCTAssertEqual(bookAlone.comic.fitMode, .fitWidth)
        XCTAssertEqual(resolution.effective.comic.readingDirection, .rightToLeft)
        XCTAssertEqual(resolution.effective.comic.fitMode, .fitWidth)
    }

    // MARK: Storage

    func testOverridesRoundTripThroughJSON() throws {
        var edited = ViewerSettings()
        edited.text.fontSize = 25
        edited.text.customFontName = "Nanum"
        edited.epubRenderMode = .textOnly
        let override = ViewerSettingsOverride(capturing: edited, over: ViewerSettings())
        let decoded = try decoder.decode(ViewerSettingsOverride.self, from: JSONEncoder().encode(override))
        XCTAssertEqual(decoded, override)
        XCTAssertEqual(decoded.applied(to: ViewerSettings()), edited)
        XCTAssertThrowsError(try decoder.decode(ViewerSettingsOverride.self, from: Data("[1]".utf8)))
    }

    func testSharedFieldsInAStoredOverrideAreIgnored() throws {
        let stored = Data(#"{"reader":{"autoHideChrome":false},"text":{"fontSize":30}}"#.utf8)
        let override = try decoder.decode(ViewerSettingsOverride.self, from: stored)
        let applied = override.applied(to: ViewerSettings())
        XCTAssertEqual(applied.reader, ViewerSettings().reader)
        XCTAssertEqual(applied.text.fontSize, 30)
    }

    func testBackupEntriesCarryABooksOwnSettingsAndOlderEntriesStillDecode() throws {
        var edited = ViewerSettings()
        edited.text.fontSize = 27
        let layer = ViewerSettingsOverride(capturing: edited, over: ViewerSettings())
        let entry = LibraryBackupSnapshot.BookEntry(
            bookID: bookID, title: "Book", fileSizeBytes: 10, preferredEncodingID: nil, progress: nil, bookmarks: [],
            viewerSettingsOverride: layer
        )
        let decoded = try decoder.decode(LibraryBackupSnapshot.BookEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded.viewerSettingsOverride, layer)

        let older = Data("""
            {"bookID":"\(bookID.uuidString)","title":"Book","fileSizeBytes":10,"bookmarks":[]}
            """.utf8)
        XCTAssertNil(try decoder.decode(LibraryBackupSnapshot.BookEntry.self, from: older).viewerSettingsOverride)

        let unreadable = Data("""
            {"bookID":"\(bookID.uuidString)","title":"Book","fileSizeBytes":10,"bookmarks":[],"viewerSettingsOverride":[1]}
            """.utf8)
        let kept = try decoder.decode(LibraryBackupSnapshot.BookEntry.self, from: unreadable)
        XCTAssertEqual(kept.title, "Book")
        XCTAssertNil(kept.viewerSettingsOverride)
    }

    // MARK: Uncommitted changes

    private func layer(fontSize: Double) -> ViewerSettingsOverride {
        var edited = ViewerSettings()
        edited.text.fontSize = fontSize
        return ViewerSettingsOverride(capturing: edited, over: ViewerSettings())
    }

    func testAJournaledLayerWinsOverTheStoreOnAColdStart() {
        let key = ViewerSettingsScope.book(bookID).storageKey
        let changes = ViewerSettingsLayerChanges.uncommitted(journal: [key: layer(fontSize: 26)], inMemory: [:])
        let layers = ViewerSettingsLayerChanges.merged(committed: [key: layer(fontSize: 20)], uncommitted: changes)
        XCTAssertEqual(layers[key]?.applied(to: ViewerSettings()).text.fontSize, 26)

        let fresh = ViewerSettingsLayerChanges.merged(committed: [:], uncommitted: changes)
        XCTAssertEqual(fresh[key]?.applied(to: ViewerSettings()).text.fontSize, 26)
    }

    func testThisRunsChangesWinOverTheJournalAndARemovalDropsTheLayer() {
        let key = ViewerSettingsScope.book(bookID).storageKey
        let other = ViewerSettingsScope.book(UUID()).storageKey
        let changes = ViewerSettingsLayerChanges.uncommitted(
            journal: [key: layer(fontSize: 26), other: layer(fontSize: 30)],
            inMemory: [key: layer(fontSize: 22), other: ViewerSettingsOverride?.none]
        )
        let layers = ViewerSettingsLayerChanges.merged(committed: [other: layer(fontSize: 30)], uncommitted: changes)
        XCTAssertEqual(layers[key]?.applied(to: ViewerSettings()).text.fontSize, 22)
        XCTAssertNil(layers[other])
    }

    func testABackupSeesUncommittedLayersOverSavedRows() {
        let saved = ViewerSettingsScope.book(bookID).storageKey
        let pending = ViewerSettingsScope.book(UUID()).storageKey
        let layers = ViewerSettingsLayerChanges.merged(
            committed: [saved: layer(fontSize: 20)], uncommitted: [pending: layer(fontSize: 24)]
        )
        XCTAssertEqual(layers[saved]?.applied(to: ViewerSettings()).text.fontSize, 20)
        XCTAssertEqual(layers[pending]?.applied(to: ViewerSettings()).text.fontSize, 24)
    }

    func testScopeStorageKeysRoundTrip() {
        for scope in [ViewerSettingsScope.book(bookID), .series("Berserk: Deluxe")] {
            XCTAssertEqual(ViewerSettingsScope(storageKey: scope.storageKey), scope)
        }
        XCTAssertNil(ViewerSettingsScope(storageKey: "book:not-a-uuid"))
        XCTAssertNil(ViewerSettingsScope(storageKey: "folder:x"))
    }
}
