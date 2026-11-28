import Foundation
import ReaderCore
import XCTest

final class DeepReadingSettingsTests: XCTestCase {
    func testLegacySettingsDefaultNewOptionsWithoutChangingLegacySpeechPreferences() throws {
        let data = Data(#"{"theme":"dark","reader":{"speechKeepsScreenAwake":true,"speechSkipSymbols":false}}"#.utf8)
        let decoded = try JSONDecoder().decode(ViewerSettings.self, from: data)
        XCTAssertEqual(decoded.theme, .dark)
        XCTAssertTrue(decoded.reader.speechKeepsScreenAwake)
        XCTAssertFalse(decoded.reader.speechSkipSymbols)
        XCTAssertEqual(decoded.speech.pitchMultiplier, 1)
        XCTAssertTrue(decoded.speech.allowManualPageTurn)
        XCTAssertEqual(decoded.autoScroll.pointsPerSecond, 40)
        XCTAssertEqual(decoded.rsvp.wordsPerMinute, 300)
        XCTAssertEqual(decoded.rsvp.chunkSize, 1)
        XCTAssertTrue(decoded.customThemePresets.isEmpty)
    }

    func testOptionsClampWhenDecodedAndAssigned() throws {
        let data = Data("""
            {"speech":{"pitchMultiplier":0,"allowManualPageTurn":false},
             "autoScroll":{"pointsPerSecond":345},"rsvp":{"wordsPerMinute":42,"chunkSize":10}}
            """.utf8)
        var decoded = try JSONDecoder().decode(ViewerSettings.self, from: data)
        XCTAssertEqual(decoded.speech.pitchMultiplier, 0.5)
        XCTAssertFalse(decoded.speech.allowManualPageTurn)
        XCTAssertEqual(decoded.autoScroll.pointsPerSecond, 200)
        XCTAssertEqual(decoded.rsvp.wordsPerMinute, 100)
        XCTAssertEqual(decoded.rsvp.chunkSize, 3)

        decoded.speech.pitchMultiplier = 0.7 + 0.1
        XCTAssertEqual(decoded.speech.pitchMultiplier, 0.8)
        decoded.speech.pitchMultiplier = 4
        decoded.autoScroll.pointsPerSecond = -1
        decoded.rsvp.wordsPerMinute = 1500
        decoded.rsvp.chunkSize = 0
        XCTAssertEqual(decoded.speech.pitchMultiplier, 2)
        XCTAssertEqual(decoded.autoScroll.pointsPerSecond, 10)
        XCTAssertEqual(decoded.rsvp.wordsPerMinute, 900)
        XCTAssertEqual(decoded.rsvp.chunkSize, 1)
    }

    func testWrongFieldTypesAreLenientWithoutDroppingValidSiblings() throws {
        let data = Data("""
            {"speech":{"pitchMultiplier":"fast","allowManualPageTurn":false},
             "autoScroll":[30],"rsvp":{"wordsPerMinute":400,"chunkSize":1.5}}
            """.utf8)
        let decoded = try JSONDecoder().decode(ViewerSettings.self, from: data)
        XCTAssertEqual(decoded.speech, .init(pitchMultiplier: 1, allowManualPageTurn: false))
        XCTAssertEqual(decoded.autoScroll, .init())
        XCTAssertEqual(decoded.rsvp, .init(wordsPerMinute: 400, chunkSize: 1))
        XCTAssertEqual(ViewerSettings.Speech(pitchMultiplier: .nan).pitchMultiplier, 1)
        XCTAssertEqual(ViewerSettings.AutoScroll(pointsPerSecond: .infinity).pointsPerSecond, 40)
    }

    func testRoundTripOnlyKeepsValidUniqueThemePresetsUpToLimit() throws {
        let presets = (0..<13).map { CustomThemePreset(name: "\($0)", colors: .default) }
        var settings = ViewerSettings(
            speech: .init(pitchMultiplier: 1.3, allowManualPageTurn: false), autoScroll: .init(pointsPerSecond: 82),
            rsvp: .init(wordsPerMinute: 420, chunkSize: 3), customThemePresets: [presets[0]] + presets
        )
        let expected = Array(presets.prefix(12))
        XCTAssertEqual(settings.customThemePresets, expected)
        settings.customThemePresets.insert(presets[0], at: 1)
        let valid = try JSONEncoder().encode(settings)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        var rawPresets = try XCTUnwrap(raw["customThemePresets"] as? [Any])
        rawPresets.insert("unreadable", at: 1)
        rawPresets.insert(rawPresets[0], at: 3)
        raw["customThemePresets"] = rawPresets
        let decoded = try JSONDecoder().decode(ViewerSettings.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded, settings)
        XCTAssertEqual(decoded.customThemePresets, expected)
    }
}
