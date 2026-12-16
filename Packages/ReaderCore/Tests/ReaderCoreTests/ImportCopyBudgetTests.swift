import ReaderCore
import XCTest

final class ImportCopyBudgetTests: XCTestCase {
    private let mib: UInt64 = 1_024 * 1_024

    func test80MiBFileFitsAtFirstCheckWith160MiBInitiallyFree() {
        let written = 63 * mib
        let freshBudget = 160 * mib - 64 * mib - written
        let required = ImportCopyBudget.requiredBytes(
            reportedSize: 80 * mib, written: written, blockCount: mib, interval: 64 * mib
        )
        XCTAssertEqual(required, 17 * mib)
        XCTAssertLessThanOrEqual(required, freshBudget)
    }

    func testLargeRemainderStillRequiresFullInterval() {
        let required = ImportCopyBudget.requiredBytes(
            reportedSize: .max, written: 63 * mib, blockCount: mib, interval: 64 * mib
        )
        XCTAssertEqual(required, 64 * mib)
    }

    func testPartialFinalIntervalIncludesCurrentBlock() {
        let required = ImportCopyBudget.requiredBytes(
            reportedSize: 128 * mib + 4_096, written: 127 * mib, blockCount: mib, interval: 64 * mib
        )
        XCTAssertEqual(required, mib + 4_096)
    }

    func testWritingPastReportedSizeStillRequiresCurrentBlock() {
        let required = ImportCopyBudget.requiredBytes(
            reportedSize: 62 * mib, written: 63 * mib, blockCount: mib, interval: 64 * mib
        )
        XCTAssertEqual(required, mib)
    }

    func testZeroWrittenUsesFullReportedSizeBelowInterval() {
        let required = ImportCopyBudget.requiredBytes(
            reportedSize: 8 * mib, written: 0, blockCount: mib, interval: 64 * mib
        )
        XCTAssertEqual(required, 8 * mib)
    }
}
