import Foundation
import ReaderCore
import XCTest

final class ReaderResourcePropertyTests: XCTestCase {
    func testThermalAndLowPowerPolicyNeverIncreaseResourceUse() throws {
        for thermal in ReaderThermalLevel.allCases {
            for lowPower in [false, true] {
                let power = ReaderPowerAssessment(thermal: thermal, lowPowerMode: lowPower)
                let restricted = lowPower || thermal == .serious || thermal == .critical
                let label = "\(thermal) lowPower=\(lowPower)"
                try requireReaderProperty(power.reduced == restricted && power.critical == (thermal == .critical), label)
                try requireReaderProperty(power.decodeScale > 0 && (restricted ? power.decodeScale < 1 : power.decodeScale == 1)
                                          && power.coverDecodeConcurrency == (restricted ? 1 : 2), label)
                for preset in ComicImageCorrectionPreset.allCases {
                    try requireReaderProperty(preset.effective(under: power) == (restricted ? .off : preset), label)
                }
                for transition in ViewerSettings.ReaderBehavior.PageTransition.allCases {
                    for reduceMotion in [false, true] {
                        let actual = transition.resolved(reduceMotion: reduceMotion, reducedPower: power.reduced)
                        try requireReaderProperty(actual == (restricted || reduceMotion ? .instant : transition), label)
                    }
                }
            }
        }
    }

    func testReadingIdleAccountingMatchesEligibleSecondsAcrossLateCheckpoints() throws {
        enum Event: CaseIterable { case active, inactive, touch, checkpoint }
        try readerPropertyCases(seed: 0xac71_1e00, count: 180) { random, _ in
            var tracker = ReadingIdleTracker()
            var active = false, timestamp = 0
            var touched: Int?
            var expected = 0, actual = 0.0
            var trace: [String] = []
            for _ in 0..<24 {
                let next = timestamp + random.int(0...150)
                if active, let touched {
                    expected += (timestamp..<next).filter { $0 < touched + 120 }.count
                }
                timestamp = next
                let event = Event.allCases[random.int(0...3)]
                trace.append("\(timestamp):\(event)")
                let interval: ReadingIdleTracker.Interval?
                switch event {
                case .active, .inactive:
                    active = event == .active
                    interval = tracker.setActive(active, at: Double(timestamp))
                case .touch:
                    touched = timestamp
                    interval = tracker.interact(at: Double(timestamp))
                case .checkpoint:
                    interval = tracker.checkpoint(at: Double(timestamp))
                }
                if let interval {
                    actual += interval.seconds
                    try requireReaderProperty(interval.seconds > 0 && interval.endUptime <= Double(timestamp), "\(trace)")
                }
                if event == .checkpoint || event == .inactive {
                    try requireReaderProperty(actual == Double(expected), "\(trace) credited=\(actual) expected=\(expected)")
                }
            }
            actual += tracker.checkpoint(at: Double(timestamp))?.seconds ?? 0
            try requireReaderProperty(actual == Double(expected), "\(trace) credited=\(actual) expected=\(expected)")
        }
    }
}
