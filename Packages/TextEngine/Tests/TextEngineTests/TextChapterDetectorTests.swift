import Foundation
import XCTest
import TextEngine

final class TextChapterDetectorTests: XCTestCase {
    func testStreamsMultilingualHeadingsAndReportsOffsetsAcrossCRLFSplit() async throws {
        let lines: [(source: String, title: String?, depth: Int, separator: String)] = [
            ("   제1화 서막", "제1화 서막", 0, "\r\n"),
            ("제2권", "제2권", 0, "\r"),
            ("3장 새로운 세계", "3장 새로운 세계", 0, "\n"),
            ("第十二話　旅の始まり", "第十二話　旅の始まり", 0, "\r\n"),
            ("第３卷", "第３卷", 0, "\n"),
            ("Chapter Twenty-One: Home", "Chapter Twenty-One: Home", 0, "\n"),
            ("Part IV — Next", "Part IV — Next", 0, "\n"),
            ("Book 2", "Book 2", 0, "\n"),
            ("Prologue", "Prologue", 0, "\n"),
            ("=== A title ===", "A title", 0, "\n"),
            ("### A nested title ###", "A nested title", 2, "\r\n"),
            ("Epilogue: Home again", "Epilogue: Home again", 0, "")
        ]
        for (encoding, bom) in [(String.Encoding.utf8, [UInt8(0xEF), 0xBB, 0xBF]),
                                (.utf16BigEndian, [0xFE, 0xFF])] {
            var bytes = bom
            var expectedOffsets: [UInt64] = []
            for line in lines {
                if line.title != nil { expectedOffsets.append(UInt64(bytes.count)) }
                bytes += try XCTUnwrap((line.source + line.separator).data(using: encoding))
            }
            let url = try waveFile(bytes)
            defer { try? FileManager.default.removeItem(at: url) }
            let found = try await TextChapterDetector.detect(fileURL: url, chunkSize: 1)
            XCTAssertEqual(found.map(\.title), lines.compactMap(\.title))
            XCTAssertEqual(found.map(\.byteOffset), expectedOffsets)
            XCTAssertEqual(found.map(\.depth), lines.map(\.depth))
        }
    }

    func testRejectsDialogueSubstringsAndOverlongHeadingsThenResumes() async throws {
        let lines = [
            "\"Chapter One: Foo\"", "  「第2章 こんにちは」", "— 제3화로 가세요",
            "Chapter One is the only part I liked.", "Book of recipes", "In Chapter 7 we met",
            "제3화부터 읽으세요", "#hashtag", "### ###", "======",
            "Chapter 8: " + String(repeating: "a", count: 10_000), "# Final"
        ]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let found = try await TextChapterDetector.detect(fileURL: url, chunkSize: 128)
        XCTAssertEqual(found.map(\.title), ["Final"])
        XCTAssertEqual(found.first?.byteOffset, UInt64(lines.dropLast().joined(separator: "\n").utf8.count + 1))
    }

    func testEastAsianUnitsRequireTheMatchingOrdinalMarkerAndABoundary() async throws {
        let headings = [
            "제 １２ 막: 새 출발", "7화 — 귀환", "제3절", "[ 8화 ]: 편지",
            "第九巻：帰還", "第两节：归来", "第十二话", "제\u{0085}4장: 여정",
        ]
        let nonHeadings = [
            "2권: 주문 내역", "3회: 이용 횟수", "三章：正文", "제2章: 혼합 표기",
            "第2화: 혼합 표기", "제2권을 샀다", "第3章では", "제1234567화", "\u{0085}2장 더 필요했다",
        ]
        let source = (headings + nonHeadings).joined(separator: "\n\n")
        let url = try waveFile(Array(source.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let found = try await TextChapterDetector.detect(fileURL: url, chunkSize: 7)
        XCTAssertEqual(found.map(\.title), headings)
    }

    func testUnicodeSeparatorsAdvanceChapterByteOffsetsAcrossChunkSplits() async throws {
        let text = "😀text\u{2028}# One\u{2029}# Two"
        var gb18030: [UInt8] = [0x94, 0x39, 0xFC, 0x36]
        gb18030.append(contentsOf: "text".utf8)
        gb18030.append(contentsOf: [0x81, 0x36, 0xA6, 0x35])
        gb18030.append(contentsOf: "# One".utf8)
        gb18030.append(contentsOf: [0x81, 0x36, 0xA6, 0x36])
        gb18030.append(contentsOf: "# Two".utf8)
        let samples: [(TextEncodingKind, [UInt8], [UInt64])] = [
            (.utf8, Array(text.utf8), [11, 19]),
            (.utf16LE, Array(try XCTUnwrap(text.data(using: .utf16LittleEndian))), [14, 26]),
            (.utf32BE, Array(try XCTUnwrap(text.data(using: .utf32BigEndian))), [24, 48]),
            (.gb18030, gb18030, [12, 21]),
        ]
        for (encoding, bytes, offsets) in samples {
            let url = try waveFile(bytes)
            defer { try? FileManager.default.removeItem(at: url) }
            for chunkSize in [1, 7, 1024] {
                let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: encoding, chunkSize: chunkSize)
                XCTAssertEqual(chapters.map(\.title), ["One", "Two"], "\(encoding), chunk size \(chunkSize)")
                XCTAssertEqual(chapters.map(\.byteOffset), offsets, "\(encoding), chunk size \(chunkSize)")
            }
        }
    }

    func testNumberedHeadingsRejectUndelimitedProseButKeepTitles() async throws {
        let lines = [
            "I opened the book",
            "Chapter One was the first thing I read",
            "Chapter 2 was better",
            "Chapter 3 I could barely read the first few pages",
            "Chapter Four The Arrival",
            "Chapter Five: The Night We Reached the Overlook",
            "제6장 달빛 아래",
        ]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let chapters = try await TextChapterDetector.detect(fileURL: url, chunkSize: 11)
        XCTAssertEqual(chapters.map(\.title), Array(lines.suffix(3)))
    }

    func testUndelimitedTitlesUseNeighboringLinesAcrossChunkSplits() async throws {
        let title = "Chapter Seven From the City to the Sea"
        let lines = [
            "Chapter Two began at dawn", "", "A body paragraph.",
            "Chapter Three The Long Road",
            "was still covered in snow",
            "", title, "The sea was calm.",
            "Chapter Eight Beyond the Hills and the Valley",
            "They saw rain.", "Chapter Nine A Light on the Far Side of the River", "  ",
            "The light went out.",
        ]
        let source = lines.joined(separator: "\r\n")
        let url = try waveFile(Array(source.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let preceding = lines.prefix(6).joined(separator: "\r\n") + "\r\n"
        for chunkSize in [1, 14, 1024] {
            let chapters = try await TextChapterDetector.detect(fileURL: url, chunkSize: chunkSize)
            XCTAssertEqual(chapters.map(\.title), [title, lines[10]], "chunk size \(chunkSize)")
            XCTAssertEqual(chapters.first?.byteOffset, UInt64(preceding.utf8.count))
        }
    }

    func testDetectsWebNovelAndEnglishHeadingFormatsWithOrWithoutTitles() async throws {
        let headings = [
            "Ep.1", "Ep. 1: A New Start", "EP 01 The Crossing", "Episode 1", "Episode 2 — Arrival",
            "Ch.1", "Ch 1 The Gate", "Chapter 1", "Part 1 - Prologue", "Vol. 1", "Vol. 2 Return",
            "외전", "번외 달밤", "프롤로그: 서막", "에필로그", "[1화]", "[2화] 새 출발",
            "001화 첫 만남", "1화",
        ]
        let url = try waveFile(Array(headings.joined(separator: "\r\n\r\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8, chunkSize: 7)
        XCTAssertEqual(chapters.map(\.title), headings)
        XCTAssertTrue(chapters.allSatisfy { $0.depth == 0 })
    }

    func testWebNovelHeadingGuardsRejectProseDialogueAndWrappedTitles() async throws {
        let lines = [
            "Body text.",
            "Part of the plan", "Episode was a surprise", "외전이 나왔다", "프롤로그부터 읽었다",
            "Ep.1 was the only episode I liked", "Ep.2, or the next one", "Ch 1 starts here",
            "Vol. 3 The story ends.", "번외 오늘 이야기가 끝났다.", "Episode 1234567",
            "“Ep.3 At the Gate”", "— [1화] 달밤", "「외전」",
            "Episode 4 A Long Title on a Line Between Two Paragraphs",
            "Body text.",
            "Ch.5 The Road",
            "was too narrow.",
            "Ep.6: " + String(repeating: "a", count: 115),
            "[7화] 다시 시작",
        ]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8, chunkSize: 13)
        XCTAssertEqual(chapters.map(\.title), ["[7화] 다시 시작"])
    }

    func testCustomPrefixesMatchFromStartCaseInsensitivelyWithoutNumbers() async throws {
        let lines = [
            "We found a Scene", "   scene: The Gate  ", "외전기록", "  ★별빛 ",
            "Not Ep. after all", "\tEP. Without a number", "Chapter 2",
        ]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let builtIn = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8)
        XCTAssertEqual(builtIn.map(\.title), ["Chapter 2"])

        let rules = TextChapterRules(parsing: " , Scene,\r\n 외전 \n★, Ep. , ")
        let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8, chunkSize: 1, rules: rules)
        XCTAssertEqual(chapters.map(\.title), ["scene: The Gate", "외전기록", "★별빛", "EP. Without a number", "Chapter 2"])
        XCTAssertEqual(chapters.first?.byteOffset, UInt64("We found a Scene\n".utf8.count))
    }

    func testCustomRegexesSearchTheTrimmedLineAndHonorAnchors() async throws {
        let lines = ["  ACT ∙ Finale  ", "See ACT ∙ Finale", "act ∙ Finale", "Story [interlude]", "unmatched"]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let rules = TextChapterRules(parsing: #" re:^ACT ∙ \p{L}+$,re:\[interlude\] "#)
        let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8, rules: rules)
        XCTAssertEqual(chapters.map(\.title), ["ACT ∙ Finale", "Story [interlude]"])
    }

    func testInvalidAndEmptyRegexEntriesDoNotBecomeKeywordsOrBlockValidRules() async throws {
        let lines = ["re:[ not a valid pattern", "plain text", "Bridge", "★Intermission"]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let rules = TextChapterRules(parsing: "re:[, re:  , Bridge\nre:^★")
        let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8, rules: rules)
        XCTAssertEqual(chapters.map(\.title), ["Bridge", "★Intermission"])
    }

    func testCustomRulesStillRejectOverlongAndQuotedLines() async throws {
        let prefixAtLimit = "★" + String(repeating: "😀", count: 59) + "!"
        let lines = [
            "“Scene Something”", "— ACT", "   Scene " + String(repeating: "a", count: 112),
            "ACT " + String(repeating: "😀", count: 59), prefixAtLimit, "ACT",
        ]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let rules = TextChapterRules(parsing: "Scene, ★, re:ACT")
        let chapters = try await TextChapterDetector.detect(fileURL: url, encodingOverride: .utf8, chunkSize: 8, rules: rules)
        XCTAssertEqual(chapters.map(\.title), [prefixAtLimit, "ACT"])
    }

    func testSlowRegexIsDroppedForTheRestOfTheScanAndReported() async throws {
        // Each of these lines makes `^(a+)+$` backtrack exponentially before it fails.
        let slowLine = String(repeating: "a", count: 22) + "!"
        let lines = ["aaa", "ACT One"] + Array(repeating: slowLine, count: 200) + ["aaaa", "ACT Two", "Chapter 3"]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let rules = TextChapterRules(parsing: "re:^(a+)+$, re:^ACT")
        let result = try await TextChapterDetector.detection(
            fileURL: url, encodingOverride: .utf8, rules: rules, regexBudget: .milliseconds(20)
        )
        XCTAssertEqual(result.slowRules, ["re:^(a+)+$"])
        // Its match before the drop stays; after it only the other rules and the built-in ones apply.
        XCTAssertEqual(result.chapters.map(\.title), ["aaa", "ACT One", "ACT Two", "Chapter 3"])
    }

    func testFastRegexesStayWithinTheDefaultScanBudget() async throws {
        let lines = (1...2_000).map { $0.isMultiple(of: 500) ? "ACT \($0)" : "Plain line number \($0) of the story." }
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await TextChapterDetector.detection(
            fileURL: url, encodingOverride: .utf8, rules: TextChapterRules(parsing: #"re:^ACT\s+\d+$"#)
        )
        XCTAssertEqual(result.slowRules, [])
        XCTAssertEqual(result.chapters.map(\.title), ["ACT 500", "ACT 1000", "ACT 1500", "ACT 2000"])
    }

    func testScanBudgetGrowsWithTheLinesARuleIsTriedOn() async throws {
        // A long hard-wrapped novel: the fixed part of the budget alone is far too small for this
        // many lines, but an ordinary rule stays within its per-line allowance to the very end.
        let lines = (1...30_000).map { $0.isMultiple(of: 10_000) ? "\($0 / 10_000). 장 제목" : "평범한 본문 줄 \($0)" }
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await TextChapterDetector.detection(
            fileURL: url, encodingOverride: .utf8, rules: TextChapterRules(parsing: #"re:^\d+\.\s"#),
            regexBudget: .microseconds(1), regexLineAllowance: .milliseconds(1)
        )
        XCTAssertEqual(result.slowRules, [])
        XCTAssertEqual(result.chapters.map(\.title), ["1. 장 제목", "2. 장 제목", "3. 장 제목"])
    }

    func testSlowRegexIsStillDroppedWithThePerLineAllowance() async throws {
        let slowLine = String(repeating: "a", count: 22) + "!"
        let lines = Array(repeating: slowLine, count: 400) + ["aaaa"]
        let url = try waveFile(Array(lines.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await TextChapterDetector.detection(
            fileURL: url, encodingOverride: .utf8, rules: TextChapterRules(parsing: "re:^(a+)+$"),
            regexBudget: .milliseconds(20)
        )
        XCTAssertEqual(result.slowRules, ["re:^(a+)+$"])
        XCTAssertEqual(result.chapters.map(\.title), [])
    }

    func testCancellationThrowsWithoutPublishingChapters() async throws {
        let url = try waveFile(Array("# Heading".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextChapterDetector.detect(fileURL: url)
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
    }
}
