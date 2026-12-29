@testable import ArchiveKit
import Foundation
import XCTest

final class EPUBSearchTests: XCTestCase {
    private let texts = [
        "Hello world. HELLO again, hello!",
        "안녕하세요 세계.\n안녕히 가세요.",
        "L'ÉCOLE et l'école.",
    ]

    func testMatchProgressUsesNormalizedUTF16AndRestartsInEachChapter() throws {
        let results = try EPUBSearchEngine.search(
            "등", chapterCount: 2, chapterTitle: { _ in "책" },
            chapterText: { $0 == 0 ? "등🌙등".decomposedStringWithCanonicalMapping : "가등나" }
        )
        XCTAssertEqual(results.compactMap(\.chapterProgress), [0, 1, 0.5])
        XCTAssertEqual(results.map(\.occurrenceIndex), [0, 1, 0])
    }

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

    func testCheckpointStopsBeforeLoadingAnUnapprovedChapter() async throws {
        enum Paused: Error { case stop }
        var loaded: [Int] = []
        do {
            _ = try await EPUBSearchEngine.search(
                "needle", chapterCount: 3, chapterTitle: { "Chapter \($0)" },
                chapterText: { index in
                    loaded.append(index)
                    return index == 0 ? "Introduction" : "Needle"
                },
                maxResults: 3, beforeChapter: { if $0 == 1 { throw Paused.stop } }
            )
            XCTFail("Search ignored the chapter checkpoint")
        } catch Paused.stop {}
        XCTAssertEqual(loaded, [0])
    }

    func testConvertedSearchDoesNotLoadAnotherChapterAfterReachingTheCap() async throws {
        enum UnexpectedRead: Error { case afterCap }
        let source = ConvertedChapterSource(count: 2) { index in
            guard index == 0 else { throw UnexpectedRead.afterCap }
            return ConvertedBook.Chapter(title: "Entrance", body: "<p>First lighthouse</p>")
        }
        let matches = try await EPUBSearchEngine.search("lighthouse", in: source, maxResults: 1, beforeChapter: { _ in })
        XCTAssertEqual(matches.map(\.snippet), ["First lighthouse"])
    }

    func testSearchesPackageChaptersWithTOCTitlesAndFallbackNames() throws {
        let book = try openEPUB(EPUBFixture.epub2Book())
        let results = try EPUBSearchEngine.search("장", in: book)
        XCTAssertEqual(results.map(\.chapterIndex), [0, 1])
        XCTAssertEqual(results.map(\.chapterTitle), ["1장 시작", "깊은 절"])
        XCTAssertEqual(try EPUBSearchEngine.search("주석", in: book).first?.chapterTitle, "챕터 3")
        XCTAssertEqual(try EPUBSearchEngine.search("왕자", in: book).first?.snippet,
                       "첫 번째 장 옛날 옛적에 어린 왕자가 살았습니다. 그는 작은 별에서 왔습니다.")
    }

    func testRepeatedPackageSearchesPreserveSnippetsAndLocators() async throws {
        let prefix = String(repeating: "가", count: 50)
        let files = EPUBFixture.epub2Book().map { file in
            switch file.name {
            case "OEBPS/ch1.xhtml":
                return EPUBFixture.File(file.name, EPUBFixture.xhtml("<p>\(prefix) 😀 E\u{0301}COLE 한글 école</p>"))
            case "OEBPS/ch2.xhtml":
                return EPUBFixture.File(file.name, EPUBFixture.xhtml(""))
            case "OEBPS/notes.xhtml":
                return EPUBFixture.File(file.name, EPUBFixture.xhtml("<p>Another École 한글</p>"))
            default:
                return file
            }
        }
        let book = try openEPUB(files)
        let first = try EPUBSearchEngine.search("école", in: book)
        XCTAssertEqual(first.map(\.chapterIndex), [0, 0, 2])
        XCTAssertEqual(first.map(\.occurrenceIndex), [0, 1, 0])
        XCTAssertTrue(first.first?.snippet.hasPrefix("…") == true)
        XCTAssertTrue(first.first?.snippet.contains("😀 ÉCOLE") == true)

        for query in ["한글", "absent", "e\u{0301}cole", "ÉCOLE"] {
            let expected = try EPUBSearchEngine.search(
                query, chapterCount: book.chapters.count,
                chapterTitle: { book.chapters[$0].title ?? "챕터 \($0 + 1)" },
                chapterText: { try book.chapterText(at: $0) }
            )
            XCTAssertEqual(try EPUBSearchEngine.search(query, in: book), expected)
            var visited: [Int] = []
            let repeated = try await EPUBSearchEngine.search(query, in: book, beforeChapter: { visited.append($0) })
            XCTAssertEqual(repeated, expected)
            XCTAssertEqual(visited, [0, 1, 2])
        }
        XCTAssertEqual(try EPUBSearchEngine.search("école", in: book), first)
        XCTAssertEqual(try EPUBSearchEngine.search("한글", in: book).map(\.chapterIndex), [0, 2])

        enum Checkpoint: Error { case expired }
        var visited: [Int] = []
        do {
            _ = try await EPUBSearchEngine.search("école", in: book, beforeChapter: { index in
                visited.append(index)
                if index == 1 { throw Checkpoint.expired }
            })
            XCTFail("Search ignored the checkpoint for a cached chapter")
        } catch Checkpoint.expired {}
        XCTAssertEqual(visited, [0, 1])
    }

    func testWarmPackageSearchStillValidatesTheZipChecksum() throws {
        let files = EPUBFixture.epub2Book().map { file in
            file.name == "OEBPS/ch1.xhtml"
                ? EPUBFixture.File(file.name, EPUBFixture.xhtml("<p>Original marker</p>"), stored: true)
                : file
        }
        let url = try epubURL(files)
        let book = try EPUBParser.open(fileURL: url)
        XCTAssertEqual(try EPUBSearchEngine.search("Original marker", in: book).map(\.chapterIndex), [0])

        let bytes = try Data(contentsOf: url)
        let marker = try XCTUnwrap(bytes.range(of: Data("Original marker".utf8)))
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(marker.lowerBound))
        try file.write(contentsOf: Data("Modified marker".utf8))
        assertEPUBError(try EPUBSearchEngine.search("Original marker", in: book), .read(.checksumMismatch))
    }

    func testSearchFindsTextPastFourMillionCharactersInAChapter() throws {
        let files = EPUBFixture.epub2Book()
        let body = Data(("<html><body><p>" + String(repeating: "a", count: 4_000_001) +
                         "</p><p>late lighthouse</p></body></html>").utf8)
        let records = files.map { file in
            InMemoryArchive.Record(
                entry: ArchiveEntry(path: file.name, kind: .file),
                bytes: file.name == "OEBPS/ch2.xhtml" ? body : file.data
            )
        }
        let book = try EPUBParser.parse(archive: InMemoryArchive(entries: records, limits: .epubBook))
        let hits = try EPUBSearchEngine.search("lighthouse", in: book)
        XCTAssertEqual(hits.map(\.chapterIndex), [1])
        XCTAssertEqual(hits.map(\.occurrenceIndex), [0])
        XCTAssertTrue(hits.first?.snippet.hasSuffix("late lighthouse") == true)
    }

    func testOccurrencesUseTheReadersLengthPreservingScalarLowercase() throws {
        let hits = try EPUBSearchEngine.search(
            "σ", chapterCount: 1, chapterTitle: { _ in "" },
            chapterText: { _ in "ς " + String(repeating: "a", count: 90) + " Σ " + String(repeating: "b", count: 90) + " σ" }
        )
        XCTAssertEqual(hits.map(\.occurrenceIndex), [0, 1])
        XCTAssertTrue(hits.first?.snippet.contains("Σ") == true)
        XCTAssertTrue(hits.last?.snippet.hasSuffix("σ") == true)
    }
}
