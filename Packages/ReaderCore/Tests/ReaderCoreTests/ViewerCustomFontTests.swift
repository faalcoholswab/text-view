import Foundation
import ReaderCore
import XCTest

final class ViewerCustomFontTests: XCTestCase {
    func testLegacySettingsDecodeWithoutAFontAndEncodeWithoutTheOptionalKey() throws {
        let legacy = Data(#"{"text":{"fontSize":23,"fontStyle":"serif"}}"#.utf8)
        let settings = try JSONDecoder().decode(ViewerSettings.self, from: legacy)

        XCTAssertNil(settings.text.customFontName)
        XCTAssertEqual(settings.text.fontSize, 23)
        XCTAssertEqual(settings.text.fontStyle, .serif)
        let encoded = try JSONEncoder().encode(settings.text)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertFalse(object.keys.contains("customFontName"))
    }

    func testCustomFontNameTrimsOnInitAssignmentAndDecodingAndRoundTrips() throws {
        var text = ViewerSettings.Text(fontStyle: .monospaced, customFontName: "  ChosenFont-Regular  ")
        XCTAssertEqual(text.customFontName, "ChosenFont-Regular")
        text.customFontName = "  AnotherFont  "
        XCTAssertEqual(text.customFontName, "AnotherFont")

        let decoder = JSONDecoder()
        let persisted = Data(#"{"fontStyle":"monospaced","customFontName":"  AnotherFont  "}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.Text.self, from: persisted), text)
        let encoded = try JSONEncoder().encode(text)
        XCTAssertEqual(try decoder.decode(ViewerSettings.Text.self, from: encoded), text)
    }

    func testCustomFontNameRejectsBlankControlCharactersAndOversizedUTF8() throws {
        let limit = String(repeating: "한", count: 85) + "A"
        var text = ViewerSettings.Text(customFontName: " \(limit) ")
        XCTAssertEqual(text.customFontName, limit)
        for invalid in ["   ", "Font\u{0000}Name", "\nFont", "Font\u{2028}Name", limit + "B"] {
            text.customFontName = invalid
            XCTAssertNil(text.customFontName)
        }

        let invalid = Data(#"{"customFontName":"Font\u0001Name"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ViewerSettings.Text.self, from: invalid).customFontName)
    }
}
