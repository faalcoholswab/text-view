import Foundation
import TextEngine
import XCTest

final class TTSSpeechPreprocessorTests: XCTestCase {
    private typealias Engine = TTSSpeechPreprocessor

    func testHanjaAnnotationLeavesKoreanWordIntactAndMapsFollowingSpeech() {
        let input = "검성(劍聖)이 말했다."
        let result = Engine.process(input, options: .init(skipParentheses: true))

        XCTAssertEqual(result.spokenText, "검성이 말했다.")
        XCTAssertEqual(result.skippedBracketCount, 1)
        assertMaps("말했다", to: "말했다", in: input, result: result)
    }

    func testNestedAndAdjacentSkipsKeepLatinWordsSeparate() {
        let input = "foo(note (nested))(외부 (내부))bar"
        let result = Engine.process(input, options: .init(skipParentheses: true))

        XCTAssertEqual(result.spokenText, "foo bar")
        XCTAssertEqual(result.skippedBracketCount, 2)
        assertMaps("bar", to: "bar", in: input, result: result)
    }

    func testUnclosedOuterBracketKeepsItsBalancedInnerBracket() {
        let input = "(끝이 없는 (괄호) 문장"
        let result = Engine.process(input, options: .init(skipParentheses: true))

        XCTAssertEqual(result.spokenText, input)
        XCTAssertEqual(result.skippedBracketCount, 0)
    }

    func testBracketLimitCountsUTF16IncludingDelimiters() {
        let input = "(🔥🔥)"
        let preserved = Engine.process(input, options: .init(skipParentheses: true, maxSkippedBracketSpanUTF16: 5))
        let skipped = Engine.process(input, options: .init(skipParentheses: true, maxSkippedBracketSpanUTF16: 6))

        XCTAssertEqual(preserved.spokenText, input)
        XCTAssertEqual(preserved.skippedBracketCount, 0)
        XCTAssertEqual(skipped.spokenText, "")
        XCTAssertEqual(skipped.skippedBracketCount, 1)
    }

    func testBracketSpansNeverCrossParagraphs() {
        for newline in ["\n\n", "\r\n\r\n"] {
            let input = "(첫 문단\(newline)다음 문단) 끝(각주)"
            let result = Engine.process(input, options: .init(skipParentheses: true))

            XCTAssertEqual(result.spokenText, "(첫 문단\(newline)다음 문단) 끝")
            XCTAssertEqual(result.skippedBracketCount, 1)
        }
    }

    func testBracketDepthBeyondEightKeepsTheEntireSpan() {
        let eight = String(repeating: "(", count: 8) + "메모" + String(repeating: ")", count: 8)
        let nine = "(\(eight))"
        let result = Engine.process(nine + " " + eight, options: .init(skipParentheses: true))

        XCTAssertEqual(result.spokenText, nine + " ")
        XCTAssertEqual(result.skippedBracketCount, 1)
    }

    func testBracketGroupsAreIndependentAndEmojiKeepUTF16Offsets() {
        let input = "🔥【시스템】《전설》〈제목〉（全角）[대괄호]{중괄호} 끝"
        let cjkOnly = Engine.process(input, options: .init(skipCJKBrackets: true))
        XCTAssertEqual(cjkOnly.spokenText, "🔥（全角）[대괄호]{중괄호} 끝")

        let result = Engine.process(input, options: .init(
            skipParentheses: true, skipSquareBrackets: true, skipCJKBrackets: true
        ))
        XCTAssertEqual(result.spokenText, "🔥 끝")
        XCTAssertEqual(result.skippedBracketCount, 6)
        assertMaps("🔥", to: "🔥", in: input, result: result)
        assertMaps("끝", to: "끝", in: input, result: result)
    }

    func testLiteralReplacementMapsExpandedTokensAndUnchangedWords() {
        let input = "Lv.99 검성 HP 100"
        let result = Engine.process(input, options: .init(pronunciationRules: [
            .init(source: "Lv.", spoken: "레벨 "), .init(source: "HP", spoken: "체력")
        ]))

        XCTAssertEqual(result.spokenText, "레벨 99 검성 체력 100")
        XCTAssertEqual(result.appliedReplacementCount, 2)
        assertMaps("레벨 ", to: "Lv.", in: input, result: result)
        assertMaps("벨", to: "Lv.", in: input, result: result)
        assertMaps("체력", to: "HP", in: input, result: result)
        assertMaps("100", to: "100", in: input, result: result)
    }

    func testFirstRuleWinsAndReplacementOutputIsNeverRescanned() {
        let input = "A Ab ab"
        let result = Engine.process(input, options: .init(pronunciationRules: [
            .init(source: "A", spoken: "AA", caseSensitive: true),
            .init(source: "Ab", spoken: "long"),
            .init(source: "AA", spoken: "again"),
            .init(source: "b", spoken: "disabled", isEnabled: false)
        ]))

        XCTAssertEqual(result.spokenText, "AA AAb long")
        XCTAssertEqual(result.appliedReplacementCount, 3)
    }

    func testReplacementCanBridgeASkippedAnnotationAndMapToTheOriginalSpan() {
        let input = "🔥검성(劍聖)이 왔다"
        let result = Engine.process(input, options: .init(
            skipParentheses: true, pronunciationRules: [.init(source: "검성이", spoken: "주인공이")]
        ))

        XCTAssertEqual(result.spokenText, "🔥주인공이 왔다")
        assertMaps("주인공이", to: "검성(劍聖)이", in: input, result: result)
        assertMaps("왔다", to: "왔다", in: input, result: result)
    }

    func testMappingClampsOverflowAndRejectsInvalidOrEmptyRanges() {
        let input = "🔥(각주)끝"
        let result = Engine.process(input, options: .init(skipParentheses: true))

        XCTAssertEqual(result.sourceUTF16Length, 7)
        XCTAssertEqual(result.sourceRange(forSpokenRange: .init(location: 2, length: Int.max)),
                       .init(location: 6, length: 1))
        XCTAssertEqual(result.sourceRange(forSpokenRange: .init(location: 0, length: 3)),
                       .init(location: 0, length: 7))
        XCTAssertNil(result.sourceRange(forSpokenRange: .init(location: 3, length: 1)))
        XCTAssertNil(result.sourceRange(forSpokenRange: .init(location: -1, length: 2)))
        XCTAssertNil(result.sourceRange(forSpokenRange: .init(location: 1, length: 0)))
    }

    func testEmptyAndFullySkippedInputHaveNoSpokenCoordinates() {
        for input in ["", "(각주)"] {
            let result = Engine.process(input, options: .init(skipParentheses: true))
            XCTAssertEqual(result.spokenText, "")
            XCTAssertNil(result.sourceRange(forSpokenRange: .init(location: 0, length: 1)))
        }
    }

    func testRuleLimitsIgnoreEmptyAndOverlongRulesAndRetainFirst64() {
        let tooLong = String(repeating: "🔥", count: 41)
        let invalid: [Engine.Rule] = [
            .init(source: "", spoken: "empty"),
            .init(source: tooLong, spoken: "long source"),
            .init(source: "item", spoken: String(repeating: "x", count: 161))
        ]
        let input = "\(tooLong) item"
        let identity = Engine.Options(pronunciationRules: invalid)
        XCTAssertTrue(identity.isIdentity)
        XCTAssertEqual(Engine.process(input, options: identity).spokenText, input)

        var options = Engine.Options(pronunciationRules: (1...64).map { .init(source: "§\($0)§", spoken: "읽기") })
        options.pronunciationRules.append(.init(source: "§65§", spoken: "excluded"))
        let result = Engine.process("§64§ §65§", options: options)
        XCTAssertEqual(result.spokenText, "읽기 §65§")
        XCTAssertEqual(result.appliedReplacementCount, 1)
    }

    private func assertMaps(
        _ spoken: String, to source: String, in input: String, result: Engine.Result,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let spokenRange = (result.spokenText as NSString).range(of: spoken)
        let sourceRange = (input as NSString).range(of: source)
        XCTAssertNotEqual(spokenRange.location, NSNotFound, file: file, line: line)
        XCTAssertNotEqual(sourceRange.location, NSNotFound, file: file, line: line)
        XCTAssertEqual(
            result.sourceRange(forSpokenRange: .init(location: spokenRange.location, length: spokenRange.length)),
            .init(location: sourceRange.location, length: sourceRange.length), file: file, line: line
        )
    }
}
