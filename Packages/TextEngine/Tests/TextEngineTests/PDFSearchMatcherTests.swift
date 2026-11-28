import Foundation
import TextEngine
import XCTest

final class PDFSearchMatcherTests: XCTestCase {
    func testHangulSpansOriginalJamoAndPrecomposedSyllables() throws {
        let jamo = "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}"
        try assertMatches(in: "x\(jamo) 한글", query: "한글",
                          ranges: [NSRange(location: 1, length: 6), NSRange(location: 8, length: 2)],
                          originals: [jamo, "한글"])
        try assertMatches(in: "각 가", query: "\u{1100}\u{1161}",
                          ranges: [NSRange(location: 2, length: 1)], originals: ["가"])
    }

    func testWidthAndCaseFoldingMapsBackToOriginalGlyphs() throws {
        try assertMatches(in: "ＡｂＣ abc", query: "AbC",
                          ranges: [NSRange(location: 0, length: 3), NSRange(location: 4, length: 3)],
                          originals: ["ＡｂＣ", "abc"])
        try assertMatches(in: "ｶﾞ ガ", query: "ガ",
                          ranges: [NSRange(location: 0, length: 2), NSRange(location: 3, length: 1)],
                          originals: ["ｶﾞ", "ガ"])
    }

    func testDiacriticsStayInOriginalRange() throws {
        try assertMatches(in: "cafe\u{301} CAFÉ", query: "cafe",
                          ranges: [NSRange(location: 0, length: 5), NSRange(location: 6, length: 4)],
                          originals: ["cafe\u{301}", "CAFÉ"])
    }

    func testOverlappingCandidatesAreSkippedButAdjacentMatchesAreReturned() throws {
        try assertMatches(in: "aaaaa", query: "aa",
                          ranges: [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)],
                          originals: ["aa", "aa"])
    }

    func testCaseFoldExpansionCannotBeSplit() throws {
        try assertMatches(in: "ßs", query: "s",
                          ranges: [NSRange(location: 1, length: 1)], originals: ["s"])
        try assertMatches(in: "ß", query: "SS",
                          ranges: [NSRange(location: 0, length: 1)], originals: ["ß"])
    }

    func testEmojiOffsetsUseUTF16AndKeepSurrogatePairs() throws {
        try assertMatches(in: "🪴a👩🏽‍💻z👩🏽‍💻", query: "👩🏽‍💻",
                          ranges: [NSRange(location: 3, length: 7), NSRange(location: 11, length: 7)],
                          originals: ["👩🏽‍💻", "👩🏽‍💻"])
    }

    func testLimitOnlyReportsTruncationForAnAdditionalMatch() throws {
        let matcher = try PDFSearchMatcher(query: "a")
        let capped = try matcher.matches(in: "aaa", maxResults: 2)
        XCTAssertEqual(capped.ranges, [NSRange(location: 0, length: 1), NSRange(location: 1, length: 1)])
        XCTAssertTrue(capped.isTruncated)
        XCTAssertFalse(try matcher.matches(in: "aa but no more", maxResults: 2).isTruncated)
        let probe = try matcher.matches(in: "A", maxResults: 0)
        XCTAssertTrue(probe.ranges.isEmpty)
        XCTAssertTrue(probe.isTruncated)
    }

    func testBlankQueryDoesNotMatch() throws {
        let result = try PDFSearchMatcher(query: " \n").matches(in: "    ")
        XCTAssertTrue(result.ranges.isEmpty)
        XCTAssertFalse(result.isTruncated)
    }

    private func assertMatches(in text: String, query: String, ranges: [NSRange], originals: [String],
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let result = try PDFSearchMatcher(query: query).matches(in: text)
        XCTAssertEqual(result.ranges, ranges, file: file, line: line)
        guard result.ranges == ranges else { return }
        let source = text as NSString
        // Swift String equality treats composed/decomposed strings as equal. Compare the actual code units.
        XCTAssertEqual(result.ranges.map { Array(source.substring(with: $0).utf16) },
                       originals.map { Array($0.utf16) }, file: file, line: line)
        XCTAssertFalse(result.isTruncated, file: file, line: line)
    }
}
