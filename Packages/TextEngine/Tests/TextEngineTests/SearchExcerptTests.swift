import XCTest
@testable import TextEngine

final class SearchExcerptTests: XCTestCase {
    private func excerpt(_ context: String, _ match: String) -> SearchExcerpt {
        SearchExcerpt(context, match: (context as NSString).range(of: match))
    }

    func testShowsOnlyTheMatchedSentence() {
        let result = excerpt("…비가 그쳤다. 그는 오래된 등대를 바라보았다. 바다는 조용했고 아무도 말이 없었다…", "등대")
        XCTAssertEqual(result.before, "그는 오래된 ")
        XCTAssertEqual(result.match, "등대")
        XCTAssertEqual(result.after, "를 바라보았다.")
    }

    func testLongSentenceIsCutAtWordsOnBothSides() {
        let context = "아주 먼 옛날 깊은 산속 작은 마을에 살던 소년은 등대 불빛을 따라 며칠 밤낮을 쉬지 않고 걸어서 마침내 낯선 바닷가 도시에 닿았다"
        let result = excerpt(context, "등대")
        XCTAssertTrue(result.before.hasPrefix("…"))
        XCTAssertTrue(result.after.hasSuffix("…"))
        XCTAssertLessThanOrEqual(result.before.count, SearchExcerpt.beforeLimit + 1)
        XCTAssertLessThanOrEqual(result.after.count, SearchExcerpt.afterLimit + 1)
        XCTAssertTrue(context.contains(" " + result.before.dropFirst()))
        XCTAssertTrue(context.contains(result.after.dropLast() + " "))
    }

    func testShortSentenceKeepsFollowingContext() {
        XCTAssertEqual(excerpt("네. 그렇게 하겠습니다. 정말로.", "네").text, "네. 그렇게 하겠습니다.")
    }

    func testDecimalPointsDoNotEndASentence() {
        XCTAssertEqual(excerpt("The value was 3.14 meters today. Next.", "value").text, "The value was 3.14 meters today.")
    }

    func testFullWidthSentencesNeedNoSpace() {
        XCTAssertEqual(excerpt("雨が止んだ。彼は古い灯台をじっと見つめていた。海は静か。", "灯台").text, "彼は古い灯台をじっと見つめていた。")
    }

    func testUnspacedTextStaysBounded() {
        let context = String(repeating: "가", count: 60) + "등대" + String(repeating: "나", count: 60)
        let result = excerpt(context, "등대")
        XCTAssertEqual(result.text, "…" + String(repeating: "가", count: 16) + "등대" + String(repeating: "나", count: 30) + "…")
    }

    func testPageWindowKeepsTheRequestedOccurrence() {
        let page = "등대 하나.\n" + String(repeating: "본문 ", count: 200) + "끝에서 본\n등대 둘. 마지막"
        let range = (page as NSString).range(of: "등대", options: .backwards)
        let result = SearchExcerpt(page: page, match: range)
        XCTAssertEqual(result.match, "등대")
        XCTAssertTrue(result.before.hasSuffix("끝에서 본 "))
        XCTAssertTrue(result.after.hasPrefix(" 둘."))
    }

    func testInvalidRangeKeepsText() {
        let result = SearchExcerpt("짧은 글", match: NSRange(location: 90, length: 2))
        XCTAssertEqual(result.text, "짧은 글")
        XCTAssertEqual(result.match, "")
    }

    func testEngineRangePointsAtTheMatchedOccurrence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "\n  Hit 첫째, 둘째 HIT 그리고\t셋째 \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} hit\n"
        try Data(text.utf8).write(to: url)
        let result = try await TextSearchEngine.search(fileURL: url, query: "hit")
        XCTAssertEqual(result.matches.map { ($0.snippet as NSString).substring(with: $0.matchRange) }, ["Hit", "HIT", "hit"])
        XCTAssertEqual(result.matches.map { SearchExcerpt($0.snippet, match: $0.matchRange).match }, ["Hit", "HIT", "hit"])
        XCTAssertTrue(result.matches[2].matchRange.location > result.matches[1].matchRange.location)
    }
}
