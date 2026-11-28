import Foundation
import ReaderCore
import XCTest

final class HardwareInputSettingsTests: XCTestCase {
    private typealias HardwareInput = ViewerSettings.HardwareInput

    func testDefaultsAreAllOff() {
        let input = HardwareInput()
        XCTAssertFalse(input.volumeKeysTurnPages)
        XCTAssertFalse(input.volumeKeysInverted)
        XCTAssertFalse(input.gamepadEnabled)
        XCTAssertFalse(input.backTapEnabled)
        XCTAssertEqual(input.backTapSensitivity, .medium)
        XCTAssertEqual(input.gamepadMapping, HardwareInput.defaultGamepadMapping)
        XCTAssertEqual(ViewerSettings().hardwareInput, input)
    }

    func testLegacySettingsWithoutTheKeyDecodeToDefaults() throws {
        let legacy = Data(#"{"theme":"dark","reader":{},"text":{"fontSize":20}}"#.utf8)
        let settings = try JSONDecoder().decode(ViewerSettings.self, from: legacy)
        XCTAssertEqual(settings.theme, .dark)
        XCTAssertEqual(settings.hardwareInput, HardwareInput())
    }

    func testRoundTrip() throws {
        var settings = ViewerSettings()
        settings.hardwareInput = HardwareInput(
            volumeKeysTurnPages: true, volumeKeysInverted: true, gamepadEnabled: true,
            gamepadMapping: [.buttonA: .toggleTTS, .dpadLeft: .nextPage],
            backTapEnabled: true, backTapSensitivity: .high, backTapCommand: .toggleDimScreen
        )
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(ViewerSettings.self, from: data), settings)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let input = try XCTUnwrap(object["hardwareInput"] as? [String: Any])
        // The mapping stays a readable JSON object.
        XCTAssertEqual(input["gamepadMapping"] as? [String: String], ["buttonA": "toggleTTS", "dpadLeft": "nextPage"])
    }

    func testEmptyMappingIsKeptAndUnknownEntriesAreDropped() throws {
        var input = HardwareInput()
        input.gamepadMapping = [:]
        XCTAssertEqual(try JSONDecoder().decode(HardwareInput.self, from: JSONEncoder().encode(input)).gamepadMapping, [:])

        let json = #"{"gamepadEnabled":true,"gamepadMapping":{"buttonA":"nextPage","turbo":"nextPage","buttonB":"explode","buttonX":7}}"#
        let decoded = try JSONDecoder().decode(HardwareInput.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.gamepadEnabled)
        XCTAssertEqual(decoded.gamepadMapping, [.buttonA: .nextPage])
    }

    func testWrongTypesFallBackPerField() throws {
        let json = """
            {"hardwareInput":{"volumeKeysTurnPages":"yes","gamepadEnabled":true,"backTapSensitivity":"extreme",
             "backTapCommand":42,"bonjourRemoteEnabled":true,"gamepadMapping":"none"}}
            """
        let input = try JSONDecoder().decode(ViewerSettings.self, from: Data(json.utf8)).hardwareInput
        XCTAssertFalse(input.volumeKeysTurnPages)
        XCTAssertTrue(input.gamepadEnabled)
        XCTAssertEqual(input.backTapSensitivity, .medium)
        XCTAssertEqual(input.backTapCommand, .nextPage)
        XCTAssertEqual(input.gamepadMapping, HardwareInput.defaultGamepadMapping)

        let broken = try JSONDecoder().decode(ViewerSettings.self, from: Data(#"{"theme":"sepia","hardwareInput":7}"#.utf8))
        XCTAssertEqual(broken.hardwareInput, HardwareInput())
    }

    func testSyncedRemoteOptInIsIgnored() throws {
        // Remote control is allowed per device; a synced or restored opt-in must not switch it on.
        let json = #"{"hardwareInput":{"gamepadEnabled":true,"bonjourRemoteEnabled":true}}"#
        let settings = try JSONDecoder().decode(ViewerSettings.self, from: Data(json.utf8))
        XCTAssertTrue(settings.hardwareInput.gamepadEnabled)
        let encoded = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        XCTAssertFalse(encoded.contains("bonjourRemoteEnabled"))
    }

    func testGamepadLeftRightFollowTheReadingDirection() {
        let input = HardwareInput()
        XCTAssertEqual(input.command(for: .dpadLeft, rightToLeft: false), .previousPage)
        XCTAssertEqual(input.command(for: .dpadLeft, rightToLeft: true), .nextPage)
        XCTAssertEqual(input.command(for: .dpadRight, rightToLeft: true), .previousPage)
        // Up/down, shoulders and face buttons keep their meaning.
        XCTAssertEqual(input.command(for: .dpadDown, rightToLeft: true), .nextPage)
        XCTAssertEqual(input.command(for: .rightShoulder, rightToLeft: true), .nextPage)
        XCTAssertEqual(input.command(for: .buttonY, rightToLeft: true), .toggleTTS)
        var unmapped = input
        unmapped.gamepadMapping[.buttonX] = nil
        XCTAssertNil(unmapped.command(for: .buttonX, rightToLeft: false))
    }

    func testVolumeKeyDirection() {
        var input = HardwareInput()
        XCTAssertEqual(input.volumeCommand(louder: true), .previousPage)
        XCTAssertEqual(input.volumeCommand(louder: false), .nextPage)
        input.volumeKeysInverted = true
        XCTAssertEqual(input.volumeCommand(louder: true), .nextPage)
        XCTAssertEqual(input.volumeCommand(louder: false), .previousPage)
    }
}
