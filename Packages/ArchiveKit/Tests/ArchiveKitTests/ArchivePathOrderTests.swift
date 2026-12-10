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

    func testPrecomputedSortMatchesComparatorVerbatimAcrossMixedPaths() {
        let folders = ["책", "단편", "서울", "한글", "한글", "Caf\u{00E9}", "Cafe\u{0301}", "CAFE\u{0301}"]
        let names = ["쪽", "Page", "page", "Straße", "STRASSE", "Σ", "ς", "σ", "q\u{0301}"]
        let numbers = ["0", "00", "000", "1", "001", "02", "0002", "2", "10", String(repeating: "9", count: 200),
                       "1" + String(repeating: "0", count: 200)]
        var paths = ["", "/", "//", "책", "책/", "책//서울/", "책/서울/", "책/서울", "책/서울/2.jpg", "책/서울/2.jpg"]
        var random = ArchivePropertyRandom(seed: 0xE4)
        for _ in 0..<600 {
            let folder = folders[Int(random.next() % UInt64(folders.count))]
            let name = names[Int(random.next() % UInt64(names.count))]
            let volume = numbers[Int(random.next() % UInt64(numbers.count))]
            let page = numbers[Int(random.next() % UInt64(numbers.count))]
            paths.append("책/\(folder)/권\(volume)/\(name)\(page).jpg")
        }
        let expected = paths.sorted(by: ArchivePathOrder.areInIncreasingOrder)
        XCTAssertEqual(ArchivePathOrder.sorted(paths).map { Array($0.utf8) }, expected.map { Array($0.utf8) })

        let items = Array(paths.enumerated())
        var projections = 0
        let sorted = ArchivePathOrder.sorted(items) { item in
            projections += 1
            return item.element
        }
        XCTAssertEqual(projections, items.count)
        XCTAssertEqual(sorted.map { $0.offset }, items.sorted {
            ArchivePathOrder.areInIncreasingOrder($0.element, $1.element)
        }.map { $0.offset })
    }
}
