import Foundation
import XCTest
import TextEngine

final class TextReflowTests: XCTestCase {
    func testDistributionIgnoresOutlierAndJoinsAtEightyPercentButNotShorter() {
        let full = String(repeating: "a", count: 40)
        let threshold = String(repeating: "b", count: 32)
        let short = String(repeating: "c", count: 31)
        let sentence = String(repeating: "d", count: 39) + "."
        let outlier = String(repeating: "e", count: 150)
        let source = [full, threshold, short, sentence, outlier, full, full, "tail"].joined(separator: "\n")
        let plan = TextReflow.plan(for: .automatic, samples: [source])
        XCTAssertEqual(plan, .hardWrapped(width: 40))
        var units = Array(source.utf16)
        var offsets = (0..<source.utf8.count).map(UInt64.init)
        TextReflow.apply(plan, units: &units, byteOffsets: &offsets)
        XCTAssertEqual(String(decoding: units, as: UTF16.self), "\(full) \(threshold) \(short)\n\(sentence)\n\(outlier) \(full) \(full) tail")
    }

    func testAutomaticPreservesWhenFewerThanHalfTheBreaksLookWrapped() {
        let source = "The rain kept falling all night.\nYou could hear it in the hall.\nIt had not stopped by morning.\nThe day was cold and overcast.\nThe clouds were almost gray\nThe sky cleared that night."
        XCTAssertEqual(TextReflow.plan(for: .automatic, samples: [source]), .preserve)
    }

    func testAutomaticPreservesDeliberatelyShortVerseListsAndDialogue() {
        let samples = [
            "I\nam\nso\nin\nit\nnow",
            "Flour\nSugar\nYeast\nWater\nHoney\nBasil",
            "You go first\nNo you first\nWho’s outside\nOnly the wind\nThen bolt it",
        ]
        for sample in samples {
            XCTAssertEqual(TextReflow.plan(for: .automatic, samples: [sample]), .preserve, sample)
        }
    }

    func testAutomaticFilePlanUsesMiddleAndBackAsWellAsFront() async throws {
        let natural = String(repeating: "This is an intentional line that ends with a full stop.\n", count: 400)
        let wrapped = String(repeating: String(repeating: "a", count: 60) + "\n", count: 1300)
        let url = try waveFile(Array((natural + wrapped).utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let plan = try await TextReflow.plan(for: .automatic, fileURL: url)
        XCTAssertEqual(plan, .hardWrapped(width: 60))
    }

    func testModesPreserveExactSourceMappingForCRLFAndSurrogates() {
        let source = "😀.\r\nB\r\n \r\nC \nD\u{2029}E\n"
        let units = Array(source.utf16)
        let absolute: [UInt64] = [3, 3, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 23, 24]
        var displayedUnits = units
        var offsets = absolute
        TextReflow.apply(TextReflow.plan(for: .original, samples: [source]), units: &displayedUnits, byteOffsets: &offsets)
        XCTAssertEqual(displayedUnits, units)
        XCTAssertEqual(offsets, absolute)

        TextReflow.apply(TextReflow.plan(for: .removeBreaks, samples: [source]), units: &displayedUnits, byteOffsets: &offsets)
        XCTAssertEqual(String(decoding: displayedUnits, as: UTF16.self), "😀. B\r\n \r\nC D\u{2029}E\n")
        XCTAssertEqual(offsets, [3, 3, 7, 9, 10, 11, 12, 13, 14, 15, 16, 17, 19, 20, 23, 24])
        XCTAssertEqual(displayedUnits.count, offsets.count)
    }

    func testJoinOmitsSpaceBetweenUnspacedCJKScalarsButKeepsHangulAndLatinSpaces() {
        func joined(_ source: String) -> String {
            var units = Array(source.utf16)
            var offsets = units.indices.map(UInt64.init)
            TextReflow.apply(.removeBreaks, units: &units, byteOffsets: &offsets)
            XCTAssertEqual(units.count, offsets.count)
            return String(decoding: units, as: UTF16.self)
        }
        XCTAssertEqual(joined("漢字\n世界"), "漢字世界")
        XCTAssertEqual(joined("ひらがな、\nカタカナ"), "ひらがな、カタカナ")
        XCTAssertEqual(joined("𠀀\n𠀁"), "𠀀𠀁")
        XCTAssertEqual(joined("안녕\n하세요"), "안녕 하세요")
        XCTAssertEqual(joined("hello\nworld"), "hello world")
        XCTAssertEqual(joined("漢字\nword"), "漢字 word")
    }
}
