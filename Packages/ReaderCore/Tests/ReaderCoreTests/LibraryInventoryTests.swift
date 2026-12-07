import Foundation
import ReaderCore
import XCTest

final class LibraryInventoryTests: XCTestCase {
    func testFailedRetryKeepsTheRecoveryRowsUntilAScanSucceeds() {
        let missing = UUID()
        let conflicted = UUID()
        let orphan = Book(title: "orphan.txt", format: .plainText, relativePath: "Library/orphan.txt", fileSizeBytes: 3)
        var shown = LibraryInventory(missing: [missing], orphans: [orphan])
        shown.showRecoveryConflicts([conflicted])

        let afterFailure = shown.updated(by: nil)

        XCTAssertEqual(afterFailure.missing, [missing])
        XCTAssertEqual(afterFailure.orphans, [orphan])
        XCTAssertEqual(afterFailure.recoveryConflicts, [conflicted])
        XCTAssertTrue(afterFailure.unfinishedImports)

        let afterSuccess = afterFailure.updated(by: LibraryInventory())

        XCTAssertTrue(afterSuccess.missing.isEmpty)
        XCTAssertTrue(afterSuccess.orphans.isEmpty)
        XCTAssertTrue(afterSuccess.recoveryConflicts.isEmpty)
        XCTAssertFalse(afterSuccess.unfinishedImports)
    }
}
