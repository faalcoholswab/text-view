import XCTest
@testable import DesignSystem

final class FluidMotionTests: XCTestCase {
    func testProjectionPreservesDirectionAndConvertsVelocityToPoints() {
        let normal = FluidMotion.project(velocity: 1000)
        XCTAssertEqual(normal, 499, accuracy: 1e-9)
        XCTAssertEqual(FluidMotion.project(velocity: -1000), -normal)
        XCTAssertEqual(FluidMotion.project(velocity: 0), 0)
        let fast = FluidMotion.project(velocity: 1000, decelerationRate: FluidMotion.fastDecelerationRate)
        XCTAssertLessThan(fast, normal)
        XCTAssertEqual(fast, 99, accuracy: 1e-9)
    }

    func testProjectionRejectsInvalidRatesAndVelocities() {
        for rate in [-1, 0, 1, 2, Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(FluidMotion.project(velocity: 1000, decelerationRate: rate), 0)
        }
        for velocity in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(FluidMotion.project(velocity: velocity), 0)
        }
    }

    func testRubberBandIsOddAndCompressesOneDimension() {
        XCTAssertEqual(FluidMotion.rubberBand(offset: 0, dimension: 310), 0)
        let positive = FluidMotion.rubberBand(offset: 310, dimension: 310)
        XCTAssertEqual(positive, 110, accuracy: 1e-9)
        XCTAssertEqual(FluidMotion.rubberBand(offset: -310, dimension: 310), -positive)
    }

    func testRubberBandStartsWithConfiguredSlope() {
        let offset = 0.0001
        let distance = FluidMotion.rubberBand(offset: offset, dimension: 100, constant: 0.75)
        XCTAssertEqual(distance / offset, 0.75, accuracy: 1e-6)
    }

    func testRubberBandIncreasesWithoutReachingDimension() {
        var previous = 0.0
        for offset in [1, 50, 100, 500, 1e12, Double.greatestFiniteMagnitude] {
            let distance = FluidMotion.rubberBand(offset: offset, dimension: 100)
            XCTAssertGreaterThan(distance, previous)
            XCTAssertLessThan(distance, 100)
            previous = distance
        }
        let largest = Double.greatestFiniteMagnitude
        let distance = FluidMotion.rubberBand(offset: -largest, dimension: largest, constant: 2)
        XCTAssertEqual(distance / largest, -2.0 / 3, accuracy: 1e-9)
    }

    func testRubberBandRejectsInvalidInputs() {
        for offset in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(FluidMotion.rubberBand(offset: offset, dimension: 100), 0)
        }
        for invalid in [-1, 0, Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(FluidMotion.rubberBand(offset: 50, dimension: invalid), 0)
            XCTAssertEqual(FluidMotion.rubberBand(offset: 50, dimension: 100, constant: invalid), 0)
        }
    }

    func testClampPreservesInteriorAndBothEndpoints() {
        for value in [10.0, 25, 40] {
            XCTAssertEqual(FluidMotion.rubberBandClamp(value, lower: 10, upper: 40, dimension: 100), value)
        }
    }

    func testClampCompressesOnlyOvershootInEitherBoundOrder() {
        for (lower, upper) in [(10.0, 40.0), (40.0, 10.0)] {
            XCTAssertEqual(FluidMotion.rubberBandClamp(
                90, lower: lower, upper: upper, dimension: 100, constant: 0.5
            ), 60, accuracy: 1e-9)
            XCTAssertEqual(FluidMotion.rubberBandClamp(
                -40, lower: lower, upper: upper, dimension: 100, constant: 0.5
            ), -10, accuracy: 1e-9)
        }
    }

    func testClampMapsNonFiniteValuesToOrderedBounds() {
        XCTAssertEqual(FluidMotion.rubberBandClamp(.infinity, lower: 40, upper: 10, dimension: 100), 40)
        XCTAssertEqual(FluidMotion.rubberBandClamp(-.infinity, lower: 40, upper: 10, dimension: 100), 10)
        XCTAssertEqual(FluidMotion.rubberBandClamp(.nan, lower: 40, upper: 10, dimension: 100), 10)
    }

    func testGestureRejectsNonFiniteInputs() {
        for invalid in [Double.nan, .infinity, -.infinity] {
            XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: invalid, velocity: 1000, threshold: 50))
            XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 60, velocity: invalid, threshold: 50))
            XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 60, velocity: 0, threshold: invalid))
            XCTAssertFalse(FluidMotion.shouldCommitGesture(
                translation: 60, velocity: 0, threshold: 50, minimumTranslation: invalid
            ))
            XCTAssertFalse(FluidMotion.shouldCommitGesture(
                translation: 60, velocity: 0, threshold: 50, decelerationRate: invalid
            ))
        }
    }

    func testGestureRejectsInvalidThresholdAndMinimum() {
        XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 60, velocity: 0, threshold: 0))
        XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 60, velocity: 0, threshold: -1))
        XCTAssertFalse(FluidMotion.shouldCommitGesture(
            translation: 60, velocity: 0, threshold: 50, minimumTranslation: -1
        ))
    }

    func testGestureRequiresMovementAndHonorsMinimumBeforeProjection() {
        XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 0, velocity: 10000, threshold: 50))
        XCTAssertFalse(FluidMotion.shouldCommitGesture(
            translation: -9, velocity: -10000, threshold: 50, minimumTranslation: 10
        ))
        XCTAssertTrue(FluidMotion.shouldCommitGesture(
            translation: -10, velocity: -1000, threshold: 50, minimumTranslation: 10
        ))
    }

    func testGestureCommitsAtOrBeyondThresholdWithoutVelocity() {
        XCTAssertTrue(FluidMotion.shouldCommitGesture(translation: 60, velocity: 0, threshold: 50))
        XCTAssertTrue(FluidMotion.shouldCommitGesture(translation: -50, velocity: 0, threshold: 50))
        XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 49, velocity: 0, threshold: 50))
    }

    func testGestureUsesFastProjectionForShortFlicksInBothDirections() {
        for direction in [-1.0, 1.0] {
            XCTAssertTrue(FluidMotion.shouldCommitGesture(
                translation: direction * 10, velocity: direction * 500, threshold: 50
            ))
            XCTAssertFalse(FluidMotion.shouldCommitGesture(
                translation: direction * 10, velocity: direction * 300, threshold: 50
            ))
        }
    }

    func testBackwardFlickCancelsBelowThresholdAtZeroOrPastOppositeThreshold() {
        XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: 120, velocity: -1000, threshold: 50))
        XCTAssertFalse(FluidMotion.shouldCommitGesture(
            translation: 10, velocity: -10000, threshold: 5, decelerationRate: 0.5
        ))
        XCTAssertFalse(FluidMotion.shouldCommitGesture(translation: -60, velocity: 2000, threshold: 50))
    }
}
