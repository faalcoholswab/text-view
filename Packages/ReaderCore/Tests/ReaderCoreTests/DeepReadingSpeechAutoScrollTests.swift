import Foundation
import ReaderCore
import XCTest

final class DeepReadingSpeechAutoScrollTests: XCTestCase {
    func testLegacyJSONPreservesExistingValuesAndDefaultsNewFields() throws {
        let decoded = try JSONDecoder().decode(ViewerSettings.self, from: Data("""
            {"speech":{"pitchMultiplier":1.4,"allowManualPageTurn":false},"autoScroll":{"pointsPerSecond":72}}
            """.utf8))

        XCTAssertEqual(decoded.speech.pitchMultiplier, 1.4)
        XCTAssertFalse(decoded.speech.allowManualPageTurn)
        XCTAssertFalse(decoded.speech.skipParentheses)
        XCTAssertFalse(decoded.speech.skipSquareBrackets)
        XCTAssertFalse(decoded.speech.skipCJKBrackets)
        XCTAssertTrue(decoded.speech.pronunciationRules.isEmpty)
        XCTAssertEqual(decoded.autoScroll.pointsPerSecond, 72)
        XCTAssertTrue(decoded.autoScroll.edgeFadeEnabled)
    }

    func testDefaultsLeaveSpeechUnchangedAndEnableEdgeFade() {
        let speech = ViewerSettings.Speech()
        XCTAssertEqual(speech.pitchMultiplier, 1)
        XCTAssertTrue(speech.allowManualPageTurn)
        XCTAssertFalse(speech.skipParentheses)
        XCTAssertFalse(speech.skipSquareBrackets)
        XCTAssertFalse(speech.skipCJKBrackets)
        XCTAssertTrue(speech.pronunciationRules.isEmpty)
        XCTAssertTrue(ViewerSettings.AutoScroll().edgeFadeEnabled)
    }

    func testMalformedFieldsDoNotDropValidSiblings() throws {
        let decoded = try JSONDecoder().decode(ViewerSettings.self, from: Data("""
            {"speech":{"skipParentheses":"yes","skipSquareBrackets":true,"skipCJKBrackets":null,
              "pronunciationRules":[{"id":"invalid","source":"HP","spoken":"체력","caseSensitive":7}]},
             "autoScroll":{"pointsPerSecond":64,"edgeFadeEnabled":"no"}}
            """.utf8))
        let rule = try XCTUnwrap(decoded.speech.pronunciationRules.first)

        XCTAssertFalse(decoded.speech.skipParentheses)
        XCTAssertTrue(decoded.speech.skipSquareBrackets)
        XCTAssertFalse(decoded.speech.skipCJKBrackets)
        XCTAssertEqual(rule.source, "HP")
        XCTAssertEqual(rule.spoken, "체력")
        XCTAssertFalse(rule.caseSensitive)
        XCTAssertTrue(rule.isEnabled)
        XCTAssertEqual(decoded.autoScroll.pointsPerSecond, 64)
        XCTAssertTrue(decoded.autoScroll.edgeFadeEnabled)
    }

    func testRuleLimitRetainsFirst64OnInitializationMutationAndDecode() throws {
        let rules = (0..<65).map { ViewerSettings.TTSPronunciationRule(source: "Rule \($0)", spoken: "읽기") }
        let expected = Array(rules.prefix(64))
        var settings = ViewerSettings.Speech(pronunciationRules: rules)
        XCTAssertEqual(settings.pronunciationRules, expected)

        settings.pronunciationRules.append(rules[64])
        XCTAssertEqual(settings.pronunciationRules, expected)

        let rulesJSON = String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)
        let decoded = try JSONDecoder().decode(
            ViewerSettings.Speech.self, from: Data("{\"pronunciationRules\":\(rulesJSON)}".utf8)
        )
        XCTAssertEqual(decoded.pronunciationRules, expected)
    }

    func testSpeechAndAutoScrollRoundTrip() throws {
        let settings = ViewerSettings(
            speech: .init(
                pitchMultiplier: 1.5, allowManualPageTurn: false,
                skipParentheses: true, skipSquareBrackets: true, skipCJKBrackets: true,
                pronunciationRules: [.init(source: "HP", spoken: "체력", caseSensitive: true, isEnabled: false)]
            ),
            autoScroll: .init(pointsPerSecond: 85, edgeFadeEnabled: false)
        )
        let data = try JSONEncoder().encode(settings)

        XCTAssertEqual(try JSONDecoder().decode(ViewerSettings.self, from: data), settings)
    }
}
