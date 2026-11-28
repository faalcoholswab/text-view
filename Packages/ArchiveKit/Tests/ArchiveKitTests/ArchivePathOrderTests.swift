import ArchiveKit
import XCTest

final class ArchivePathOrderTests: XCTestCase {
    func testNaturalFolderAndPageOrder() {
        let paths = ["0.jpg", "vol10/1.jpg", "vol2/10.jpg", "Vol2/2.jpg", "vol2/1.jpg", "vol2/"]
        XCTAssertEqual(paths.sorted(by: ArchivePathOrder.areInIncreasingOrder), [
            "vol2/", "vol2/1.jpg", "Vol2/2.jpg", "vol2/10.jpg", "vol10/1.jpg", "0.jpg",
        ])
    }

    func testArbitrarilyLongNumbersAndLeadingZeros() {
        let paths = ["n9999999999999999999999999999", "n0002a", "n2b", "n02", "n2", "n0", "n00",
                     "n10000000000000000000000000000"]
        XCTAssertEqual(paths.sorted(by: ArchivePathOrder.areInIncreasingOrder), [
            "n0", "n00", "n2", "n02", "n0002a", "n2b",
            "n9999999999999999999999999999", "n10000000000000000000000000000",
        ])
    }

    func testCanonicalFolderSpellingsSortTogetherByPageNumber() {
        let nfc = "Caf\u{00E9}"
        let nfd = "Cafe\u{0301}"
        let paths = ["\(nfd)/10.jpg", "\(nfc)/1.jpg", "\(nfd)/2.jpg", "\(nfc)/2.jpg"]
        let expected = ["\(nfc)/1.jpg", "\(nfd)/2.jpg", "\(nfc)/2.jpg", "\(nfd)/10.jpg"]
        let sorted = paths.sorted(by: ArchivePathOrder.areInIncreasingOrder)
        XCTAssertEqual(sorted.map { Array($0.utf8) }, expected.map { Array($0.utf8) })
    }

    func testRawUTF8BreaksFoldedTies() {
        let paths = ["ß2", "ss2", "Ss2", "SS2", "SS1"]
        let expected = ["SS1", "SS2", "Ss2", "ss2", "ß2"]
        let order = ArchivePathOrder.areInIncreasingOrder
        XCTAssertEqual(paths.sorted(by: order), expected)
        for (index, value) in expected.enumerated() {
            XCTAssertFalse(order(value, value))
            for next in expected.dropFirst(index + 1) {
                XCTAssertTrue(order(value, next))
                XCTAssertFalse(order(next, value))
            }
        }
    }
}
