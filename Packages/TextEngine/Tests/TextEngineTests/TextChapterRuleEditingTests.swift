import Foundation
import XCTest
import TextEngine

final class TextChapterRuleEditingTests: XCTestCase {
    private func titles(_ lines: [String], rules: String) async throws -> [String] {
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let chapters = try await TextChapterDetector.detect(
            fileURL: url, encodingOverride: .utf8, rules: TextChapterRules(parsing: rules)
        )
        return chapters.map(\.title)
    }

    func testNumberDotPresetsKeepNumberedChoicesInTheTextOutOfTheContents() async throws {
        let lines = [
            "3. 이거 게임 아닌 것 같다(2)", "",
            "「14. 만약 피난민을 만난다면 어떻게 하시겠습니까?", "(상대가 셸터의 위치를 모른다고 가정합니다.)」", "",
            "1. 위협요소다. 처리한다.", "", "2. 쫓아낸다.", "", "3. 모른척한다.", "",
            "손가락이 3번으로 향했다.", "", "〈 이거 게임 아닌 것 같다 〉 끝", "",
            "4. 이거 게임 아닌 것 같다(3)", "", "5. 새로운 시작",
        ]
        let builtIn = try await titles(lines, rules: "")
        XCTAssertEqual(builtIn, [])

        let all = try await titles(lines, rules: TextChapterRulePreset.numberDot.rule)
        XCTAssertEqual(all, [
            "3. 이거 게임 아닌 것 같다(2)", "1. 위협요소다. 처리한다.", "2. 쫓아낸다.", "3. 모른척한다.",
            "4. 이거 게임 아닌 것 같다(3)", "5. 새로운 시작",
        ])
        let exceptPeriodEnd = try await titles(lines, rules: TextChapterRulePreset.numberDotExceptPeriodEnd.rule)
        XCTAssertEqual(exceptPeriodEnd, ["3. 이거 게임 아닌 것 같다(2)", "4. 이거 게임 아닌 것 같다(3)", "5. 새로운 시작"])
        let partNumber = try await titles(lines, rules: TextChapterRulePreset.numberDotWithPartNumber.rule)
        XCTAssertEqual(partNumber, ["3. 이거 게임 아닌 것 같다(2)", "4. 이거 게임 아닌 것 같다(3)"])
    }

    func testOtherPresetsFindHeadingsTheBuiltInDetectionMisses() async throws {
        let cases: [(TextChapterRulePreset, heading: String, text: String)] = [
            (.bracketedNumber, "[12] 장 제목", "[주의] 이 줄은 본문이에요"),
            (.hashNumber, "#12 장 제목", "#해시태그 본문"),
            (.numberOnly, "12", "12시에 만나자."),
        ]
        for (preset, heading, text) in cases {
            let lines = [text, "", heading, "", "본문 문장이에요."]
            let builtIn = try await titles(lines, rules: "")
            XCTAssertEqual(builtIn, [], "\(preset)")
            let found = try await titles(lines, rules: preset.rule)
            XCTAssertEqual(found, [heading], "\(preset)")
        }
    }

    func testPastedHeadingSuggestsTheFittingPresetOrNothing() {
        XCTAssertEqual(
            TextChapterRules.suggestion(forHeading: " 3. 이거 게임 아닌 것 같다(2) "),
            .rule(TextChapterRulePreset.numberDotExceptPeriodEnd.rule)
        )
        XCTAssertEqual(TextChapterRules.suggestion(forHeading: "3. 끝."), .rule(TextChapterRulePreset.numberDot.rule))
        XCTAssertEqual(
            TextChapterRules.suggestion(forHeading: "[12] 장 제목"), .rule(TextChapterRulePreset.bracketedNumber.rule)
        )
        XCTAssertEqual(TextChapterRules.suggestion(forHeading: "제3화"), .builtIn)
        XCTAssertEqual(TextChapterRules.suggestion(forHeading: "이거 게임 아닌 것 같다"), .unrecognized)
        XCTAssertEqual(TextChapterRules.suggestion(forHeading: "「14. 만약 피난민을 만난다면 어떻게 하시겠습니까?"), .unrecognized)
        XCTAssertEqual(TextChapterRules.suggestion(forHeading: "  "), .unrecognized)
    }

    func testRuleBuiltFromPastedHeadingFindsSameShapedHeadingsOnly() async throws {
        let cases: [(sample: String, lines: [String], expected: [String])] = [
            (
                "Scene 3: Arrival",
                ["Scene 12: The End", "Scene 4 was quiet.", "Scene 4 was quiet!", "Scenes later"], ["Scene 12: The End"]
            ),
            ("<12화> 장 제목", ["<13화> 다른 제목", "<13화>다른 제목", "<b>강조</b>"], ["<13화> 다른 제목"]),
            ("Scene 3:Arrival", ["Scene 12:Departure", "Scene 4 was quiet!"], ["Scene 12:Departure"]),
            ("<12화>시작", ["<13화>끝", "<b>강조</b>"], ["<13화>끝"]),
            ("<12ch> Arrival", ["<15ch> Departure", "<14code> This is tagged prose!"], ["<15ch> Departure"]),
            ("3화시작", ["4화끝", "본문 문장이에요."], ["4화끝"]),
            ("- 12 -", ["- 7 -", "-7도까지 떨어졌다", "- 7 - 그리고"], ["- 7 -"]),
            ("1, 시작", ["2, 끝", "2. 끝", "2, 끝났다."], ["2, 끝"]),
        ]
        for (sample, lines, expected) in cases {
            guard case .rule(let rule) = TextChapterRules.suggestion(forHeading: sample) else {
                XCTFail("no rule for \(sample)")
                continue
            }
            XCTAssertEqual(TextChapterRules.entries(in: rule), [rule], sample)
            let found = try await titles(lines, rules: rule)
            XCTAssertEqual(found, expected, sample)
        }
    }

    func testHeadingTheScannerDropsInContextGetsARuleRatherThanBuiltIn() async throws {
        let lines = ["Chapter 1 Arrival", "everyone walked to the harbor."]
        let builtIn = try await titles(lines, rules: "")
        XCTAssertEqual(builtIn, [])

        guard case .rule(let rule) = TextChapterRules.suggestion(forHeading: "Chapter 1 Arrival") else {
            return XCTFail("a heading missing from the contents was reported as found automatically")
        }
        let found = try await titles(lines, rules: rule)
        XCTAssertEqual(found, ["Chapter 1 Arrival"])

        // No rule fits a spelled-out number, so the answer must not promise it is always found.
        let spelledOut = try await titles(["Chapter One Arrival", "everyone walked to the harbor."], rules: "")
        XCTAssertEqual(spelledOut, [])
        XCTAssertEqual(TextChapterRules.suggestion(forHeading: "Chapter One Arrival"), .builtInWhenSetApart)
    }

    func testEditingAddsAndRemovesEntriesWithoutDuplicates() {
        let rule = TextChapterRulePreset.numberDot.rule
        let added = TextChapterRules.editing("★, re: ^ACT\\s+", adding: [rule])
        XCTAssertEqual(TextChapterRules.entries(in: added), ["★", "re:^ACT\\s+", rule])
        XCTAssertEqual(TextChapterRules.editing(added, adding: [rule]), added)
        XCTAssertEqual(TextChapterRules.entries(in: TextChapterRules.editing(added, removing: [rule])), ["★", "re:^ACT\\s+"])
    }

    func testHistoryKeepsTheThreeLatestReplacedRulesAcrossStorage() {
        var history = TextChapterRuleHistory()
        history.record(replacing: "", with: "a")
        history.record(replacing: "a", with: "b")
        history.record(replacing: "b", with: "b")
        history.record(replacing: "b", with: "c")
        history.record(replacing: "c", with: "d")
        XCTAssertEqual(history.entries, ["c", "b", "a"])

        // Undoing to "b" takes it off the list and keeps the rules it replaced.
        history.record(replacing: "d", with: "b")
        XCTAssertEqual(history.entries, ["d", "c", "a"])

        XCTAssertEqual(TextChapterRuleHistory(rawValue: history.rawValue)?.entries, ["d", "c", "a"])
    }
}
