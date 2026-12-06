import Foundation
import ReaderCore
import XCTest

final class BackTapDetectorTests: XCTestCase {
    private static let rate = 100.0

    private func taps(
        knocks: [TimeInterval], amplitude: Double = 0.8, duration: TimeInterval = 3,
        sensitivity: BackTapSensitivity = .medium, base: (TimeInterval) -> Double = { _ in -1 }
    ) -> [TimeInterval] {
        var detector = BackTapDetector(sensitivity: sensitivity)
        let knockSamples = Set(knocks.map { Int(($0 * Self.rate).rounded()) })
        var detected: [TimeInterval] = []
        for sample in 0..<Int(duration * Self.rate) {
            let time = Double(sample) / Self.rate
            let z = base(time) + (knockSamples.contains(sample) ? amplitude : 0)
            if detector.process(timestamp: time, z: z) { detected.append(time) }
        }
        return detected
    }

    func testTwoKnocksWithinTheWindowAreOneDoubleTap() {
        XCTAssertEqual(taps(knocks: [1.0, 1.25]), [1.25])
    }

    func testSingleKnockOrKnocksTooFarApartAreIgnored() {
        XCTAssertEqual(taps(knocks: [1.0]), [])
        XCTAssertEqual(taps(knocks: [1.0, 1.8]), [])
    }

    func testReboundWithinTheMinimumGapIsNotASecondTap() {
        XCTAssertEqual(taps(knocks: [1.0, 1.05]), [])
        XCTAssertEqual(taps(knocks: [1.0, 1.05, 1.3]), [1.3])
    }

    func testCooldownSuppressesAnImmediateSecondDoubleTap() {
        XCTAssertEqual(taps(knocks: [0.5, 0.7, 1.0, 1.2]), [0.7])
        XCTAssertEqual(taps(knocks: [0.5, 0.7, 1.8, 2.0]), [0.7, 2.0])
    }

    func testSensitivityThresholds() {
        XCTAssertEqual(taps(knocks: [1.0, 1.25], amplitude: 0.5, sensitivity: .high), [1.25])
        XCTAssertEqual(taps(knocks: [1.0, 1.25], amplitude: 0.5, sensitivity: .medium), [1.25])
        XCTAssertEqual(taps(knocks: [1.0, 1.25], amplitude: 0.5, sensitivity: .low), [])
        XCTAssertEqual(taps(knocks: [1.0, 1.25], amplitude: 0.35, sensitivity: .high), [1.25])
        XCTAssertEqual(taps(knocks: [1.0, 1.25], amplitude: 0.35, sensitivity: .medium), [])
        XCTAssertLessThan(BackTapSensitivity.high.threshold, BackTapSensitivity.medium.threshold)
        XCTAssertLessThan(BackTapSensitivity.medium.threshold, BackTapSensitivity.low.threshold)
    }

    func testTapsOnTheScreenPushTheOtherWayAndAreIgnored() {
        XCTAssertEqual(taps(knocks: [1.0, 1.25], amplitude: -0.8), [])
    }

    func testSlowTiltIsFilteredOut() {
        XCTAssertEqual(taps(knocks: [], base: { time in time < 1 ? -1 : (time < 1.5 ? -1 + (time - 1) * 4 : 1) }), [])
    }

    func testSampleGapRestartsTheFilter() {
        var detector = BackTapDetector(sensitivity: .medium)
        XCTAssertFalse(detector.process(timestamp: 0, z: -1))
        XCTAssertFalse(detector.process(timestamp: 0.01, z: -0.2))
        XCTAssertFalse(detector.process(timestamp: 1.0, z: 1))
        XCTAssertFalse(detector.process(timestamp: 1.01, z: 1))
        XCTAssertFalse(detector.process(timestamp: 0.5, z: 5))
        XCTAssertFalse(detector.process(timestamp: 1.02, z: .nan))
    }

    func testResetForgetsAPendingFirstTap() {
        var detector = BackTapDetector(sensitivity: .medium)
        var time = 0.0
        func feed(_ z: Double) -> Bool {
            defer { time += 0.01 }
            return detector.process(timestamp: time, z: z)
        }
        for _ in 0..<10 { _ = feed(-1) }
        _ = feed(-0.2)
        for _ in 0..<10 { _ = feed(-1) }
        detector.reset()
        for _ in 0..<5 { _ = feed(-1) }
        XCTAssertFalse(feed(-0.2))
    }
}
