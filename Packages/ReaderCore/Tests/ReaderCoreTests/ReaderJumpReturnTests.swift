import Foundation
import XCTest
@testable import ReaderCore

final class ReaderJumpReturnTests: XCTestCase {
    func testStartsEmpty() {
        var jump = ReaderJumpReturn<Int>()
        XCTAssertFalse(jump.isAvailable)
        XCTAssertTrue(jump.history.isEmpty)
        XCTAssertNil(jump.take(current: 3))
    }

    func testBackThenForwardSwapsPlaces() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        XCTAssertEqual(jump.location, 10)
        XCTAssertEqual(jump.direction, .back)

        XCTAssertEqual(jump.take(current: 82), 10)
        XCTAssertEqual(jump.direction, .forward)
        XCTAssertEqual(jump.location, 82)

        XCTAssertEqual(jump.take(current: 10), 82)
        XCTAssertEqual(jump.direction, .back)
        XCTAssertEqual(jump.location, 10)
    }

    func testBrowsingJumpsKeepTheFirstOrigin() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.willJump(from: 50, at: 130)
        jump.willJump(from: 70, at: 240)
        XCTAssertEqual(jump.take(current: 90), 10)
    }

    func testJumpAfterStayingStoresTheNewPlace() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.willJump(from: 50, at: 100 + ReaderJumpReturn<Int>.browsingInterval)
        XCTAssertEqual(jump.take(current: 90), 50)
    }

    func testJumpAfterGoingBackStartsFresh() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        XCTAssertEqual(jump.take(current: 80), 10)
        jump.willJump(from: 12, at: 101)
        XCTAssertEqual(jump.direction, .back)
        XCTAssertEqual(jump.take(current: 40), 12)
    }

    func testJumpAfterGoingForwardStartsFresh() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        XCTAssertEqual(jump.take(current: 80), 10)
        XCTAssertEqual(jump.take(current: 10), 80)
        jump.willJump(from: 85, at: 102)
        XCTAssertEqual(jump.take(current: 5), 85)
    }

    func testClockGoingBackwardsDoesNotKeepAStaleOrigin() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 500)
        jump.willJump(from: 50, at: 20)
        XCTAssertEqual(jump.take(current: 90), 50)
    }

    func testReturningToTheSamePlaceClears() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        XCTAssertNil(jump.take(current: 10))
        XCTAssertFalse(jump.isAvailable)
        XCTAssertEqual(jump.history, [10])
    }

    func testEPUBLocations() {
        var jump = ReaderJumpReturn<EPUBLocation>()
        let reading = EPUBLocation(chapterIndex: 2, chapterProgress: 0.4)
        let footnote = EPUBLocation(chapterIndex: 9, chapterProgress: 0.1)
        jump.willJump(from: reading, at: 1)
        XCTAssertEqual(jump.take(current: footnote), reading)
        XCTAssertEqual(jump.take(current: reading), footnote)
    }

    func testDisappearsAfterThreePageTurns() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)

        jump.didTurnPage()
        XCTAssertTrue(jump.isAvailable)
        XCTAssertEqual(jump.location, 10)

        jump.didTurnPage()
        XCTAssertTrue(jump.isAvailable)
        XCTAssertEqual(jump.location, 10)

        jump.didTurnPage()
        XCTAssertFalse(jump.isAvailable)
        XCTAssertNil(jump.location)
        XCTAssertEqual(jump.direction, .back)
        XCTAssertEqual(jump.history, [10])
        XCTAssertEqual(jump, ReaderJumpReturn<Int>())
    }

    func testNewJumpAfterClearingAppearsAgain() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.didTurnPage()
        jump.didTurnPage()
        jump.didTurnPage()
        XCTAssertFalse(jump.isAvailable)

        jump.willJump(from: 53, at: 110)
        XCTAssertTrue(jump.isAvailable)
        XCTAssertEqual(jump.location, 53)
        XCTAssertEqual(jump.direction, .back)
        XCTAssertEqual(jump.history, [53, 10])
        XCTAssertEqual(jump.take(current: 80), 53)
    }

    func testBrowsingJumpResetsPageTurnCount() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.didTurnPage()
        jump.didTurnPage()
        XCTAssertTrue(jump.isAvailable)

        jump.willJump(from: 52, at: 120)
        jump.didTurnPage()
        jump.didTurnPage()
        XCTAssertTrue(jump.isAvailable)
        XCTAssertEqual(jump.location, 10)

        jump.didTurnPage()
        XCTAssertFalse(jump.isAvailable)
    }

    func testTakingReturnResetsPageTurnCount() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.didTurnPage()
        jump.didTurnPage()

        XCTAssertEqual(jump.take(current: 52), 10)
        XCTAssertEqual(jump.direction, .forward)

        jump.didTurnPage()
        jump.didTurnPage()
        XCTAssertTrue(jump.isAvailable)
        XCTAssertEqual(jump.location, 52)

        jump.didTurnPage()
        XCTAssertFalse(jump.isAvailable)
    }

    func testPageTurnsWhenEmptyOrNonPositiveDoNothing() {
        var jump = ReaderJumpReturn<Int>()
        jump.didTurnPage()
        XCTAssertFalse(jump.isAvailable)

        jump.willJump(from: 10, at: 100)
        jump.didTurnPage(0)
        jump.didTurnPage(-2)
        XCTAssertTrue(jump.isAvailable)
        XCTAssertEqual(jump.location, 10)

        jump.didTurnPage(3)
        XCTAssertFalse(jump.isAvailable)
    }

    func testLargePageTurnCountDismissesWithoutOverflow() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.didTurnPage()
        jump.didTurnPage(.max)
        XCTAssertFalse(jump.isAvailable)
        XCTAssertEqual(jump.history, [10])
    }

    func testHistoryKeepsFiveNewestOriginsWhileBrowsing() {
        var jump = ReaderJumpReturn<Int>()
        for origin in 1...7 {
            jump.willJump(from: origin, at: Double(origin))
        }
        XCTAssertEqual(ReaderJumpReturn<Int>.maxHistory, 5)
        XCTAssertEqual(jump.history, [7, 6, 5, 4, 3])
        XCTAssertEqual(jump.location, 1)
    }

    func testRecordingAnExistingOriginMovesItToTheFront() {
        var jump = ReaderJumpReturn<Int>()
        for origin in 1...5 {
            jump.willJump(from: origin, at: Double(origin))
        }
        jump.willJump(from: 2, at: 6)
        XCTAssertEqual(jump.history, [2, 5, 4, 3, 1])
    }

    func testTakingHistoryEntryReturnsToItAndEnablesForwardJump() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.willJump(from: 30, at: 110)
        jump.willJump(from: 50, at: 120)
        jump.didTurnPage(2)

        XCTAssertEqual(jump.takeHistory(at: 1, current: 80), 30)
        XCTAssertEqual(jump.location, 80)
        XCTAssertEqual(jump.direction, .forward)
        XCTAssertEqual(jump.history, [80, 50, 30, 10])

        jump.didTurnPage()
        XCTAssertEqual(jump.take(current: 30), 80)
        XCTAssertEqual(jump.history, [80, 50, 30, 10])
    }

    func testInvalidOrCurrentHistoryEntryLeavesStateIntact() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        let before = jump
        XCTAssertNil(jump.takeHistory(at: -1, current: 20))
        XCTAssertNil(jump.takeHistory(at: 1, current: 20))
        XCTAssertNil(jump.takeHistory(at: 0, current: 10))
        XCTAssertEqual(jump, before)
        XCTAssertEqual(jump.history, before.history)
    }

    func testClearHistoryKeepsTheActiveReturn() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.willJump(from: 30, at: 110)
        jump.clearHistory()
        XCTAssertTrue(jump.history.isEmpty)
        XCTAssertEqual(jump.take(current: 50), 10)
    }

    func testClearResetsReturnAndHistory() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        jump.willJump(from: 30, at: 110)
        XCTAssertEqual(jump.take(current: 50), 10)
        jump.clear()
        XCTAssertEqual(jump, ReaderJumpReturn<Int>())
        XCTAssertTrue(jump.history.isEmpty)
    }
}

final class ReaderLaunchRestoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "ReaderLaunchRestoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    func testEnabledByDefault() {
        XCTAssertTrue(ReaderLaunchRestore(defaults: defaults).isEnabled)
    }

    func testOpenBookIsTakenOnce() {
        let restore = ReaderLaunchRestore(defaults: defaults)
        let id = UUID()
        restore.readerDidOpen(id, isPrivate: false)
        XCTAssertEqual(restore.takeBookToRestore(), id)
        XCTAssertNil(restore.takeBookToRestore())
    }

    func testClosedBookIsNotRestored() {
        let restore = ReaderLaunchRestore(defaults: defaults)
        restore.readerDidOpen(UUID(), isPrivate: false)
        restore.readerDidClose()
        XCTAssertNil(restore.takeBookToRestore())
    }

    func testPrivateBookIsNeverStored() {
        let restore = ReaderLaunchRestore(defaults: defaults)
        restore.readerDidOpen(UUID(), isPrivate: false)
        restore.readerDidOpen(UUID(), isPrivate: true)
        XCTAssertNil(defaults.string(forKey: ReaderLaunchRestore.bookKey))
        XCTAssertNil(restore.takeBookToRestore())
    }

    func testTurnedOffRestoresNothingAndDropsTheStoredBook() {
        let restore = ReaderLaunchRestore(defaults: defaults)
        restore.readerDidOpen(UUID(), isPrivate: false)
        defaults.set(false, forKey: ReaderLaunchRestore.enabledKey)
        XCTAssertFalse(restore.isEnabled)
        XCTAssertNil(restore.takeBookToRestore())
        defaults.set(true, forKey: ReaderLaunchRestore.enabledKey)
        XCTAssertNil(restore.takeBookToRestore())
    }

    func testGarbageIsIgnored() {
        defaults.set("not-a-uuid", forKey: ReaderLaunchRestore.bookKey)
        XCTAssertNil(ReaderLaunchRestore(defaults: defaults).takeBookToRestore())
    }
}
