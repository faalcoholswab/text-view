import Foundation
import XCTest
@testable import TextEngine

final class TextSearchSessionTests: XCTestCase {
    private func temporaryFile(_ data: Data) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file, options: .atomic)
        addTeardownBlock { try FileManager.default.removeItem(at: file) }
        return file
    }

    private func compare(
        _ session: TextSearchSession, _ file: URL, _ query: String, limit: Int = 501,
        encoding: TextEncodingKind = .utf8, at test: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let result = try await session.search(fileURL: file, query: query, encodingOverride: encoding, maxResults: limit)
        let reference = try await TextSearchEngine.search(
            fileURL: file, query: query, encodingOverride: encoding, maxResults: limit, chunkSize: 4093
        )
        XCTAssertEqual(result.matches.count, reference.matches.count, query, file: test, line: line)
        XCTAssertEqual(result.isTruncated, reference.isTruncated, query, file: test, line: line)
        for (actual, expected) in zip(result.matches, reference.matches) {
            guard actual == expected && actual.snippet.utf8.elementsEqual(expected.snippet.utf8) else {
                return XCTFail("\(query): \(actual) != \(expected)", file: test, line: line)
            }
        }
    }

    func testEveryModernHangulSyllableHasTheSameBoundariesDecomposedOrPartlyComposed() {
        var boundary = NormalizationBoundary()
        for value in UInt32(0xAC00)...0xD7A3 {
            let syllable = value - 0xAC00
            let tail = syllable % 28
            XCTAssertTrue(boundary.startsUnit(Unicode.Scalar(0x1100 + syllable / 588)!))
            XCTAssertFalse(boundary.startsUnit(Unicode.Scalar(0x1161 + (syllable % 588) / 28)!))
            if tail != 0 {
                XCTAssertFalse(boundary.startsUnit(Unicode.Scalar(0x11A7 + tail)!))
                XCTAssertTrue(boundary.startsUnit(Unicode.Scalar(value - tail)!))
                XCTAssertFalse(boundary.startsUnit(Unicode.Scalar(0x11A7 + tail)!))
            }
            XCTAssertTrue(boundary.startsUnit(Unicode.Scalar(value)!))
            XCTAssertFalse(boundary.startsUnit("\u{301}"))
            XCTAssertTrue(boundary.startsUnit("\u{11A8}"))
        }
    }

    func testSimpleFirstQueryUsesTheSameFoldingAndOffsetsAcrossChunkSplits() async throws {
        for value in UInt32(0x2010)...0x2029 {
            let scalar = Unicode.Scalar(value)!
            XCTAssertEqual(canonicalFold(String(scalar)).unicodeScalars.map(\.value), [value])
        }
        var text = "\u{FEFF}첫 문장 — The beginning\r\n"
        for i in 0..<1050 {
            text += String(repeating: "빛", count: 21 + i % 7) + " A simple line… "
            if i.isMultiple(of: 99) { text += "가을 하늘과 海岸의 등대 “Morning”" }
            text += ["\r", "\n", "\r\n"][i % 3]
        }
        text += "마지막 — The End"
        let file = try temporaryFile(Data(text.utf8))
        let reader = try FileTextChunkLoader(fileURL: file, encodingOverride: .utf8, chunkSize: 1023)
        let first = try await TextSearchProjection.simpleSearch(reader, query: "가을 하늘", limit: 501)
        await reader.close()
        let index = try XCTUnwrap(first?.1)
        let expected = try await TextSearchEngine.search(fileURL: file, query: "가을 하늘", encodingOverride: .utf8)
        XCTAssertEqual(first?.0, expected)
        for term in ["첫 문장", "등대", "등대 “morning”", "시작", "The End", "海岸", "가을", "마지막", "A SIMPLE LINE…"] {
            let original = try await TextSearchEngine.search(fileURL: file, query: term, encodingOverride: .utf8)
            if let result = try index.search(term, limit: TextSearchEngine.defaultMaxResults) {
                XCTAssertEqual(result, original, term)
            } else {
                XCTAssertTrue(original.isTruncated)
            }
        }
        // The last scalar can make an otherwise simple file a complex one.
        let marked = try temporaryFile(Data((text + "\u{301}").utf8))
        let session = TextSearchSession()
        try await compare(session, marked, "The End")
        try await compare(session, marked, "The End\u{301}")
    }

    func testCompactHangulFilterFindsDecomposedQueriesAndLineSeparators() async throws {
        let prefix = String(repeating: "문장\t", count: 1040)
        let body = "AB각\u{2028}한강\u{2029}가각\r\n밝은 밤"
        let padding = String(repeating: ".", count: 34_000)
        let file = try temporaryFile(Data(("\u{feff}" + prefix + body + padding + "힣").utf8))
        let loader = try FileTextChunkLoader(fileURL: file, encodingOverride: .utf8, chunkSize: 257)
        let first = try await TextSearchProjection.simpleSearch(loader, query: "ab각", limit: 501)
        await loader.close()
        let filter = try XCTUnwrap(first?.1)
        XCTAssertEqual(first?.0.matches.first?.byteOffset, UInt64(prefix.utf8.count + 3))
        for term in ["A각", "ab각", "한강", "가각", "밝은 밤", "힣", "각\u{2028}한", "힣"] {
            let hit = try XCTUnwrap(filter.search(term, limit: 501))
            let reference = try await TextSearchEngine.search(fileURL: file, query: term, encodingOverride: .utf8)
            XCTAssertEqual(hit, reference, term)
        }
        XCTAssertEqual(try filter.search("힣", limit: 1)?.matches.first?.lineNumber, 4)
    }

    func testCompactFilterVerifiesOriginalBytesEvenWhenCodesCollide() async throws {
        // They share their low seven bits but are different precomposed syllables.
        let first = String(Unicode.Scalar(0xAC00)!)
        let second = String(Unicode.Scalar(0xAC80)!)
        let padding = String(repeating: ".", count: 18_000)
        let file = try temporaryFile(Data((padding + first + "ABC" + padding + second + "abc").utf8))
        let session = TextSearchSession()
        try await compare(session, file, first + "abc")
        let ready = await session.hasIndex
        XCTAssertTrue(ready)
        try await compare(session, file, second + "ABC")
        let result = try await session.search(fileURL: file, query: second + "ABC", encodingOverride: .utf8)
        XCTAssertEqual(result.matches.count, 1)
        XCTAssertTrue(result.matches.first?.snippet.hasSuffix(second + "abc") == true)
    }

    func testProjectionMatchesStreamingAcrossSeamsBOMLineBreaksAndCaseExpansions() async throws {
        var text = "\u{FEFF}"
        let breaks = ["\r", "\r\n", "\n", "\u{2028}", "\u{2029}"]
        for i in 0..<330 {
            text += String(repeating: "바람 ", count: 19 + i % 7)
            text += breaks[i % breaks.count]
            if i.isMultiple(of: 23) {
                text += "𝄞\t등대의 불빛|등대|가\u{11A8}|A\u{301}|ß|ﬁ|aaaababa|각\u{301}|ניקוד|日月|👩‍🔬"
            }
        }
        text += "끝마침"
        let file = try temporaryFile(Data(text.utf8))
        let session = TextSearchSession()
        try await compare(session, file, "없는 검색어")
        let ready = await session.hasIndex
        XCTAssertTrue(ready)
        for query in ["등대", "등대의 불빛", "등대", "가", "각", "각\u{301}", "각|", "á", "ss", "S", "fi",
                      "aaa", "aab", "aba", "日月", "𝄞", "👩‍🔬", "바람", "끝마침", "\t등", "\n바", "z", ""] {
            try await compare(session, file, query, limit: 7)
        }
        try await compare(session, file, "끝마침", limit: 1)
        try await compare(session, file, "등대", limit: 30)
        try await compare(session, file, String(repeating: "바람 ", count: 85))
        await session.clear()
        let cleared = await session.hasIndex
        XCTAssertFalse(cleared)
    }

    func testCandidateWindowsDoNotLoseOrDoubleHitsAtAnyAlignment() async throws {
        var text = ""
        let marker = "aAaAaA-앉아-👋"
        for i in 0..<TextSearchProjection.stride {
            let align = (i - text.unicodeScalars.count % TextSearchProjection.stride + TextSearchProjection.stride)
                % TextSearchProjection.stride
            text += String(repeating: ".", count: 12 * TextSearchProjection.stride + align)
            text += marker + "\r\n"
        }
        let file = try temporaryFile(Data(text.utf8))
        let session = TextSearchSession()
        try await compare(session, file, "not found")
        let ready = await session.hasIndex
        XCTAssertTrue(ready)
        for query in ["aa", "AAA", "aaaa", "앉아", "아-👋\r", marker, String(repeating: ".", count: 137) + marker] {
            for limit in [1, 67, 500] { try await compare(session, file, query, limit: limit) }
        }
    }

    func testProjectionCollisionsAreVerifiedAndFilesCannotReuseOtherResults() async throws {
        // U+4E00 and U+4F00 intentionally share the same low byte.
        let padding = String(repeating: ".", count: 33_000)
        let file = try temporaryFile(Data(("一一" + padding + "伀伀").utf8))
        let session = TextSearchSession()
        try await compare(session, file, "start")
        try await compare(session, file, "一一")
        try await compare(session, file, "伀伀")
        try await compare(session, file, "一伀")
        try Data(("伀伀" + padding + "一一").utf8).write(to: file, options: .atomic)
        try await compare(session, file, "一一")
        let other = try temporaryFile(Data((padding + "change").utf8))
        try await compare(session, other, "change")
        try await compare(session, other, "一一")
    }

    func testIncompleteLossyOversizedAndLegacyInputsUseStreaming() async throws {
        let session = TextSearchSession()
        let prefix = String(repeating: "ab", count: 20_000)
        let file = try temporaryFile(Data(prefix.utf8))
        try await compare(session, file, "ab", limit: 2)
        let capped = await session.hasIndex
        XCTAssertFalse(capped)
        try await compare(session, file, "never")
        let ready = await session.hasIndex
        XCTAssertTrue(ready)
        try await compare(session, file, "never", encoding: .windows1252)
        let legacy = await session.hasIndex
        XCTAssertFalse(legacy)
        let lossy = try temporaryFile(Data(prefix.utf8) + Data([0xE1, 0x88, 0x41, 0x42]))
        try await compare(session, lossy, "�AB")
        let malformed = await session.hasIndex
        XCTAssertFalse(malformed)
        let long = try temporaryFile(Data((prefix + "w" + String(repeating: "\u{301}", count: 70)).utf8))
        try await compare(session, long, "xy")
        let skipped = await session.hasIndex
        XCTAssertFalse(skipped)
        XCTAssertNil(TextSearchProjection(fileSize: UInt64(TextSearchBlocks.maxFileBytes) + 1, fileURL: file))
    }

    func testBlockFilterIncludesEveryFourByteSeamAndFullOverlap() throws {
        var index = TextSearchBlocks(byteCount: 80 * 4096)
        let phrase = (0..<TextSearchBlocks.longestPattern).map { UInt8(truncatingIfNeeded: $0 * 17 + 3) }
        let target = 39
        for block in 0..<80 {
            index.startBlock()
            for i in 0..<index.stride {
                let position = (block - target) * index.stride + i + 1
                index.append(phrase.indices.contains(position) ? phrase[position] : 0)
            }
        }
        let slices = TextSearchBlocks.checkpointsPerBlock
        let seam = (target + 1) * slices
        for length in [4, 5, 32, 191, 192] {
            let windows = try XCTUnwrap(index.candidateWindows(Array(phrase.prefix(length)), checkpointCount: 80 * slices))
            XCTAssertTrue(windows.contains { $0.contains(seam - 1) && $0.contains(seam) })
        }
        XCTAssertNil(try index.candidateWindows([1, 2, 3], checkpointCount: 80 * slices))
        XCTAssertNil(try index.candidateWindows([0, 0, 0, 0], checkpointCount: 80 * slices))
        XCTAssertEqual(try index.candidateWindows([0xFF, 2, 3, 4], checkpointCount: 80 * slices), [])
    }

    func testLargeSnapshotRereadsExactWindowsAndNeverRetainsTheWholeFile() async throws {
        let size = TextSearchProjection.byteLimit + 1
        let step = TextSearchBlocks(byteCount: size).stride
        var source = Data(repeating: 46, count: size)
        let marker = Data("Lighthouse".utf8)
        let places = [step * 15 - 1, step * 15 + 80, step * 259 - 5, size - marker.count]
        for (index, offset) in places.enumerated() {
            source.replaceSubrange(offset..<(offset + marker.count), with: marker)
            source[offset - 13] = index.isMultiple(of: 2) ? 10 : 13
        }
        let longest = "XYZ" + String(repeating: "abC", count: 63)
        let start = step * 740 - 1
        source.replaceSubrange(start..<(start + longest.utf8.count), with: longest.utf8)
        let file = try temporaryFile(source)
        let session = TextSearchSession()
        let result = try await session.search(fileURL: file, query: "Lighthouse", encodingOverride: .utf8)
        let ready = await session.hasIndex
        XCTAssertTrue(ready)
        XCTAssertEqual(result.matches.map(\.byteOffset), places.map(UInt64.init))
        XCTAssertEqual(result.matches.map(\.lineNumber), [2, 3, 4, 5])
        XCTAssertEqual(result.matches.last?.byteRange.upperBound, UInt64(size))
        XCTAssertTrue(result.matches.allSatisfy { $0.matchRange.length == marker.count })
        let limited = try await session.search(fileURL: file, query: "LIGHTHOUSE", encodingOverride: .utf8, maxResults: 2)
        XCTAssertEqual(limited.matches, Array(result.matches.prefix(2)))
        XCTAssertTrue(limited.isTruncated)
        let seam = try await session.search(fileURL: file, query: longest, encodingOverride: .utf8)
        let hit = try XCTUnwrap(seam.matches.first)
        XCTAssertEqual(seam.matches.count, 1)
        XCTAssertEqual(hit.byteRange, UInt64(start)..<UInt64(start + TextSearchBlocks.longestPattern))
        let dots = String(repeating: ".", count: Scan.context)
        XCTAssertEqual(hit.snippet, "…" + dots + String(longest.prefix(Scan.context)) + "…" + dots + "…")
        let absent = try await session.search(fileURL: file, query: "nonexistent", encodingOverride: .utf8)
        XCTAssertEqual(absent.matches, [])
        let all = try await session.search(fileURL: file, query: "....", encodingOverride: .utf8, maxResults: 12)
        XCTAssertEqual(all.matches.count, 12)
        XCTAssertTrue(all.isTruncated)
        await session.clear()
        let cleared = await session.hasIndex
        XCTAssertFalse(cleared)
    }

    func testCancelledQueryDoesNotPublishOrInvalidateAnIndex() async throws {
        let file = try temporaryFile(Data(String(repeating: "창가에서 ", count: 9_000).utf8))
        let session = TextSearchSession()
        try await compare(session, file, "도서관")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.search(fileURL: file, query: "ab", encodingOverride: .utf8)
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let ready = await session.hasIndex
        XCTAssertTrue(ready)
    }
}
