import XCTest
@testable import ReaderCore

final class ReaderPowerAssessmentTests: XCTestCase {
    func testReducedFromSeriousHeatOrLowPowerMode() {
        for level in ReaderThermalLevel.allCases {
            let normal = ReaderPowerAssessment(thermal: level)
            XCTAssertEqual(normal.reduced, level >= .serious, "\(level)")
            XCTAssertEqual(normal.critical, level == .critical, "\(level)")
            let lowPower = ReaderPowerAssessment(thermal: level, lowPowerMode: true)
            XCTAssertTrue(lowPower.reduced, "\(level)")
            XCTAssertEqual(lowPower.critical, level == .critical, "\(level)")
        }
    }

    func testReducedScalesDecodingAndCoverConcurrency() {
        let normal = ReaderPowerAssessment()
        XCTAssertEqual(normal.decodeScale, 1)
        XCTAssertEqual(normal.coverDecodeConcurrency, 2)
        let reduced = ReaderPowerAssessment(thermal: .fair, lowPowerMode: true)
        XCTAssertEqual(reduced.decodeScale, 0.75)
        XCTAssertEqual(reduced.coverDecodeConcurrency, 1)
    }

    func testSameReadingPositionIgnoresTimestampOnly() {
        let book = UUID()
        let first = ReadingProgress(bookID: book, byteOffset: 120, fraction: 0.25, updatedAt: Date(timeIntervalSince1970: 1))
        let later = ReadingProgress(bookID: book, byteOffset: 120, fraction: 0.25, updatedAt: Date(timeIntervalSince1970: 99))
        XCTAssertTrue(first.hasSameReadingPosition(as: later))
        XCTAssertNotEqual(first, later)
        XCTAssertFalse(first.hasSameReadingPosition(as: ReadingProgress(bookID: book, byteOffset: 121, fraction: 0.25)))
        XCTAssertFalse(first.hasSameReadingPosition(as: ReadingProgress(bookID: book, byteOffset: 120, fraction: 0.3)))
        XCTAssertFalse(first.hasSameReadingPosition(as: ReadingProgress(bookID: UUID(), byteOffset: 120, fraction: 0.25)))
    }
}
