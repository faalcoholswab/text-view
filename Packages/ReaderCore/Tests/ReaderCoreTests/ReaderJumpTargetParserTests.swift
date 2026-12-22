import ReaderCore
import XCTest

final class ReaderJumpTargetParserTests: XCTestCase {
    func testReadsPageNumbersAsPeopleTypeThem() {
        for (text, index) in [
            ("1", 0), ("0007", 6), ("1250", 1_249), ("1,250", 1_249), (" 12 ", 11), ("12쪽", 11), ("12 p", 11),
            ("12P", 11), ("１２", 11)
        ] {
            XCTAssertEqual(ReaderJumpTargetParser.page(from: text, total: 1_250), index, text)
        }
    }

    func testRejectsAnythingThatIsNotAPageOfThisBook() {
        for text in ["", " ", "0", "-1", "1251", "12.5", "50%", "3장", "12화", "제3장", "1,2", "12,50", "0,125", "쪽", "٣", "a"] {
            XCTAssertNil(ReaderJumpTargetParser.page(from: text, total: 1_250), text)
        }
        XCTAssertNil(ReaderJumpTargetParser.page(from: "1", total: 0))
        XCTAssertNil(ReaderJumpTargetParser.page(from: String(Int.max) + "0", total: .max))
        XCTAssertEqual(ReaderJumpTargetParser.page(from: String(Int.max), total: .max), Int.max - 1)
    }
}
