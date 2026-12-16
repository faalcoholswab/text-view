import XCTest
import TextEngine

final class TranslationParagraphBudgetTests: XCTestCase {
    func testChapterEndKeepsTailOfOversizedLastParagraph() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["ab", "0123456789"], from: 1, maxCharacters: 4), ["6789"])
    }

    func testChapterEndReturnsWholeLastParagraphWithinBudget() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["aa", "bb"], from: 1, maxCharacters: 10), ["bb"])
    }

    func testProgressInsideOversizedParagraphCentersBudgetOnPosition() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["ab", "0123456789", "cd"], from: 0.5, maxCharacters: 4), ["3456"])
    }

    func testNearChapterEndBacksOffToCoverVisibleText() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["0123456789"], from: 0.95, maxCharacters: 4), ["789"])
    }

    func testProgressStartsAtWholeParagraphContainingPosition() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["aa", "bbb", "cc"], from: 0.5, maxCharacters: 10), ["bbb", "cc"])
    }

    func testNonFiniteProgressStartsAtChapterBeginning() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["abc", "d"], from: .nan, maxCharacters: 2), ["ab"])
    }

    func testProgressSliceOfNoParagraphsIsEmpty() {
        XCTAssertEqual(TranslationParagraphBudget.slice([], from: 0.5, maxCharacters: 4), [])
    }

    func testOversizedFirstParagraphIsCutToBudget() {
        let source = String(repeating: "a", count: 100_000)
        XCTAssertEqual(TranslationParagraphBudget.slice([source, "next"], maxCharacters: 6), ["aaaaaa"])
    }

    func testOversizedFirstParagraphStartsAtReadingGrapheme() {
        let source = "한👩🏽‍💻字읽기끝"
        XCTAssertEqual(TranslationParagraphBudget.slice([source], maxCharacters: 3, firstParagraphOffset: 2), ["字읽기"])
    }

    func testOffsetPastOversizedFirstParagraphSkipsOnlyThatParagraph() {
        let paragraphs = ["oversized", "second"]
        XCTAssertEqual(TranslationParagraphBudget.slice(paragraphs, maxCharacters: 4, firstParagraphOffset: 20), ["seco"])
    }

    func testFirstParagraphWithinBudgetIgnoresReadingOffset() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["whole"], maxCharacters: 5, firstParagraphOffset: 3), ["whole"])
    }

    func testShortRemainderLeavesRoomForFollowingParagraphs() {
        let paragraphs = ["123456", "ab", "cd"]
        XCTAssertEqual(
            TranslationParagraphBudget.slice(paragraphs, maxCharacters: 4, firstParagraphOffset: 4), ["56", "ab"]
        )
    }

    func testNegativeReadingOffsetStartsAtBeginning() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["abcdef"], maxCharacters: 3, firstParagraphOffset: -1), ["abc"])
    }

    func testOversizedLaterParagraphUsesOnlyRemainingBudget() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["ab", "123456", "next"], maxCharacters: 5), ["ab", "123"])
    }

    func testOrdinaryParagraphCanOvershootBudgetWhole() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["ab", "12345", "next"], maxCharacters: 5), ["ab", "12345"])
    }

    func testCutKeepsCJKAndEmojiGraphemesIntact() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["한字👩🏽‍💻끝"], maxCharacters: 3), ["한字👩🏽‍💻"])
    }

    func testNonpositiveBudgetReturnsNoParagraphs() {
        XCTAssertEqual(TranslationParagraphBudget.slice(["abc"], maxCharacters: 0), [])
        XCTAssertEqual(TranslationParagraphBudget.slice(["abc"], maxCharacters: -1), [])
    }

    func testStopsPullingParagraphsAsSoonAsBudgetIsReached() {
        var reads = 0
        let paragraphs = ["abc", "de", "next"].lazy.map { paragraph in
            reads += 1
            return paragraph
        }
        XCTAssertEqual(TranslationParagraphBudget.slice(paragraphs, maxCharacters: 5), ["abc", "de"])
        XCTAssertEqual(reads, 2)
    }
}
