import TextEngine
import XCTest

final class RSVPWordStreamTests: XCTestCase {
    func testKoreanKeepsEojeolAndIgnoresWhitespace() {
        let source = " \t안녕하세요,  세계!\r\n다음 문장입니다. "
        let stream = RSVPWordStream(text: source, wordsPerMinute: 300)
        XCTAssertEqual(stream.tokens.map(\.text), ["안녕하세요,", "세계!", "다음", "문장입니다."])
        XCTAssertEqual(stream.tokens.map(\.sourceRange), [2..<8, 10..<13, 15..<17, 18..<24])
        XCTAssertEqual(stream.wordCount, 4)
        XCTAssertTrue(RSVPWordStream(text: " \t\n\u{3000}", wordsPerMinute: 300).tokens.isEmpty)
    }

    /// A superseded scan (the chunk size changed again) stops at its next checkpoint instead of
    /// tokenizing the rest of a long chapter; an uncancelled one yields the same tokens.
    func testCancelledTokenizationStopsEarly() async throws {
        let text = String(repeating: "다음 문장입니다. ", count: 20_000)
        let plain = RSVPWordStream(text: text, wordsPerMinute: 300, wordsPerChunk: 2)
        let checked = try RSVPWordStream(text: text, wordsPerMinute: 300, wordsPerChunk: 2) { try Task.checkCancellation() }
        XCTAssertEqual(checked.tokens, plain.tokens)
        XCTAssertEqual(checked.wordCount, plain.wordCount)

        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()
        let task = Task.detached { () -> Int? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let stream = try RSVPWordStream(text: text, wordsPerMinute: 300, checkpointWords: 100) {
                    counter.calls += 1
                    try Task.checkCancellation()
                }
                return stream.wordCount
            } catch is CancellationError {
                return nil
            }
        }
        let result = try await task.value
        XCTAssertNil(result)
        XCTAssertEqual(counter.calls, 1, "the scan stops at its first checkpoint")
    }

    /// A scan cancelled while it is inside one long stretch (a run of whitespace, or one word
    /// with no break) stops there, a bounded number of characters later, not at its end.
    func testCancellationStopsAScanInsideALongWordOrWhitespaceRun() {
        struct Stop: Error {}
        for text in [String(repeating: " ", count: 200_000) + "끝", String(repeating: "가", count: 200_000)] {
            var calls = 0
            XCTAssertThrowsError(
                try RSVPWordStream(text: text, wordsPerMinute: 300, checkpointCharacters: 1000) {
                    calls += 1
                    // Cancelled once the scan is under way: the start checkpoint passes.
                    if calls > 1 { throw Stop() }
                }
            ) { XCTAssertTrue($0 is Stop) }
            XCTAssertEqual(calls, 2, "the scan stops at the first character checkpoint")
        }
        // Checkpoints inside a word do not change the tokens.
        let word = String(repeating: "가", count: 10_000)
        XCTAssertEqual(
            try RSVPWordStream(text: word + " 나", wordsPerMinute: 300, checkpointCharacters: 7) {}.tokens,
            RSVPWordStream(text: word + " 나", wordsPerMinute: 300).tokens
        )
    }

    func testEnglishPreservesInternalJoinersAndPlacesORPAfterOpeningPunctuation() {
        let source = "I can't re-read 3.14, “extraordinary!” Next."
        let stream = RSVPWordStream(text: source, wordsPerMinute: 300)
        XCTAssertEqual(stream.tokens.map(\.text), ["I", "can't", "re-read", "3.14,", "“extraordinary!”", "Next."])
        XCTAssertEqual(stream.tokens.map(\.orpIndex), [0, 1, 2, 1, 4, 1])
    }

    func testJapaneseAndChineseDoNotBecomeOneSpacelessWord() {
        let japanese = RSVPWordStream(text: "日本語です。次へ！", wordsPerMinute: 300, wordsPerChunk: 3)
        XCTAssertEqual(japanese.tokens.map(\.text), ["日本語", "です。", "次へ！"])
        XCTAssertEqual(japanese.tokens.map(\.wordRange), [0..<3, 3..<5, 5..<7])
        XCTAssertEqual(japanese.tokens.map(\.sourceRange), [0..<3, 3..<6, 6..<9])
        let chinese = RSVPWordStream(text: "𠀀中文。", wordsPerMinute: 300)
        XCTAssertEqual(chinese.tokens.map(\.text), ["𠀀", "中", "文。"])
        XCTAssertEqual(chinese.tokens.map(\.sourceRange), [0..<2, 2..<3, 3..<5])
    }

    func testChunkSizeAndPunctuationBoundaries() {
        let text = "one \t two, three four five six."
        let expected = [
            ["one", "two,", "three", "four", "five", "six."],
            ["one two,", "three four", "five six."],
            ["one two,", "three four five", "six."],
        ]
        for size in 1...3 {
            let stream = RSVPWordStream(text: text, wordsPerMinute: 300, wordsPerChunk: size)
            XCTAssertEqual(stream.tokens.map(\.text), expected[size - 1])
            XCTAssertTrue(stream.tokens.allSatisfy { $0.wordRange.count <= size })
        }
        XCTAssertEqual(RSVPWordStream(text: text, wordsPerMinute: 300, wordsPerChunk: 0).tokens.map(\.text), expected[0])
        XCTAssertEqual(RSVPWordStream(text: text, wordsPerMinute: 300, wordsPerChunk: 4).tokens.map(\.text), expected[2])
    }

    func testORPBucketsUseGraphemeCounts() {
        XCTAssertEqual([0, 1, 2, 5, 6, 9, 10, 13, 14].map(RSVPWordStream.orpIndex(forCharacterCount:)),
                       [0, 0, 1, 1, 2, 2, 3, 3, 4])
        let stream = RSVPWordStream(text: "e\u{301}clair", wordsPerMinute: 300)
        XCTAssertEqual(stream.tokens.first?.orpIndex, 2)
        XCTAssertEqual(stream.tokens.first?.sourceRange, 0..<7)
    }

    func testDurationAccountsForSpeedLongWordsAndPunctuation() {
        let text = "short, extraordinary! Last."
        let stream = RSVPWordStream(text: text, wordsPerMinute: 300)
        XCTAssertEqual(stream.tokens.map(\.durationMilliseconds), [250, 455, 350])
        let faster = RSVPWordStream(text: "one two three.", wordsPerMinute: 600, wordsPerChunk: 3)
        XCTAssertEqual(faster.tokens.map(\.durationMilliseconds), [525])
        XCTAssertEqual(RSVPWordStream(text: "a", wordsPerMinute: 0).tokens.first?.durationMilliseconds, 60_000)
        XCTAssertEqual(RSVPWordStream(text: "a", wordsPerMinute: .max).tokens.first?.durationMilliseconds, 1)
    }

    func testSeekUsesUTF16AndDistinguishesWhitespaceWithinAndBetweenChunks() {
        let stream = RSVPWordStream(text: "😀  alpha \t beta", wordsPerMinute: 300, wordsPerChunk: 2)
        XCTAssertEqual(stream.tokens.map(\.sourceRange), [0..<9, 12..<16])
        XCTAssertEqual(stream.tokenIndex(containingUTF16Offset: 1), 0) // Low surrogate.
        XCTAssertEqual(stream.tokenIndex(containingUTF16Offset: 2), 0) // Internal whitespace.
        XCTAssertNil(stream.tokenIndex(containingUTF16Offset: 9))
        XCTAssertEqual(stream.tokenIndex(containingUTF16Offset: 12), 1)
        XCTAssertNil(stream.tokenIndex(containingUTF16Offset: 16))
        XCTAssertNil(stream.tokenIndex(containingUTF16Offset: -1))
    }

    func testRewindCountsWordsRatherThanChunksAndClampsAtStart() {
        let source = "one two three four five six seven eight nine ten eleven twelve thirteen"
        let stream = RSVPWordStream(text: source, wordsPerMinute: 300, wordsPerChunk: 3)
        XCTAssertEqual(stream.tokenIndex(rewindingWords: 1, from: 4), 3)
        XCTAssertEqual(stream.tokenIndex(rewindingWords: 2, from: 3), 2)
        XCTAssertEqual(stream.tokenIndex(rewindingWords: 0, from: 3), 3)
        XCTAssertEqual(stream.tokenIndex(from: stream.tokens.count), 1)
        XCTAssertEqual(stream.tokenIndex(rewindingWords: .max, from: 2), 0)
        XCTAssertNil(stream.tokenIndex(rewindingWords: 0, from: stream.tokens.count))
        XCTAssertNil(RSVPWordStream(text: "", wordsPerMinute: 300).tokenIndex(from: 0))
    }
}
