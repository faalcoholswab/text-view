import Foundation
import ReaderCore
import XCTest

final class SeriesIndexParserTests: XCTestCase {
    func testLocalizedGroupingAndAlternateDecimalSeparator() {
        let ko = Locale(identifier: "ko_KR")
        let de = Locale(identifier: "de_DE")
        XCTAssertEqual(SeriesIndexParser.parse("  1,000 ", locale: ko), 1000)
        XCTAssertEqual(SeriesIndexParser.parse("1,234.5", locale: ko), 1234.5)
        XCTAssertEqual(SeriesIndexParser.parse("1.5", locale: ko), 1.5)
        XCTAssertEqual(SeriesIndexParser.parse("1,5", locale: ko), 1.5)
        XCTAssertEqual(SeriesIndexParser.parse("1.234,5", locale: de), 1234.5)
        XCTAssertEqual(SeriesIndexParser.parse("1,000", locale: de), 1)
        XCTAssertEqual(SeriesIndexParser.parse("1.5", locale: de), 1.5)
        XCTAssertEqual(SeriesIndexParser.parse("0", locale: ko), 0)
    }

    func testRejectsPartialNumbersAndNonfiniteValues() {
        for input in ["", "  ", "2권", "1.2.3", "1,2,3", "3abc", "∞", "1e999", "NaN", "-1"] {
            XCTAssertNil(SeriesIndexParser.parse(input, locale: Locale(identifier: "ko_KR")), input)
        }
    }
}
