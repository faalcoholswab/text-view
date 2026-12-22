import XCTest
@testable import ArchiveKit

final class EPUBSearchExcerptTests: XCTestCase {
    func testRangePointsAtTheMatchAfterWhitespaceIsCollapsed() throws {
        let text = "  처음 \n\n 등대  이야기\t" + String(repeating: "본문 ", count: 30) + "\n다시   등대 끝  "
        let results = try EPUBSearchEngine.search(
            "등대", chapterCount: 1, chapterTitle: { _ in "" }, chapterText: { _ in text }
        )
        XCTAssertEqual(results.count, 2)
        for result in results {
            XCTAssertEqual((result.snippet as NSString).substring(with: result.matchRange), "등대")
        }
        XCTAssertTrue(results[0].snippet.hasPrefix("처음 등대 이야기 본문"))
        XCTAssertTrue(results[1].snippet.hasSuffix("다시 등대 끝"))
    }

    func testReportsEveryChapterReadInTheFormItIsCompared() async throws {
        let chapters = ["Alpha 하나", "BETA 둘"]
        var next = 0
        let source = ConvertedChapterSource(next: {
            guard next < chapters.count else { return nil }
            defer { next += 1 }
            return ConvertedBook.Chapter(title: "", body: "<p>\(chapters[next])</p>")
        })
        var seen: [String] = []
        let results = try await EPUBSearchEngine.search(
            "없는말", in: source, maxResults: 5, didReadChapter: { seen.append($0) }, beforeChapter: { _ in }
        )
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(seen.count, 2)
        XCTAssertTrue(seen[1].contains(try EPUBSearchEngine.foldedQuery("Beta 둘")))
    }
}
