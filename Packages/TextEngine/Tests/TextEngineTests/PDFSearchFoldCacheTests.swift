import Foundation
import XCTest
@testable import TextEngine

final class PDFSearchFoldCacheTests: XCTestCase {
    private func locations(_ query: String, in page: String) throws -> [Int] {
        try PDFSearchMatcher(query: query).matches(in: page).ranges.map(\.location)
    }

    func testRepeatedHangulSyllablesMatchAtEveryOccurrence() throws {
        let page = String(repeating: "가나다 ", count: 50)
        XCTAssertEqual(try locations("가나", in: page), Array(stride(from: 0, to: 200, by: 4)))
        XCTAssertEqual(try locations("다 가", in: page), Array(stride(from: 2, to: 196, by: 4)))
    }

    func testCachedFoldsKeepWidthDiacriticAndCaseEquivalence() throws {
        let page = "ＡＢＣ abc Résumé RESUME ｶﾞｷﾞ ガギ"
        XCTAssertEqual(try locations("abc", in: page), [0, 4])
        XCTAssertEqual(try locations("resume", in: page), [8, 15])
        XCTAssertEqual(try locations("ガギ", in: page), [22, 27])
    }

    func testSurrogatePairsAdvanceUTF16OffsetsBeforeCachedUnits() throws {
        let page = "😀가나 😀😀가나"
        let result = try PDFSearchMatcher(query: "가나").matches(in: page)
        XCTAssertEqual(result.ranges, [NSRange(location: 2, length: 2), NSRange(location: 9, length: 2)])
    }

    func testDecomposedInputMatchesComposedQueryAfterCachedSingleScalarUnits() throws {
        let page = "e\u{301}cole école ECOLE"
        XCTAssertEqual(try locations("école", in: page), [0, 7, 13])
    }

    func testTruncationStillHonorsTheLimitWithCachedUnits() throws {
        let result = try PDFSearchMatcher(query: "한").matches(in: String(repeating: "한", count: 10), maxResults: 3)
        XCTAssertEqual(result.ranges.map(\.location), [0, 1, 2])
        XCTAssertTrue(result.isTruncated)
    }
}
