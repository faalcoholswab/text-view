import Foundation
import XCTest
import ReaderCore

final class ReaderProgressBufferTests: XCTestCase {
    private let bookID = UUID()
    private let date = Date(timeIntervalSince1970: 0)

    private func textProgress(_ offset: UInt64) -> ReadingProgress {
        ReadingProgress(bookID: bookID, byteOffset: offset, fraction: Double(offset) / 1_000, updatedAt: date)
    }

    private func pageProgress(_ page: Int, final: Bool = false) -> ReadingProgress {
        ReadingProgress(bookID: bookID, pageIndex: page, pageCount: 10, showsFinalPage: final, updatedAt: date)
    }

    private func chapterProgress(_ chapter: Int, _ progress: Double) -> ReadingProgress {
        ReadingProgress(
            bookID: bookID, location: EPUBLocation(chapterIndex: chapter, chapterProgress: progress),
            chapterCount: 5, updatedAt: date
        )
    }

    private func scheduleText(_ buffer: inout ReaderProgressBuffer<UInt64>, _ offset: UInt64) {
        buffer.show(offset)
        buffer.schedule(textProgress(offset), at: offset)
    }

    private func scheduleChapter(_ buffer: inout ReaderProgressBuffer<EPUBLocation?>, _ progress: ReadingProgress) {
        buffer.show(progress.epubLocation)
        buffer.scheduleSequenced(progress, at: progress.epubLocation)
    }

    func testTakeHandsOverThePendingWriteOnce() {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        XCTAssertNil(buffer.take())

        scheduleText(&buffer, 40)
        scheduleText(&buffer, 80)
        XCTAssertEqual(buffer.pending, textProgress(80))

        XCTAssertEqual(buffer.take()?.progress.byteOffset, 80)
        XCTAssertNil(buffer.pending)
        XCTAssertNil(buffer.take())
    }

    func testFailedWriteReturnsWhileItsPositionIsStillShown() throws {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        scheduleText(&buffer, 40)
        let write = try XCTUnwrap(buffer.take())

        XCTAssertTrue(buffer.restore(write, isActive: true))
        XCTAssertEqual(buffer.pending, textProgress(40))
        XCTAssertEqual(buffer.take()?.progress, textProgress(40))
    }

    func testFailedWriteIsDroppedAfterTheReaderMovedOn() throws {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        scheduleText(&buffer, 40)
        let write = try XCTUnwrap(buffer.take())
        buffer.show(90)

        XCTAssertFalse(buffer.restore(write, isActive: true))
        XCTAssertNil(buffer.pending)
    }

    func testFailedWriteNeverReplacesANewerPendingPosition() throws {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        scheduleText(&buffer, 40)
        let write = try XCTUnwrap(buffer.take())
        buffer.schedule(textProgress(40), at: 40)
        let newer = buffer.pending

        XCTAssertFalse(buffer.restore(write, isActive: true))
        XCTAssertEqual(buffer.pending, newer)
    }

    func testFailedWriteIsDroppedOnceTheReaderClosed() throws {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        scheduleText(&buffer, 40)
        let write = try XCTUnwrap(buffer.take())

        XCTAssertFalse(buffer.restore(write, isActive: false))
        XCTAssertNil(buffer.pending)
    }

    func testDiscardDropsThePendingPositionButKeepsTheShownOne() {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        scheduleText(&buffer, 40)

        buffer.discardPending()

        XCTAssertNil(buffer.take())
        XCTAssertEqual(buffer.shown, 40)
    }

    func testUnsequencedWriteReturnsWhenItsPositionIsShownAgain() throws {
        var buffer = ReaderProgressBuffer<UInt64>(shown: 0)
        scheduleText(&buffer, 40)
        let failed = try XCTUnwrap(buffer.take())
        scheduleText(&buffer, 80)
        _ = buffer.take()
        buffer.discardPending()
        buffer.show(40)

        XCTAssertTrue(buffer.restore(failed, isActive: true))
        XCTAssertEqual(buffer.pending, textProgress(40))
    }

    func testPageWriteRestoresOnlyWithMatchingCompletion() throws {
        var buffer = ReaderProgressBuffer<ReaderPagePosition?>(shown: nil)
        let earlierPage = pageProgress(5)
        let finalPage = pageProgress(5, final: true)
        buffer.show(ReaderPagePosition(finalPage))
        buffer.schedule(finalPage, at: ReaderPagePosition(finalPage))
        let write = try XCTUnwrap(buffer.take())

        buffer.show(ReaderPagePosition(earlierPage))
        XCTAssertFalse(buffer.restore(write, isActive: true))

        buffer.show(ReaderPagePosition(index: 5, isComplete: true))
        XCTAssertTrue(buffer.restore(write, isActive: true))
        XCTAssertEqual(buffer.pending, finalPage)
    }

    func testPagePositionTakesTheStoredIndexAndCompletion() {
        XCTAssertEqual(ReaderPagePosition(pageProgress(3)), ReaderPagePosition(index: 3, isComplete: false))
        XCTAssertEqual(ReaderPagePosition(pageProgress(3, final: true)), ReaderPagePosition(index: 3, isComplete: true))
        XCTAssertEqual(ReaderPagePosition(pageProgress(12)), ReaderPagePosition(index: 9, isComplete: true))
        XCTAssertEqual(ReaderPagePosition(pageProgress(-2)), ReaderPagePosition(index: 0, isComplete: false))
    }

    func testPageWriteComparesTheStoredPageIndex() throws {
        var buffer = ReaderProgressBuffer<ReaderPagePosition?>(shown: nil)
        let clamped = pageProgress(12)
        buffer.show(ReaderPagePosition(index: 12, isComplete: true))
        buffer.schedule(clamped, at: ReaderPagePosition(clamped))
        let write = try XCTUnwrap(buffer.take())

        XCTAssertFalse(buffer.restore(write, isActive: true))

        buffer.show(ReaderPagePosition(index: 9, isComplete: true))
        XCTAssertTrue(buffer.restore(write, isActive: true))
    }

    func testNothingShownRejectsEveryRestore() throws {
        var buffer = ReaderProgressBuffer<EPUBLocation?>(shown: nil)
        let progress = chapterProgress(1, 0.5)
        buffer.scheduleSequenced(progress, at: progress.epubLocation)
        let write = try XCTUnwrap(buffer.take())

        XCTAssertFalse(buffer.restore(write, isActive: true))
    }

    func testChapterWriteRestoresWhileItIsTheNewest() throws {
        var buffer = ReaderProgressBuffer<EPUBLocation?>(shown: nil)
        let progress = chapterProgress(1, 0.5)
        scheduleChapter(&buffer, progress)
        let write = try XCTUnwrap(buffer.take())

        XCTAssertTrue(buffer.restore(write, isActive: true))
        let again = try XCTUnwrap(buffer.take())
        XCTAssertTrue(buffer.restore(again, isActive: true))
        XCTAssertEqual(buffer.pending, progress)
    }

    func testChapterWriteIsDroppedAfterANewerChapterWriteEvenWhenShownAgain() throws {
        var buffer = ReaderProgressBuffer<EPUBLocation?>(shown: nil)
        let first = chapterProgress(1, 0.5)
        scheduleChapter(&buffer, first)
        let failed = try XCTUnwrap(buffer.take())
        scheduleChapter(&buffer, chapterProgress(1, 0.75))
        _ = buffer.take()
        buffer.show(first.epubLocation)

        XCTAssertFalse(buffer.restore(failed, isActive: true))
        XCTAssertNil(buffer.pending)
    }

    func testDiscardInvalidatesChapterWritesInFlight() throws {
        var buffer = ReaderProgressBuffer<EPUBLocation?>(shown: nil)
        scheduleChapter(&buffer, chapterProgress(2, 0.25))
        let write = try XCTUnwrap(buffer.take())

        buffer.discardPending()

        XCTAssertFalse(buffer.restore(write, isActive: true))
        XCTAssertNil(buffer.pending)
    }

    func testLatestSequencedSurvivesTakeAndDiscard() throws {
        var buffer = ReaderProgressBuffer<EPUBLocation?>(shown: nil)
        XCTAssertNil(buffer.latestSequenced)
        let first = chapterProgress(0, 0.1)
        let second = chapterProgress(0, 0.2)
        scheduleChapter(&buffer, first)
        scheduleChapter(&buffer, second)

        _ = buffer.take()
        buffer.discardPending()

        XCTAssertEqual(buffer.latestSequenced, second)
    }

    func testUnsequencedScheduleKeepsLatestSequencedAndSkipsTheSequenceCheck() throws {
        var buffer = ReaderProgressBuffer<EPUBLocation?>(shown: nil)
        let chapter = chapterProgress(3, 0.5)
        scheduleChapter(&buffer, chapter)
        buffer.schedule(chapter, at: chapter.epubLocation)
        let unsequenced = try XCTUnwrap(buffer.take())
        scheduleChapter(&buffer, chapterProgress(3, 0.6))
        _ = buffer.take()
        buffer.show(chapter.epubLocation)

        XCTAssertTrue(buffer.restore(unsequenced, isActive: true))
        XCTAssertEqual(buffer.latestSequenced, chapterProgress(3, 0.6))
    }
}
