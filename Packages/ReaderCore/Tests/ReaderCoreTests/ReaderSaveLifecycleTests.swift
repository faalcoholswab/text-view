import Foundation
import ReaderCore
import XCTest

final class ReaderSaveLifecycleTests: XCTestCase {
    private let book = UUID()
    private let start = ContinuousClock.now
    private let date = Date(timeIntervalSince1970: 0)

    func testIdleDeadlineMovesWithTheLastConfirmedChange() {
        var save = ReaderSaveLifecycle<UInt64>(shown: 0)
        XCTAssertEqual(deadline(change(10, at: 0, in: &save)), time(3))
        XCTAssertEqual(deadline(change(20, at: 2, in: &save)), time(5))
        let effects = save.handle(.timerFired)
        XCTAssertEqual(writes(effects).map(\.progress.byteOffset), [20])
        XCTAssertFalse(assertsBackground(effects))
        XCTAssertEqual(deadline(change(30, at: 6, in: &save)), time(9))
    }

    func testContinuousChangesFlushAtFifteenSecondsWithoutWaitingForIdle() {
        var save = ReaderSaveLifecycle<UInt64>(shown: 0)
        for second in stride(from: 0, through: 12, by: 2) {
            XCTAssertEqual(deadline(change(UInt64(second + 1), at: second, in: &save)), time(second + 3))
        }
        XCTAssertEqual(deadline(change(14, at: 14, in: &save)), time(15))
        let effects = change(15, at: 15, in: &save)
        XCTAssertEqual(writes(effects).map(\.progress.byteOffset), [15])
        XCTAssertFalse(assertsBackground(effects))
    }

    func testLeavingForegroundFlushesAndLateChangesDoNotWaitForATimer() {
        var save = ReaderSaveLifecycle<UInt64>(shown: 0)
        _ = change(10, at: 0, in: &save)
        let inactive = save.handle(.flush(background: true))
        XCTAssertEqual(writes(inactive).map(\.progress.byteOffset), [10])
        XCTAssertTrue(assertsBackground(inactive))
        XCTAssertTrue(writes(save.handle(.timerFired)).isEmpty)

        let background = change(20, at: 1, in: &save, foreground: false)
        XCTAssertEqual(writes(background).map(\.progress.byteOffset), [20])
        XCTAssertTrue(assertsBackground(background))
        XCTAssertNil(deadline(background))
    }

    func testOverlappingSceneTransitionsStartOneSamplePerInactiveInterval() {
        let orders: [[ReaderSaveSceneState.Event]] = [
            [.willResignActive, .sceneBecameInactive, .sceneBecameInactive],
            [.sceneBecameInactive, .willResignActive, .sceneBecameInactive],
        ]
        for events in orders {
            var scene = ReaderSaveSceneState()
            var save = ReaderSaveLifecycle<UInt64>(shown: 0)
            _ = change(25, at: 0, in: &save)
            var samples = 0
            var written: [UInt64] = []
            for event in events where scene.shouldFlush(event) {
                samples += 1
                let effects = save.handle(.flush(background: true))
                written += writes(effects).map(\.progress.byteOffset)
                XCTAssertTrue(assertsBackground(effects))
            }
            XCTAssertEqual(samples, 1)
            XCTAssertEqual(written, [25])
            XCTAssertFalse(scene.shouldFlush(.sceneBecameActive))
            XCTAssertTrue(scene.shouldFlush(.sceneBecameInactive))
        }
    }

    func testBackgroundCloseAndReopenIgnoreFailuresFromTheClosedReader() throws {
        var save = ReaderSaveLifecycle<UInt64>(shown: 0)
        _ = change(40, at: 0, in: &save)
        let beforeClose = try XCTUnwrap(writes(save.handle(.flush(background: true))).first)
        XCTAssertTrue(writes(save.handle(.close)).isEmpty)
        XCTAssertTrue(save.handle(.close).isEmpty)
        _ = save.handle(.open)
        _ = save.handle(.writeFailed(beforeClose))
        XCTAssertTrue(writes(save.handle(.flush(background: false))).isEmpty)
        _ = change(60, at: 1, in: &save)
        XCTAssertEqual(writes(save.handle(.close)).map(\.progress.byteOffset), [60])
    }

    func testFailureCannotReplaceNewerPendingOrAlreadyEnqueuedProgress() throws {
        var save = ReaderSaveLifecycle<UInt64>(shown: 0)
        let old = try XCTUnwrap(writes(change(25, at: 0, in: &save, foreground: false)).first)
        _ = change(75, at: 1, in: &save)
        _ = save.handle(.writeFailed(old))
        XCTAssertEqual(writes(save.handle(.timerFired)).map(\.progress.byteOffset), [75])
        let latest = try XCTUnwrap(writes(change(25, at: 2, in: &save, foreground: false)).first)
        _ = save.handle(.writeFailed(old))
        XCTAssertTrue(writes(save.handle(.flush(background: false))).isEmpty)
        let failure = save.handle(.writeFailed(latest))
        XCTAssertTrue(failure.contains { if case .showNotice = $0 { return true }; return false })
        XCTAssertEqual(writes(save.handle(.flush(background: false))).map(\.progress.byteOffset), [25])
    }

    func testChapterCloseReservesFinalWriteAfterBackgroundAndBeforeReopen() throws {
        let location = EPUBLocation(chapterIndex: 1, chapterProgress: 0.5)
        let progress = ReadingProgress(bookID: book, location: location, chapterCount: 4, updatedAt: date)
        let sampled = ReadingProgress(
            bookID: book, location: EPUBLocation(chapterIndex: 1, chapterProgress: 0.75),
            chapterCount: 4, updatedAt: date
        )
        var save = ReaderSaveLifecycle(shown: location)
        _ = save.handle(.changed(progress, at: location, now: start, isForeground: true, immediately: false))
        let background = save.handle(.flush(background: true))
        let close = save.handle(.closeChapter(hasFinalSample: true))
        var queue = ReaderWriteQueueState<ReadingProgress>()
        for effect in background + close {
            switch effect {
            case let .enqueue(write):
                queue.enqueue(for: book, token: UUID()) { _ in write.progress }
            case let .reserveFinal(known):
                XCTAssertEqual(try XCTUnwrap(known).epubLocation, location)
                queue.enqueue(for: book, token: UUID()) { predecessor in
                    XCTAssertEqual(predecessor?.epubLocation, location)
                    return sampled
                }
            default:
                break
            }
        }
        guard case let .reserveFinal(known)? = close.dropFirst().first else {
            return XCTFail("Close did not reserve a final write")
        }
        XCTAssertEqual(known?.epubLocation, location)
        guard case .assertBackground? = close.last else {
            return XCTFail("The reserved final write was not protected")
        }
        queue.enqueue(for: book, token: UUID()) { predecessor in
            XCTAssertEqual(predecessor, sampled)
            return progress
        }
    }

    func testFinalSpreadOnlyCompletesWhenItsDisplayIsConfirmed() throws {
        let current = ReaderPagePosition(index: 6, isComplete: false)
        var save = ReaderSaveLifecycle(shown: current)
        let requested = ReadingProgress(bookID: book, pageIndex: 8, pageCount: 10, updatedAt: date)
        let shown = ReaderPagePosition(requested)
        XCTAssertTrue(writes(save.handle(.flush(background: true))).isEmpty)

        save.show(shown)
        _ = save.handle(.changed(requested, at: shown, now: start, isForeground: true, immediately: false))
        XCTAssertEqual(writes(save.handle(.flush(background: true))).map(\.progress.fraction), [0.9])
        let visibleAnchor = ComicSpreadPlanner(
            pageCount: 10, spreads: true, coverPageAlone: false, widePageAlone: false, direction: .leftToRight
        ).visibleFinalPageAnchor(
            screenPages: [8, 9], lastPageFrame: CGRect(x: 250, y: 0, width: 500, height: 300),
            clip: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        let complete = ReadingProgress(
            bookID: book, pageIndex: try XCTUnwrap(visibleAnchor), pageCount: 10, showsFinalPage: true, updatedAt: date
        )
        let confirmed = ReaderPagePosition(complete)
        save.show(confirmed)
        let effects = save.handle(.changed(complete, at: confirmed, now: start, isForeground: true, immediately: true))
        XCTAssertEqual(writes(effects).map(\.progress.fraction), [1])
        XCTAssertEqual(writes(effects).map(\.progress.pageIndex), [8])
    }

    func testOnlyLatestWriteCanRetryAndFinishItsChain() {
        var queue = ReaderWriteQueueState<Int>()
        let first = UUID()
        let latest = UUID()
        queue.enqueue(for: book, token: first) { predecessor in
            XCTAssertNil(predecessor)
            return 1
        }
        XCTAssertTrue(queue.canRetry(first, for: book, attempt: 0, retries: 2))
        queue.enqueue(for: book, token: latest) { predecessor in
            XCTAssertEqual(predecessor, 1)
            return 2
        }
        queue.recordPositionFailure(for: book)
        XCTAssertEqual(queue.saveState(for: book), .pending)
        XCTAssertFalse(queue.canRetry(first, for: book, attempt: 0, retries: 2))
        XCTAssertFalse(queue.finish(for: book, token: first))
        XCTAssertTrue(queue.canRetry(latest, for: book, attempt: 1, retries: 2))
        XCTAssertFalse(queue.canRetry(latest, for: book, attempt: 2, retries: 2))
        XCTAssertTrue(queue.finish(for: book, token: latest))
        XCTAssertEqual(queue.saveState(for: book), .failed)
        queue.clearPositionFailure(for: book)
        XCTAssertEqual(queue.saveState(for: book), .saved)
    }

    func testTextRecoveryBlocksFlushAndRejectsAnInFlightFailure() throws {
        var save = ReaderSaveLifecycle<UInt64>(shown: 0)
        let previous = try XCTUnwrap(writes(change(20, at: 0, in: &save, foreground: false)).first)
        _ = change(50, at: 1, in: &save)
        XCTAssertTrue(writes(save.handle(.flush(background: true), recoveryPending: true)).isEmpty)
        _ = save.handle(.writeFailed(previous), recoveryPending: true)
        XCTAssertTrue(writes(save.handle(.close, recoveryPending: true)).isEmpty)
        _ = save.handle(.open)
        XCTAssertTrue(writes(save.handle(.flush(background: false))).isEmpty)
        XCTAssertEqual(writes(change(80, at: 2, in: &save, foreground: false)).map(\.progress.byteOffset), [80])
    }

    private func time(_ seconds: Int) -> ContinuousClock.Instant {
        start.advanced(by: .seconds(seconds))
    }

    private func change(
        _ offset: UInt64, at seconds: Int, in save: inout ReaderSaveLifecycle<UInt64>, foreground: Bool = true
    ) -> [ReaderSaveLifecycle<UInt64>.Effect] {
        save.show(offset)
        let progress = ReadingProgress(bookID: book, byteOffset: offset, fraction: Double(offset) / 100, updatedAt: date)
        return save.handle(.changed(progress, at: offset, now: time(seconds), isForeground: foreground, immediately: false))
    }

    private func writes<Position>(_ effects: [ReaderSaveLifecycle<Position>.Effect]) -> [ReaderSaveLifecycle<Position>.Write] {
        effects.compactMap { if case let .enqueue(write) = $0 { return write }; return nil }
    }

    private func deadline<Position>(_ effects: [ReaderSaveLifecycle<Position>.Effect]) -> ContinuousClock.Instant? {
        effects.compactMap { if case let .armTimer(deadline) = $0 { return deadline }; return nil }.first
    }

    private func assertsBackground<Position>(_ effects: [ReaderSaveLifecycle<Position>.Effect]) -> Bool {
        effects.contains { if case .assertBackground = $0 { return true }; return false }
    }
}
