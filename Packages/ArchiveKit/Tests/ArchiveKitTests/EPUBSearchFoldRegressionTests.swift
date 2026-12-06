import Foundation
import XCTest
@testable import ArchiveKit

final class EPUBSearchFoldRegressionTests: XCTestCase {
    private func search(_ query: String, in chapters: [String]) throws -> [EPUBSearchResult] {
        try EPUBSearchEngine.search(
            query, chapterCount: chapters.count, chapterTitle: { "Chapter \($0)" }, chapterText: { chapters[$0] }
        )
    }

    func testCaselessRangesNeverChangeWhenLowercased() {
        let ranges: [ClosedRange<UInt32>] = [
            0x2000...0x206F, 0x3000...0x30FF, 0x3130...0x318F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3,
        ]
        for range in ranges {
            for value in range {
                guard let scalar = Unicode.Scalar(value) else { continue }
                XCTAssertTrue(EPUBSearchEngine.isCaseless(value))
                XCTAssertFalse(scalar.properties.changesWhenLowercased, "U+\(String(value, radix: 16))")
            }
        }
        XCTAssertFalse(EPUBSearchEngine.isCaseless(0x2126))
        XCTAssertFalse(EPUBSearchEngine.isCaseless(0x0130))
    }

    func testUppercaseAfterAnUncomposableCombiningMarkKeepsEveryScalarOnce() throws {
        let results = try search("q\u{301}z", in: ["xQ\u{301}Zy"])
        XCTAssertEqual(results.map(\.occurrenceIndex), [0])
        XCTAssertEqual(results.first?.snippet, "xQ\u{301}Zy")
        XCTAssertTrue(try search("qq", in: ["xQ\u{301}Zy"]).isEmpty)
    }

    func testMixedKoreanAndLatinCaseFoldingFindsEveryOccurrence() throws {
        let chapter = "강물이 반짝였다 LANTERN 등불 lantern Lantern 강물이"
        XCTAssertEqual(try search("lantern", in: [chapter]).map(\.occurrenceIndex), [0, 1, 2])
        XCTAssertEqual(try search("강물이", in: [chapter, chapter]).map(\.chapterIndex), [0, 0, 1, 1])
    }

    func testLengthChangingLowercaseMappingsStayUnfolded() throws {
        XCTAssertEqual(try search("i̇", in: ["İ i̇"]).count, 1)
        XCTAssertEqual(try search("ω", in: ["ΩΩ Ω"]).count, 3)
    }
}
