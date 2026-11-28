import ArchiveKit
import XCTest

final class ArchiveEntrySecurityTests: XCTestCase {
    func testRejectsEscapesAbsolutePathsAndLinks() throws {
        for path in ["../page.jpg", "a/../page.jpg", "/page.jpg", "C:/page.jpg", "\\server\\page.jpg",
                     "a/./page.jpg", "a//page.jpg", "a/\0page.jpg", ""] {
            var security = ArchiveEntrySecurity(limits: .comicBook)
            XCTAssertThrowsError(try security.register(path: path, kind: .file, uncompressedBytes: 1)) {
                XCTAssertEqual($0 as? ArchiveOpenError, .unsafePath(path))
            }
        }
        for kind in [ArchiveEntry.Kind.symlink, .hardlink] {
            var security = ArchiveEntrySecurity(limits: .comicBook)
            XCTAssertThrowsError(try security.register(path: "safe.jpg", kind: kind, uncompressedBytes: 0)) {
                XCTAssertEqual($0 as? ArchiveOpenError, .disallowedLink("safe.jpg"))
            }
        }
    }

    func testChargesAllEntriesAndRejectsBudgetsWithoutOverflow() throws {
        let limits = ArchiveOpenLimits(maxEntryCount: 2, maxTotalUncompressedBytes: 7, maxEntryBytes: 4)
        var count = ArchiveEntrySecurity(limits: limits)
        try count.register(path: "empty/", kind: .directory, uncompressedBytes: 0)
        try count.register(path: "._hidden", kind: .file, uncompressedBytes: 4)
        XCTAssertThrowsError(try count.register(path: "page.jpg", kind: .file, uncompressedBytes: 1)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 2))
        }
        var entry = ArchiveEntrySecurity(limits: limits)
        XCTAssertThrowsError(try entry.register(path: "page.jpg", kind: .file, uncompressedBytes: UInt64.max)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .entryTooLarge(limit: 4))
        }
        var total = ArchiveEntrySecurity(limits: limits)
        try total.register(path: "a.jpg", kind: .file, uncompressedBytes: 4)
        XCTAssertThrowsError(try total.register(path: "b.jpg", kind: .file, uncompressedBytes: 4)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .totalUncompressedLimitExceeded(limit: 7))
        }
    }

    func testActualOutputCannotExceedCallerCapOrDeclaredSlot() {
        XCTAssertThrowsError(try ArchiveEntrySecurity.checkOutputSize(5, declared: 6, callerLimit: 4, limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveReadError, .outputLimitExceeded(limit: 4))
        }
        XCTAssertThrowsError(try ArchiveEntrySecurity.checkOutputSize(5, declared: 4, callerLimit: 6, limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry)
        }
    }
}
