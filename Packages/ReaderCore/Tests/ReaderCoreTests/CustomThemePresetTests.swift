import Foundation
import ReaderCore
import XCTest

final class CustomThemePresetTests: XCTestCase {
    private let createdAt = Date(timeIntervalSinceReferenceDate: 10)

    func testPresetCRUDPreservesIdentityOrderAndOriginalValues() throws {
        let preset = CustomThemePreset(name: "  Even\u{0}ing  ", colors: .default, createdAt: createdAt)
        let other = CustomThemePreset(name: "Other", colors: .default, createdAt: createdAt)
        let original = try CustomThemePreset.adding(preset, to: [])
        let appended = try CustomThemePreset.adding(other, to: original)
        let renamedAt = createdAt.addingTimeInterval(10)
        let renamed = try CustomThemePreset.renaming(preset.id, to: "  Night ", in: appended, at: renamedAt)
        XCTAssertEqual(original.map(\.name), ["Evening"])
        XCTAssertEqual(renamed.map(\.name), ["Night", "Other"])
        XCTAssertEqual(renamed[0].updatedAt, renamedAt)
        let colors = CustomThemeColors(backgroundHex: "#000", textHex: "#abc")
        let recoloredAt = renamedAt.addingTimeInterval(10)
        let updated = try CustomThemePreset.updatingColors(preset.id, to: colors, in: renamed, at: recoloredAt)
        XCTAssertEqual(updated, [
            CustomThemePreset(id: preset.id, name: "Night", colors: colors, createdAt: createdAt, updatedAt: recoloredAt),
            other,
        ])
        XCTAssertEqual(try CustomThemePreset.deleting(preset.id, from: updated), [other])
    }

    func testPresetLimitsDuplicateAndMissingIDs() {
        let full = (0..<12).map { CustomThemePreset(name: "\($0)", colors: .default, createdAt: createdAt) }
        let new = CustomThemePreset(name: "New", colors: .default, createdAt: createdAt)
        XCTAssertThrowsError(try CustomThemePreset.adding(new, to: full)) {
            XCTAssertEqual($0 as? CustomThemePreset.EditError, .limitReached)
        }
        XCTAssertThrowsError(try CustomThemePreset.adding(full[0], to: [full[0]])) {
            XCTAssertEqual($0 as? CustomThemePreset.EditError, .duplicateID(full[0].id))
        }
        XCTAssertThrowsError(try CustomThemePreset.deleting(new.id, from: full)) {
            XCTAssertEqual($0 as? CustomThemePreset.EditError, .notFound(new.id))
        }
    }

    func testNamesNormalizeWhenCreatedOrReadFromJSON() throws {
        XCTAssertEqual(CustomThemePreset.normalizedName(" \n "), "내 설정")
        let id = UUID()
        let name = String(repeating: "한", count: 32)
        let data = Data("""
            {"id":"\(id.uuidString)","name":"  \(name)  ","colors":{},"createdAt":10}
            """.utf8)
        let decoded = try JSONDecoder().decode(CustomThemePreset.self, from: data)
        XCTAssertEqual(decoded.name, String(repeating: "한", count: 30))
        XCTAssertEqual(decoded.updatedAt, createdAt)
    }
}
