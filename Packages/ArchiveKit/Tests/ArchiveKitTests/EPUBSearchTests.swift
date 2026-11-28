import ArchiveKit
import XCTest

final class EPUBSearchTests: XCTestCase {
    private let texts = [
        "Hello world. HELLO again, hello!",
        "안녕하세요 세계.\n안녕히 가세요.",
        "L'ÉCOLE et l'école.",
    ]

    private func search(_ query: String, maxResults: Int = EPUBSearchEngine.defaultMaxResults) throws -> [EPUBSearchResult] {
        try EPUBSearchEngine.search(
            query, chapterCount: texts.count, chapterTitle: { "Chapter \($0)" },
            chapterText: { self.texts[$0] }, maxResults: maxResults
        )
    }

    func testCaseInsensitiveMatchesWithOccurrenceIndexes() throws {
        let results = try search("hello")
        XCTAssertEqual(results.map(\.id), [0, 1, 2])
        XCTAssertEqual(results.map(\.chapterIndex), [0, 0, 0])
        XCTAssertEqual(results.map(\.occurrenceIndex), [0, 1, 2])
        XCTAssertEqual(results.first?.chapterTitle, "Chapter 0")
        XCTAssertEqual(results.first?.snippet, "Hello world. HELLO again, hello!")
        XCTAssertEqual(try search("école").map(\.occurrenceIndex), [0, 1])
        XCTAssertEqual(try search("  WORLD  ").count, 1)
    }

    func testKoreanQueryAndSingleLineSnippets() throws {
        let results = try search("안녕")
        XCTAssertEqual(results.map(\.chapterIndex), [1, 1])
        XCTAssertEqual(results.map(\.occurrenceIndex), [0, 1])
        XCTAssertEqual(results.map(\.id), [0, 1])
        XCTAssertEqual(results[1].snippet, "안녕하세요 세계. 안녕히 가세요.")
        XCTAssertFalse(results.contains { $0.snippet.contains("\n") })
    }

    func testSnippetKeepsAboutFortyCharactersOfContext() throws {
        let long = String(repeating: "가", count: 100) + "needle" + String(repeating: "나", count: 100)
        let results = try EPUBSearchEngine.search(
            "NEEDLE", chapterCount: 1, chapterTitle: { _ in "t" }, chapterText: { _ in long }
        )
        XCTAssertEqual(results.first?.snippet,
                       "…" + String(repeating: "가", count: 40) + "needle" + String(repeating: "나", count: 40) + "…")
    }

    func testMaxResultsAndEmptyQueries() throws {
        XCTAssertEqual(try search("l", maxResults: 4).count, 4)
        XCTAssertEqual(try search("l", maxResults: 4).map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(try search("hello", maxResults: 0), [])
        XCTAssertEqual(try search(" \n "), [])
        XCTAssertEqual(try search("absent"), [])
    }

    func testSearchStopsWhenCancelledBetweenChapters() async throws {
        let chapterCount = texts.count
        let task = Task { () -> [Int] in
            var read: [Int] = []
            do {
                _ = try EPUBSearchEngine.search("a", chapterCount: chapterCount, chapterTitle: { "\($0)" }, chapterText: {
                    read.append($0)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return "a"
                })
                XCTFail("Cancelled search returned results")
            } catch is CancellationError {}
            return read
        }
        let read = try await task.value
        XCTAssertEqual(read, [0])
    }

    func testSearchesPackageChaptersWithTOCTitlesAndFallbackNames() throws {
        let book = try openEPUB(EPUBFixture.epub2Book())
        let results = try EPUBSearchEngine.search("장", in: book)
        XCTAssertEqual(results.map(\.chapterIndex), [0, 1])
        XCTAssertEqual(results.map(\.chapterTitle), ["1장 시작", "깊은 절"])
        XCTAssertEqual(try EPUBSearchEngine.search("주석", in: book).first?.chapterTitle, "3장")
        XCTAssertEqual(try EPUBSearchEngine.search("왕자", in: book).first?.snippet,
                       "첫 번째 장 옛날 옛적에 어린 왕자가 살았습니다. 그는 작은 별에서 왔습니다.")
    }
}
