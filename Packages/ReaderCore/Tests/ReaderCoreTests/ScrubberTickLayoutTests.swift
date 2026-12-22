import Foundation
import ReaderCore
import XCTest

final class ScrubberTickLayoutTests: XCTestCase {
    func testSparseTicksPreserveChapterIndexesAndCoalesceCloseNeighbors() {
        XCTAssertTrue(ScrubberTickLayout.coalesce(positions: []).isEmpty)
        XCTAssertEqual(ScrubberTickLayout.coalesce(positions: [0.4]).map(\.position), [0.4])
        let ticks = ScrubberTickLayout.coalesce(positions: [0, 0.2, 0.21, 0.6, 1])
        XCTAssertEqual(ticks.map(\.chapterIndex), [0, 1, 3, 4])
        XCTAssertEqual(ticks.map(\.position), [0, 0.2, 0.6, 1])
    }

    func testDenseTicksRespectSpacingAndCapAcrossTheWholeTrack() throws {
        let ticks = ScrubberTickLayout.coalesce(positions: (0..<600).map { Double($0) / 599 })
        XCTAssertLessThanOrEqual(ticks.count, 48)
        XCTAssertEqual(ticks.first?.position, 0)
        XCTAssertGreaterThan(try XCTUnwrap(ticks.last?.position), 0.97)
        for (previous, next) in zip(ticks, ticks.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.position - previous.position, 0.018)
            XCTAssertLessThan(next.position - previous.position, 0.03)
        }
        XCTAssertTrue(ScrubberTickLayout.coalesce(positions: [0.4], maxTicks: 0).isEmpty)
        XCTAssertEqual(ScrubberTickLayout.coalesce(positions: [0.4, 0.2], maxTicks: 1).map(\.position), [0.2])
    }

    func testTicksSortClampAndDropNonfinitePositionsWithoutRenumbering() {
        let ticks = ScrubberTickLayout.coalesce(positions: [0.8, .nan, 1.3, -1, .infinity, 0.8, 0.25])
        XCTAssertEqual(ticks.map(\.chapterIndex), [3, 6, 0, 2])
        XCTAssertEqual(ticks.map(\.position), [0, 0.25, 0.8, 1])
    }

    func testActiveChapterUsesLastStartAtOrBeforeClampedProgress() {
        let starts = [0.0, 0.25, 0.25, 0.7, 1]
        XCTAssertNil(ScrubberTickLayout.activeChapterIndex(for: 0.5, chapterStarts: []))
        XCTAssertNil(ScrubberTickLayout.activeChapterIndex(for: 0.1, chapterStarts: [0.25]))
        XCTAssertEqual(ScrubberTickLayout.activeChapterIndex(for: -0.1, chapterStarts: starts), 0)
        XCTAssertEqual(ScrubberTickLayout.activeChapterIndex(for: 0.25, chapterStarts: starts), 2)
        XCTAssertEqual(ScrubberTickLayout.activeChapterIndex(for: 0.9, chapterStarts: starts), 3)
        XCTAssertEqual(ScrubberTickLayout.activeChapterIndex(for: 2, chapterStarts: starts), 4)
    }

    func testCrossingReturnsNewChapterInEitherDirectionOnlyWhenItChanges() {
        let starts = [0.0, 0.25, 0.7]
        XCTAssertNil(ScrubberTickLayout.crossedChapterBoundary(from: 0.25, to: 0.69, chapterStarts: starts))
        XCTAssertEqual(ScrubberTickLayout.crossedChapterBoundary(from: 0.24, to: 0.7, chapterStarts: starts), 2)
        XCTAssertEqual(ScrubberTickLayout.crossedChapterBoundary(from: 0.7, to: 0.24, chapterStarts: starts), 0)
    }
}
