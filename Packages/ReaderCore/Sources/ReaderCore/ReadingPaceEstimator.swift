import Foundation

public enum ReadingPaceUnit: String, Codable, Sendable, Hashable {
    case characters, words, pages

    fileprivate var pace: (fallback: Double, bounds: ClosedRange<Double>) {
        switch self {
        case .characters: (520, 80...2400)
        case .words: (240, 40...1200)
        case .pages: (1.2, 0.1...12)
        }
    }
}

public struct ReadingETADuration: Sendable, Equatable, Hashable {
    public let totalMinutes: Int
    public var hours: Int { totalMinutes / 60 }
    public var minutes: Int { totalMinutes % 60 }
    public let isEstimatedFallback: Bool
}

public struct ReadingPaceEstimator: Codable, Sendable, Equatable {
    public private(set) var unit: ReadingPaceUnit
    public private(set) var unitsPerMinute: Double
    public private(set) var sampleCount: Int
    public var isMeasured: Bool { sampleCount >= 2 }

    public init(unit: ReadingPaceUnit = .characters) {
        self.unit = unit
        unitsPerMinute = unit.pace.fallback
        sampleCount = 0
    }

    @discardableResult
    public mutating func recordSample(deltaUnits: Double, elapsedSeconds: Double) -> Bool {
        guard deltaUnits.isFinite, deltaUnits > 0, (3...180).contains(elapsedSeconds) else {
            return false
        }

        let bounds = unit.pace.bounds
        let elapsedMinutes = elapsedSeconds / 60
        let boundedUnits = min(deltaUnits, bounds.upperBound * elapsedMinutes)
        let rate = min(max(boundedUnits / elapsedMinutes, bounds.lowerBound), bounds.upperBound)
        unitsPerMinute += 0.25 * (rate - unitsPerMinute)
        if sampleCount < .max { sampleCount += 1 }
        return true
    }

    public func estimatedRemaining(units remainingUnits: Double) -> ReadingETADuration? {
        guard remainingUnits.isFinite, remainingUnits >= 0 else { return nil }
        let pace = isMeasured ? unitsPerMinute : unit.pace.fallback
        let minutes = remainingUnits == 0
            ? 0
            : Int(min(max((remainingUnits / pace).rounded(.up), 1), 999 * 60))
        return ReadingETADuration(totalMinutes: minutes, isEstimatedFallback: !isMeasured)
    }

    public static func estimateRemainingUnits(progress: Double, totalUnits: Double) -> Double {
        guard progress.isFinite, totalUnits.isFinite, totalUnits > 0 else { return 0 }
        return (1 - min(max(progress, 0), 1)) * totalUnits
    }

    private enum CodingKeys: String, CodingKey {
        case unit, unitsPerMinute, sampleCount
    }

    public init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self),
              let unit = try? container.decode(ReadingPaceUnit.self, forKey: .unit) else {
            self.init()
            return
        }
        self.init(unit: unit)
        guard let count = try? container.decode(Int.self, forKey: .sampleCount), count > 0,
              let rate = try? container.decode(Double.self, forKey: .unitsPerMinute),
              rate.isFinite, rate > 0 else { return }

        let bounds = unit.pace.bounds
        sampleCount = count
        unitsPerMinute = min(max(rate, bounds.lowerBound), bounds.upperBound)
    }
}
