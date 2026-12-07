import Foundation
import ReaderCore
import XCTest

final class ReadingPaceAndScrubberTests: XCTestCase {
    func testDefaultPacesKeepETAFallbackUntilTwoAcceptedSamples() throws {
        for (unit, tenMinutesOfReading): (ReadingPaceUnit, Double) in [
            (.characters, 5200), (.words, 2400), (.pages, 12)
        ] {
            let estimator = ReadingPaceEstimator(unit: unit)
            let eta = try XCTUnwrap(estimator.estimatedRemaining(units: tenMinutesOfReading))
            XCTAssertEqual(eta.totalMinutes, 10)
            XCTAssertTrue(eta.isEstimatedFallback)
            XCTAssertFalse(estimator.isMeasured)
        }

        var estimator = ReadingPaceEstimator(unit: .words)
        XCTAssertTrue(estimator.recordSample(deltaUnits: 400, elapsedSeconds: 60))
        let fallback = try XCTUnwrap(estimator.estimatedRemaining(units: 2400))
        XCTAssertFalse(estimator.isMeasured)
        XCTAssertTrue(fallback.isEstimatedFallback)
        XCTAssertEqual(fallback.totalMinutes, 10)

        XCTAssertTrue(estimator.recordSample(deltaUnits: 400, elapsedSeconds: 60))
        let measured = try XCTUnwrap(estimator.estimatedRemaining(units: 2400))
        XCTAssertTrue(estimator.isMeasured)
        XCTAssertFalse(measured.isEstimatedFallback)
        XCTAssertEqual(measured.totalMinutes, 8)
    }

    func testInvalidSamplesDoNotChangeReadingPace() {
        var estimator = ReadingPaceEstimator()
        let initial = estimator
        for (delta, elapsed) in [
            (520.0, 2.99), (520, 180.01), (520, 0), (520, -1), (0, 60), (-1, 60),
            (.nan, 60), (.infinity, 60), (520, .nan), (520, .infinity)
        ] {
            XCTAssertFalse(estimator.recordSample(deltaUnits: delta, elapsedSeconds: elapsed))
        }
        XCTAssertEqual(estimator, initial)
        XCTAssertTrue(estimator.recordSample(deltaUnits: 26, elapsedSeconds: 3))
        XCTAssertTrue(estimator.recordSample(deltaUnits: 1560, elapsedSeconds: 180))
        XCTAssertTrue(estimator.isMeasured)
        XCTAssertEqual(estimator.unitsPerMinute, 520, accuracy: 0.000_001)
    }

    func testExtremeFlipBurstsAndSlowSamplesAreClampedBeforeSmoothing() {
        for (unit, fastestSmoothed, slowestSmoothed): (ReadingPaceUnit, Double, Double) in [
            (.characters, 990, 410), (.words, 480, 190), (.pages, 3.9, 0.925)
        ] {
            var fast = ReadingPaceEstimator(unit: unit)
            XCTAssertTrue(fast.recordSample(deltaUnits: .greatestFiniteMagnitude, elapsedSeconds: 3))
            XCTAssertEqual(fast.unitsPerMinute, fastestSmoothed, accuracy: 0.000_001)

            var slow = ReadingPaceEstimator(unit: unit)
            XCTAssertTrue(slow.recordSample(deltaUnits: 0.001, elapsedSeconds: 180))
            XCTAssertEqual(slow.unitsPerMinute, slowestSmoothed, accuracy: 0.000_001)
        }
    }

    func testEWMAConvergesTowardRepeatedReadingSamples() {
        var estimator = ReadingPaceEstimator(unit: .words)
        XCTAssertTrue(estimator.recordSample(deltaUnits: 400, elapsedSeconds: 60))
        XCTAssertEqual(estimator.unitsPerMinute, 280, accuracy: 0.000_001)
        XCTAssertTrue(estimator.recordSample(deltaUnits: 400, elapsedSeconds: 60))
        XCTAssertEqual(estimator.unitsPerMinute, 310, accuracy: 0.000_001)
        for _ in 0..<20 {
            estimator.recordSample(deltaUnits: 400, elapsedSeconds: 60)
        }
        XCTAssertEqual(estimator.unitsPerMinute, 400, accuracy: 0.3)
    }

    func testETAHandlesHoursCompletionAndExtremeRemainingUnits() throws {
        let estimator = ReadingPaceEstimator(unit: .words)
        let eta = try XCTUnwrap(estimator.estimatedRemaining(units: 15_600))
        XCTAssertEqual(eta.totalMinutes, 65)
        XCTAssertEqual(eta.hours, 1)
        XCTAssertEqual(eta.minutes, 5)
        XCTAssertEqual(estimator.estimatedRemaining(units: 0)?.totalMinutes, 0)
        XCTAssertEqual(estimator.estimatedRemaining(units: 1)?.totalMinutes, 1)
        XCTAssertEqual(estimator.estimatedRemaining(units: .greatestFiniteMagnitude)?.totalMinutes, 59_940)
        for invalid in [-1.0, .nan, .infinity] {
            XCTAssertNil(estimator.estimatedRemaining(units: invalid))
        }
    }

    func testRemainingUnitsUseClampedProgress() {
        XCTAssertEqual(ReadingPaceEstimator.estimateRemainingUnits(progress: 0.25, totalUnits: 320), 240)
        XCTAssertEqual(ReadingPaceEstimator.estimateRemainingUnits(progress: -1, totalUnits: 320), 320)
        XCTAssertEqual(ReadingPaceEstimator.estimateRemainingUnits(progress: 2, totalUnits: 320), 0)
        XCTAssertEqual(ReadingPaceEstimator.estimateRemainingUnits(progress: .nan, totalUnits: 320), 0)
        XCTAssertEqual(ReadingPaceEstimator.estimateRemainingUnits(progress: 0.25, totalUnits: -1), 0)
    }

    func testPaceCodableRoundTripKeepsMeasurement() throws {
        var estimator = ReadingPaceEstimator(unit: .pages)
        estimator.recordSample(deltaUnits: 2, elapsedSeconds: 60)
        estimator.recordSample(deltaUnits: 3, elapsedSeconds: 60)
        let restored = try JSONDecoder().decode(ReadingPaceEstimator.self, from: JSONEncoder().encode(estimator))
        XCTAssertEqual(restored, estimator)
    }

    func testInvalidPersistedMeasurementRestoresFallbackForItsUnit() throws {
        let data = Data(#"{"unit":"pages","unitsPerMinute":"NaN","sampleCount":10}"#.utf8)
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf", negativeInfinity: "-Inf", nan: "NaN"
        )
        let restored = try decoder.decode(ReadingPaceEstimator.self, from: data)
        XCTAssertEqual(restored, ReadingPaceEstimator(unit: .pages))
    }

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
