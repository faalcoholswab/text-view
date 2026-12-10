import ReaderCore
import XCTest

final class ReaderJumpTargetParserTests: XCTestCase {
    func testPagesAcceptOneBasedNumbersAndPageSuffixes() {
        let kinds: [ReaderJumpTargetKind] = [.page(total: 1_250)]
        for (text, index) in [("1", 0), ("1,250", 1_249), ("42쪽", 41), ("42p", 41),
                              ("42P", 41), ("４２", 41), ("\t１，２５０ 쪽\n", 1_249)] {
            XCTAssertEqual(ReaderJumpTargetParser.parse(text, allowing: kinds), .index(index), text)
        }
        XCTAssertEqual(ReaderJumpTargetParser.parse("1,000,000", allowing: [.page(total: 1_000_000)]), .index(999_999))
    }

    func testPagesRejectOutOfRangeAndMalformedInput() {
        let kinds: [ReaderJumpTargetKind] = [.page(total: 1_250)]
        for text in ["", " \t\n", "0", "1251", "-1", "12abc", "1,25", "1,2,50", "42.5", "4 2", "42장", "42%"] {
            XCTAssertNil(ReaderJumpTargetParser.parse(text, allowing: kinds), text)
        }
        XCTAssertNil(ReaderJumpTargetParser.parse("1", allowing: [.page(total: 0)]))
        XCTAssertNil(ReaderJumpTargetParser.parse("1", allowing: [.page(total: -1)]))
    }

    func testIntegerParsingChecksOverflow() {
        let kinds: [ReaderJumpTargetKind] = [.page(total: .max), .percent]
        XCTAssertEqual(ReaderJumpTargetParser.parse(String(Int.max), allowing: kinds), .index(Int.max - 1))
        XCTAssertNil(ReaderJumpTargetParser.parse(String(Int.max) + "0", allowing: kinds))
        XCTAssertNil(ReaderJumpTargetParser.parse("1,000,000,000,000,000,000,000", allowing: kinds))
    }

    func testChaptersAcceptChapterAffixes() {
        let kinds: [ReaderJumpTargetKind] = [.chapter(total: 12)]
        for (text, index) in [("3", 2), ("제3장", 2), ("제3", 2), ("12화", 11), ("제 １２ 화", 11)] {
            XCTAssertEqual(ReaderJumpTargetParser.parse(text, allowing: kinds), .index(index), text)
        }
    }

    func testChaptersRejectOutOfRangeAndMixedAffixes() {
        let kinds: [ReaderJumpTargetKind] = [.chapter(total: 12), .page(total: 20)]
        for text in ["0장", "제13화", "-1장", "제12쪽", "12장화", "제제3장", "제장"] {
            XCTAssertNil(ReaderJumpTargetParser.parse(text, allowing: kinds), text)
        }
        XCTAssertNil(ReaderJumpTargetParser.parse("3p", allowing: [.chapter(total: 12)]))
        XCTAssertNil(ReaderJumpTargetParser.parse("1", allowing: [.chapter(total: 0)]))
        XCTAssertNil(ReaderJumpTargetParser.parse("1화", allowing: [.chapter(total: -1)]))
    }

    func testPercentAcceptsDecimalSeparatorsAndOptionalUnit() {
        for (text, fraction) in [("0%", 0.0), ("50%", 0.5), ("42.5%", 0.425), ("100%", 1.0),
                                 ("100,00%", 1.0), ("３７．５％", 0.375), ("42,5%", 0.425),
                                 ("1,234%", 1.234 / 100), ("50", 0.5), ("37,5", 0.375), (".5%", 0.005)] {
            XCTAssertEqual(ReaderJumpTargetParser.parse(text, allowing: [.percent]), .fraction(fraction), text)
        }
    }

    func testPercentRejectsOutOfRangeAndMalformedInput() {
        for text in ["", "%", "100.1%", "100.0000000000000001%", "-5%", "-0%", "NaN%", "inf%",
                     "1e1%", "50%%", "50.%", "50,%", "1,2.3%", "50p", "٥٠%"] {
            XCTAssertNil(ReaderJumpTargetParser.parse(text, allowing: [.percent]), text)
        }
    }

    func testPageAndPercentDistinguishIntegersAndDecimals() {
        let kinds: [ReaderJumpTargetKind] = [.page(total: 500), .percent]
        XCTAssertEqual(ReaderJumpTargetParser.parse("250", allowing: kinds), .index(249))
        XCTAssertEqual(ReaderJumpTargetParser.parse("50%", allowing: kinds), .fraction(0.5))
        XCTAssertEqual(ReaderJumpTargetParser.parse("50.5", allowing: kinds), .fraction(0.505))
        XCTAssertEqual(ReaderJumpTargetParser.parse("50,5", allowing: kinds), .fraction(0.505))
        XCTAssertEqual(ReaderJumpTargetParser.parse("0,125", allowing: kinds), .fraction(0.00125))
        XCTAssertNil(ReaderJumpTargetParser.parse("0", allowing: kinds))
        XCTAssertNil(ReaderJumpTargetParser.parse("1,234", allowing: kinds))
        XCTAssertNil(ReaderJumpTargetParser.parse("50,5쪽", allowing: kinds))
        XCTAssertEqual(ReaderJumpTargetParser.parse("1,234", allowing: [.percent, .page(total: 2_000)]), .index(1_233))
    }

    func testChapterAndPercentDistinguishIntegersAndDecimals() {
        let kinds: [ReaderJumpTargetKind] = [.chapter(total: 40), .percent]
        XCTAssertEqual(ReaderJumpTargetParser.parse("3", allowing: kinds), .index(2))
        XCTAssertEqual(ReaderJumpTargetParser.parse("제3장", allowing: kinds), .index(2))
        XCTAssertEqual(ReaderJumpTargetParser.parse("12화", allowing: kinds), .index(11))
        XCTAssertEqual(ReaderJumpTargetParser.parse("50％", allowing: kinds), .fraction(0.5))
        XCTAssertEqual(ReaderJumpTargetParser.parse("50.5", allowing: kinds), .fraction(0.505))
        XCTAssertEqual(ReaderJumpTargetParser.parse("50,5", allowing: kinds), .fraction(0.505))
        XCTAssertNil(ReaderJumpTargetParser.parse("50", allowing: kinds))
        XCTAssertNil(ReaderJumpTargetParser.parse("제5.5화", allowing: kinds))
    }

    func testEmptyAllowedKindsRejectInput() {
        XCTAssertNil(ReaderJumpTargetParser.parse("1", allowing: []))
        XCTAssertNil(ReaderJumpTargetParser.parse("50%", allowing: []))
    }
}
