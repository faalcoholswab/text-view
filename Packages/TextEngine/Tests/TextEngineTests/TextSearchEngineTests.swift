import Foundation
import XCTest
@testable import TextEngine

final class TextSearchEngineTests: XCTestCase {
    func testASCIIQueryAcrossEverySplit() async throws {
        let chunkSize = 11
        for split in 1..<9 {
            let prefix = String(repeating: "x", count: chunkSize - split)
            let text = prefix + "searCHing" + String(repeating: "x", count: 48)
            let result = try await search(text, query: "searching", chunkSize: chunkSize)
            XCTAssertEqual(result.matches.map(\.byteOffset), [UInt64(chunkSize - split)], "Split \(split)")
            XCTAssertFalse(result.isTruncated)
        }
    }

    func testKoreanUTF8QueryAcrossEveryByteSplit() async throws {
        let needle = "한글책"
        let chunkSize = 11
        for split in 1..<needle.utf8.count {
            let prefix = String(repeating: "x", count: chunkSize - split)
            let result = try await search(prefix + needle + " " + needle, query: needle, chunkSize: chunkSize)
            let offset = UInt64(chunkSize - split)
            XCTAssertEqual(result.matches.map(\.byteOffset), [offset, offset + 10], "Split \(split)")
        }
    }

    func testNFCQueryMatchesNFDHangulAcrossSeveralChunks() async throws {
        let nfd = "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}"
        let result = try await search("xx" + nfd + " 한글", query: "한글", chunkSize: 7)
        XCTAssertEqual(result.matches.map(\.byteOffset), [2, 21])
        XCTAssertEqual(result.matches.map(\.byteRange), [2..<20, 21..<27])
    }

    func testCannotMatchInsideCanonicallyEquivalentHangulSyllables() async throws {
        let nfc = "x각 가"
        let nfd = "x\u{1100}\u{1161}\u{11A8} \u{1100}\u{1161}"
        for chunkSize in 1...8 {
            let composed = try await search(nfc, query: "가", chunkSize: chunkSize)
            let decomposed = try await search(nfd, query: "가", chunkSize: chunkSize)
            XCTAssertEqual(composed.matches.map(\.byteOffset), [5])
            XCTAssertEqual(decomposed.matches.map(\.byteOffset), [11])
            let trailingJamo = try await search(nfd, query: "\u{11A8}", chunkSize: chunkSize)
            XCTAssertTrue(trailingJamo.matches.isEmpty)
        }
    }

    func testMatchesAfterArabicNumberSign() async throws {
        for chunkSize in 1...8 {
            let result = try await search("\u{0600}123", query: "123", chunkSize: chunkSize)
            XCTAssertEqual(result.matches.map(\.byteOffset), [2], "Chunk size \(chunkSize)")
        }
    }

    func testMatchesAfterStandaloneLeadingJamoInNFCAndNFD() async throws {
        for chunkSize in 1...8 {
            let nfc = try await search("\u{1100}가", query: "가", chunkSize: chunkSize)
            let nfd = try await search("\u{1100}\u{1100}\u{1161}", query: "가", chunkSize: chunkSize)
            XCTAssertEqual(nfc.matches.map(\.byteOffset), [3], "NFC, chunk size \(chunkSize)")
            XCTAssertEqual(nfd.matches.map(\.byteOffset), [3], "NFD, chunk size \(chunkSize)")
        }
    }

    func testAnagramWindowsDoNotSlowDownLongNonmatchingQuery() async throws {
        let text = String(repeating: "ab", count: 128 * 1024)
        // Same scalar counts as every full window, but contains a "bb" and an "aa".
        let query = String(repeating: "ab", count: 2047) + "ba" + String(repeating: "ab", count: 2048)
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await search(text, query: query, chunkSize: TextSearchEngine.defaultChunkSize)
        XCTAssertTrue(result.matches.isEmpty)
        XCTAssertFalse(result.isTruncated)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(10))
    }

    func testCanonicalOrderingAndCaseFoldingOfCombiningMarks() async throws {
        let result = try await search("xA\u{0301}\u{0323}y", query: "ạ\u{0301}", chunkSize: 2)
        XCTAssertEqual(result.matches.map(\.byteOffset), [1])
    }

    func testCP949OffsetsWithMultibytePrefixAndChunkSplit() async throws {
        let bytes: [UInt8] = [0x41, 0x8C, 0x63, 0x20, 0xC7, 0xD1, 0xB1, 0xDB]
        try await withFixture(Data(bytes)) { url in
            let result = try await TextSearchEngine.search(fileURL: url, query: "한글", chunkSize: 6)
            XCTAssertEqual(result.matches.map(\.byteOffset), [4])
            let overridden = try await TextSearchEngine.search(
                fileURL: url, query: "한글", encodingOverride: .cp949, chunkSize: 3
            )
            XCTAssertEqual(overridden, result)
        }
    }

    func testUTF8OffsetIncludesBOMAndUsesBytesNotUTF16Units() async throws {
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(contentsOf: "😀\n한 Needle한".utf8)
        try await withFixture(bytes) { url in
            let emoji = try await TextSearchEngine.search(fileURL: url, query: "😀", chunkSize: 2)
            XCTAssertEqual(emoji.matches.map(\.byteOffset), [3])
            let result = try await TextSearchEngine.search(fileURL: url, query: "needle한", chunkSize: 7)
            XCTAssertEqual(result.matches.map(\.byteOffset), [12])
            XCTAssertEqual(result.matches.map(\.lineNumber), [2])
        }
    }

    func testUTF16OffsetsWithBOMInBothByteOrders() async throws {
        try await checkWideEncoding(.utf16LittleEndian, bom: [0xFF, 0xFE], offset: 12)
        try await checkWideEncoding(.utf16BigEndian, bom: [0xFE, 0xFF], offset: 12)
    }

    func testUTF32OffsetsWithBOMInBothByteOrders() async throws {
        try await checkWideEncoding(.utf32LittleEndian, bom: [0xFF, 0xFE, 0, 0], offset: 20)
        try await checkWideEncoding(.utf32BigEndian, bom: [0, 0, 0xFE, 0xFF], offset: 20)
    }

    func testCaseFoldingHandlesLatinExpansionAndGreekFinalSigma() async throws {
        try await withFixture(Data("xx Straße / ΟΣ / STRASSE / ος".utf8)) { url in
            for query in ["strasse", "straße"] {
                let latin = try await TextSearchEngine.search(fileURL: url, query: query, chunkSize: 7)
                XCTAssertEqual(latin.matches.map(\.byteOffset), [3, 20])
            }
            let greek = try await TextSearchEngine.search(fileURL: url, query: "οσ", chunkSize: 3)
            XCTAssertEqual(greek.matches.map(\.byteOffset), [13, 30])
        }
    }

    func testMatchesAreNonOverlappingAndCannotSplitACaseFoldedScalar() async throws {
        let overlapping = try await search("aaaaa", query: "aa", chunkSize: 1)
        XCTAssertEqual(overlapping.matches.map(\.byteOffset), [0, 2])
        let expansion = try await search("ßs", query: "s", chunkSize: 1)
        XCTAssertEqual(expansion.matches.map(\.byteOffset), [2])
    }

    func testLineNumbersAcrossAllBreaksIncludingSplitCRLF() async throws {
        for size in 1...8 {
            let result = try await search("hit\r\nhit\rhit\nhit\r\nhit", query: "hit", chunkSize: size)
            XCTAssertEqual(result.matches.map(\.byteOffset), [0, 5, 9, 13, 18])
            XCTAssertEqual(result.matches.map(\.lineNumber), [1, 2, 3, 4, 5])
        }
    }

    func testLossyOffsetsRemainOnTheirLineAndLiteralReplacementUsesThreeBytes() async throws {
        let bytes: [UInt8] = [0x61, 0x0A, 0xFF, 0xE2, 0x82, 0x58, 0x0D, 0xEF, 0xBF, 0xBD, 0x58, 0x0A]
        try await withFixture(Data(bytes)) { url in
            let result = try await TextSearchEngine.search(fileURL: url, query: "x", encodingOverride: .utf8)
            XCTAssertEqual(result.matches.map(\.byteOffset), [5, 10])
            XCTAssertEqual(result.matches.map(\.lineNumber), [2, 3])
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8)
            for match in result.matches {
                let chunk = try await loader.chunk(at: match.byteOffset)
                XCTAssertEqual(chunk.text.first, "X")
            }
            await loader.close()
        }
    }

    func testSnippetFlattensAndClipsContextCollectedAcrossChunks() async throws {
        let left = String(repeating: "a", count: 38)
        let right = String(repeating: "b", count: 37)
        let result = try await search("leading" + left + "\n\tHit\t\r\n" + right + "trailing", query: "hit", chunkSize: 7)
        XCTAssertEqual(result.matches.map(\.snippet), ["…" + left + "  Hit   " + right + "…"])
        let trimmed = try await search("\t hit \n", query: "hit", chunkSize: 2)
        XCTAssertEqual(trimmed.matches.map(\.snippet), ["hit"])
        let breaks = "\t\n\u{0B}\u{0C}\r\u{85}\u{2028}\u{2029}"
        let mixed = try await search("  🌊" + breaks + "é" + breaks + "다 ", query: "E\u{301}", chunkSize: 4)
        let match = try XCTUnwrap(mixed.matches.first)
        let gap = String(repeating: " ", count: 8)
        XCTAssertEqual(match.snippet, "🌊" + gap + "é" + gap + "다")
        XCTAssertEqual(match.matchRange, NSRange(location: 10, length: 1))
    }

    func testClippedExcerptsTrimOnlyTheOutsideAndCountUTF16AfterTrimming() async throws {
        let word = "🌙" + String(repeating: "길", count: 38) + "\t밤"
        let result = try await search("\u{3000}🪁\r\n" + word + "\n끝 \t", query: word, chunkSize: 3)
        let hit = try XCTUnwrap(result.matches.first)
        XCTAssertEqual(hit.snippet, "🪁  🌙" + String(repeating: "길", count: 38) + " … 끝")
        XCTAssertEqual(hit.matchRange, NSRange(location: 4, length: 41))

        let padded = String(repeating: " ", count: 40) + "빛"
        let clipped = try await search("\n" + padded + "  ", query: padded, chunkSize: 4)
        XCTAssertEqual(clipped.matches.first?.snippet, "…")
        XCTAssertEqual(clipped.matches.first?.matchRange, NSRange(location: 0, length: 0))
        let trimmed = try await search("  \t길🌙\r\n", query: "\t길🌙\r", chunkSize: 2)
        XCTAssertEqual(trimmed.matches.first?.snippet, "길🌙")
        XCTAssertEqual(trimmed.matches.first?.matchRange, NSRange(location: 0, length: 3))
    }

    func testResultCapIsTruncatedOnlyWhenReachedBeforeEOF() async throws {
        let capped = try await search("hit hit hit", query: "hit", maxResults: 2, chunkSize: 64)
        XCTAssertEqual(capped.matches.map(\.byteOffset), [0, 4])
        XCTAssertTrue(capped.isTruncated)
        let exactlyAtEOF = try await search("hit hit", query: "hit", maxResults: 2, chunkSize: 3)
        XCTAssertEqual(exactlyAtEOF.matches.count, 2)
        XCTAssertFalse(exactlyAtEOF.isTruncated)
        let clamped = try await search("hit ", query: "hit", maxResults: 0, chunkSize: 3)
        XCTAssertEqual(clamped.matches.count, 1)
        XCTAssertTrue(clamped.isTruncated)
        let underLimit = try await search("hit ", query: "hit", maxResults: 2, chunkSize: 3)
        XCTAssertFalse(underLimit.isTruncated)
    }

    func testCancellationOfMultiMiBSearch() async throws {
        try await withFixture(Data(repeating: 0x78, count: 4 * 1024 * 1024)) { url in
            // Cancel on the same executor before yielding, without a timing-based race.
            let task = await MainActor.run {
                let task = Task { @MainActor in
                    try await TextSearchEngine.search(fileURL: url, query: "not present")
                }
                task.cancel()
                return task
            }
            do {
                _ = try await task.value
                XCTFail("Expected CancellationError")
            } catch is CancellationError {}
        }
    }

    func testCancellationAfterScanningFirstChunk() async throws {
        try await withFixture(Data(repeating: 0x78, count: 4 * 1024 * 1024)) { url in
            let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 256)
            do {
                _ = try await TextSearchEngine.search(loader, query: "not present", limit: 500, didScanChunk: { scanned in
                    XCTAssertEqual(scanned, 0..<256)
                    withUnsafeCurrentTask { $0?.cancel() }
                })
                XCTFail("Expected CancellationError after scanning the first chunk")
            } catch is CancellationError {} catch {
                await loader.close()
                throw error
            }
            await loader.close()
        }
    }

    func testChunkCheckpointCanStopSearchBeforeReadingTheNextChunk() async throws {
        enum Paused: Error { case stop }
        actor Checkpoint {
            var calls = 0
            func enter() throws {
                calls += 1
                if calls == 2 { throw Paused.stop }
            }
        }
        let checkpoint = Checkpoint()
        try await withFixture(Data("first one then needle".utf8)) { url in
            do {
                _ = try await TextSearchEngine.search(fileURL: url, query: "needle", chunkSize: 9) {
                    try await checkpoint.enter()
                }
                XCTFail("Search ignored the checkpoint before the second chunk")
            } catch Paused.stop {}
        }
    }

    func testEmptyAndWhitespaceOnlyQueriesDoNotOpenTheFile() async throws {
        try await withFixture(Data()) { url in
            try FileManager.default.removeItem(at: url)
            for query in ["", " \t\r\n\u{3000}"] {
                let result = try await TextSearchEngine.search(fileURL: url, query: query)
                XCTAssertTrue(result.matches.isEmpty)
                XCTAssertFalse(result.isTruncated)
            }
            do {
                _ = try await TextSearchEngine.search(fileURL: url, query: "word")
                XCTFail("Expected TextLoadingError")
            } catch TextLoadingError.fileUnavailable {}
        }
    }

    func testCorruptedUTF8AndCP949SequencesSearchSafelyAcrossChunkSizes() async throws {
        var utf8Bytes: [UInt8] = [0xFF, 0xFE, 0xC0, 0xAF]
        let firstOffset = UInt64(utf8Bytes.count)
        utf8Bytes += Array("한글".utf8)
        utf8Bytes += [0x0A, 0xED, 0xA0, 0x80, 0xE2, 0x82]
        let secondOffset = UInt64(utf8Bytes.count)
        utf8Bytes += Array("한글".utf8)
        utf8Bytes += [0xF4, 0x90, 0x80, 0x80]

        try await withFixture(Data(utf8Bytes)) { url in
            for chunkSize in [1, 3, 7, 16, 64] {
                let result = try await TextSearchEngine.search(
                    fileURL: url, query: "한글", encodingOverride: .utf8, chunkSize: chunkSize
                )
                XCTAssertEqual(result.matches.map(\.byteOffset), [firstOffset, secondOffset], "UTF-8 chunkSize \(chunkSize)")
                XCTAssertEqual(result.matches.map(\.lineNumber), [1, 2], "UTF-8 chunkSize \(chunkSize)")
            }
        }

        // Corrupted CP949: lone/invalid lead bytes around valid CP949 "한글" (C7 D1 B1 DB).
        let cp949Bytes: [UInt8] = [
            0x81, 0x20, 0xFF,
            0xC7, 0xD1, 0xB1, 0xDB,
            0x0A, 0xFE, 0x21,
            0xC7, 0xD1, 0xB1, 0xDB,
            0x81,
        ]
        try await withFixture(Data(cp949Bytes)) { url in
            for chunkSize in [2, 5, 16] {
                let result = try await TextSearchEngine.search(
                    fileURL: url, query: "한글", encodingOverride: .cp949, chunkSize: chunkSize
                )
                XCTAssertEqual(result.matches.map(\.byteOffset), [3, 10], "CP949 chunkSize \(chunkSize)")
                XCTAssertEqual(result.matches.map(\.byteRange), [3..<7, 10..<14])
                XCTAssertEqual(result.matches.map(\.lineNumber), [1, 2], "CP949 chunkSize \(chunkSize)")
            }
        }
    }

    func testHangulNFCNFDAndCJKFastPathRegression() async throws {
        let nfcText = "가각힣 一漢字鿿 한글\u{0301} 漢\u{0301} 가\u{11A8} 한글"
        let nfdQuery = "한글".decomposedStringWithCanonicalMapping
        for chunkSize in [1, 3, 7, 64] {
            let nfdAgainstNFC = try await search(nfcText, query: nfdQuery, chunkSize: chunkSize)
            let expectedLastOffset = UInt64(nfcText.utf8.count - "한글".utf8.count)
            XCTAssertEqual(nfdAgainstNFC.matches.map(\.byteOffset), [expectedLastOffset], "NFD query chunkSize \(chunkSize)")

            let boundaryHangul = try await search(nfcText, query: "가각힣", chunkSize: chunkSize)
            XCTAssertEqual(boundaryHangul.matches.map(\.byteOffset), [0], "Boundary Hangul chunkSize \(chunkSize)")

            let cjkMatch = try await search(nfcText, query: "一漢字鿿", chunkSize: chunkSize)
            XCTAssertEqual(cjkMatch.matches.map(\.byteOffset), [UInt64("가각힣 ".utf8.count)], "CJK chunkSize \(chunkSize)")

            let lvPlusT = try await search(nfcText, query: "각", chunkSize: chunkSize)
            let secondGakOffset = UInt64("가각힣 一漢字鿿 한글\u{0301} 漢\u{0301} ".utf8.count)
            XCTAssertEqual(lvPlusT.matches.map(\.byteOffset), [3, secondGakOffset], "LV+T chunkSize \(chunkSize)")

            let combinedHangul = try await search(nfcText, query: "한글\u{0301}", chunkSize: chunkSize)
            XCTAssertEqual(combinedHangul.matches.count, 1, "Combined Hangul chunkSize \(chunkSize)")
            let combinedCJK = try await search(nfcText, query: "漢\u{0301}", chunkSize: chunkSize)
            XCTAssertEqual(combinedCJK.matches.count, 1, "Combined CJK chunkSize \(chunkSize)")
            let plainCJK = try await search(nfcText, query: "漢", chunkSize: chunkSize)
            XCTAssertEqual(plainCJK.matches.map(\.byteOffset), [UInt64("가각힣 一".utf8.count)], "Plain CJK chunkSize \(chunkSize)")
        }

        let nfdText = "서문 " + "가각힣 一漢字鿿 한글".decomposedStringWithCanonicalMapping
        for chunkSize in [1, 4, 16] {
            let result = try await search(nfdText, query: "가각힣 一漢字鿿 한글", chunkSize: chunkSize)
            XCTAssertEqual(result.matches.map(\.byteOffset), [UInt64("서문 ".utf8.count)], "NFC query on NFD text chunkSize \(chunkSize)")
        }
    }

    func testSourceRangesSurviveClippingFoldingAndChunkBoundaries() async throws {
        let longWord = String(repeating: "긴", count: 90)
        let source = "🐳\r\n" + longWord + " Straße 주석 " + longWord
        for chunkSize in [7, 19, 512] {
            let result = try await search(source, query: longWord, chunkSize: chunkSize)
            XCTAssertEqual(result.matches.count, 2)
            let bytes = Data(source.utf8)
            for hit in result.matches {
                let raw = bytes[Int(hit.byteRange.lowerBound)..<Int(hit.byteRange.upperBound)]
                XCTAssertEqual(String(decoding: raw, as: UTF8.self), longWord)
                XCTAssertLessThan(hit.matchRange.length, longWord.utf16.count)
            }
            let folded = try await search(source, query: "STRASSE", chunkSize: chunkSize)
            let hit = try XCTUnwrap(folded.matches.first)
            let raw = bytes[Int(hit.byteRange.lowerBound)..<Int(hit.byteRange.upperBound)]
            XCTAssertEqual(String(decoding: raw, as: UTF8.self), "Straße")
        }
    }

    func testReaderDistinguishesExactlyFiveHundredResultsFromAnOverflow() async throws {
        for count in [499, 500, 501, 800] {
            let result = try await search(String(repeating: "빛 ", count: count) + "끝", query: "빛",
                                          maxResults: TextSearchEngine.defaultMaxResults + 1, chunkSize: 207)
            XCTAssertEqual(result.matches.count > TextSearchEngine.defaultMaxResults, count > 500)
            XCTAssertEqual(result.matches.prefix(500).count, min(count, 500))
            XCTAssertEqual(result.matches.first?.byteRange, 0..<3)
            XCTAssertEqual(result.matches.last?.byteRange.upperBound, UInt64((min(501, count) - 1) * 4 + 3))
        }
    }

    private func checkWideEncoding(_ encoding: String.Encoding, bom: [UInt8], offset: UInt64) async throws {
        var bytes = Data(bom)
        bytes.append(try XCTUnwrap("😀\n한 Needle한".data(using: encoding)))
        let fileSize = UInt64(bytes.count)
        try await withFixture(bytes) { url in
            let result = try await TextSearchEngine.search(fileURL: url, query: "needle한", chunkSize: 7)
            XCTAssertEqual(result.matches.map(\.byteRange), [offset..<fileSize])
            XCTAssertEqual(result.matches.map(\.byteOffset), [offset])
            XCTAssertEqual(result.matches.map(\.lineNumber), [2])
        }
    }

    private func search(_ text: String, query: String, maxResults: Int = 500, chunkSize: Int) async throws
        -> TextSearchResult {
        try await withFixture(Data(text.utf8)) { url in
            try await TextSearchEngine.search(fileURL: url, query: query, maxResults: maxResults, chunkSize: chunkSize)
        }
    }

    private func withFixture<T>(_ data: Data, _ use: (URL) async throws -> T) async throws -> T {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.txt")
        try data.write(to: url)
        return try await use(url)
    }
}
