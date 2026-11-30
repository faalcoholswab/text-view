import Foundation
import XCTest
@testable import ReaderCore

final class ReaderJumpReturnTests: XCTestCase {
    func testStartsEmpty() {
        var jump = ReaderJumpReturn<Int>()
        XCTAssertFalse(jump.isAvailable)
        XCTAssertNil(jump.take(current: 3))
    }

    func testBackThenForwardSwapsPlaces() {
        var jump = ReaderJumpReturn<Int>()
        jump.willJump(from: 10, at: 100)
        XCTAssertEqual(jump.location, 10)
        XCTAssertEqual(jump.direction, .back)

        // The jump landed on 80 and the reader turned to 82.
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
        // Each jump restarts the window, so a long run of quick jumps still keeps the first place.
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
    }

    func testEPUBLocations() {
        var jump = ReaderJumpReturn<EPUBLocation>()
        let reading = EPUBLocation(chapterIndex: 2, chapterProgress: 0.4)
        let footnote = EPUBLocation(chapterIndex: 9, chapterProgress: 0.1)
        jump.willJump(from: reading, at: 1)
        XCTAssertEqual(jump.take(current: footnote), reading)
        XCTAssertEqual(jump.take(current: reading), footnote)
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
