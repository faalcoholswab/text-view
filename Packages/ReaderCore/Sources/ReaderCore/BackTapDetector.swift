import Foundation

/// How hard a knock on the back of the device has to be to count as a tap.
public enum BackTapSensitivity: String, Codable, CaseIterable, Sendable {
    case low, medium, high

    /// The high-passed Z acceleration, in g, a knock must reach.
    public var threshold: Double {
        switch self {
        case .low: return 0.6
        case .medium: return 0.4
        case .high: return 0.25
        }
    }

    public var koreanName: String {
        switch self {
        case .low: return "낮음"
        case .medium: return "보통"
        case .high: return "높음"
        }
    }
}

/// Finds a double tap on the back of the device in Z-axis accelerometer samples: two short
/// spikes of the high-passed signal within `maximumGap`, then a cooldown. Slow tilting and
/// gravity never reach the threshold because the high-pass filter removes them.
public struct BackTapDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// High-passed acceleration, in g, that starts a spike.
        public var threshold: Double
        /// Shorter gaps between two spikes are the rebound of one knock.
        public var minimumGap: TimeInterval
        public var maximumGap: TimeInterval
        /// The signal must stay under the threshold this long before a new spike can start.
        public var quietTime: TimeInterval
        /// No tap is reported for this long after one was.
        public var cooldown: TimeInterval
        /// Time constant of the first-order high-pass filter.
        public var filterTimeConstant: TimeInterval
        /// A longer pause between samples (the sensor was stopped) restarts the filter.
        public var resetGap: TimeInterval

        public init(
            sensitivity: BackTapSensitivity, minimumGap: TimeInterval = 0.08, maximumGap: TimeInterval = 0.45,
            quietTime: TimeInterval = 0.04, cooldown: TimeInterval = 1.0, filterTimeConstant: TimeInterval = 0.05,
            resetGap: TimeInterval = 0.25
        ) {
            threshold = sensitivity.threshold
            self.minimumGap = minimumGap
            self.maximumGap = maximumGap
            self.quietTime = quietTime
            self.cooldown = cooldown
            self.filterTimeConstant = filterTimeConstant
            self.resetGap = resetGap
        }
    }

    public var configuration: Configuration
    private var lastTimestamp: TimeInterval?
    private var lastRaw = 0.0
    private var filtered = 0.0
    private var lastAboveThreshold: TimeInterval?
    private var firstSpike: TimeInterval?
    private var cooldownEnd = -Double.infinity

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public init(sensitivity: BackTapSensitivity) {
        self.init(configuration: Configuration(sensitivity: sensitivity))
    }

    /// Feeds one sample (`timestamp` in seconds, `z` in g); true when it completes a double tap.
    public mutating func process(timestamp: TimeInterval, z: Double) -> Bool {
        guard timestamp.isFinite, z.isFinite else { return false }
        guard let last = lastTimestamp else {
            restart(at: timestamp, z: z)
            return false
        }
        guard timestamp > last else { return false }
        let dt = timestamp - last
        guard dt <= configuration.resetGap else {
            restart(at: timestamp, z: z)
            return false
        }
        let alpha = configuration.filterTimeConstant / (configuration.filterTimeConstant + dt)
        filtered = alpha * (filtered + z - lastRaw)
        lastRaw = z
        lastTimestamp = timestamp
        // Z points out of the screen: a knock on the back pushes the device toward the reader
        // (positive), a tap on the screen pushes it away (negative) and must not count.
        guard timestamp >= cooldownEnd, filtered >= configuration.threshold else { return false }
        defer { lastAboveThreshold = timestamp }
        if let previous = lastAboveThreshold, timestamp - previous < configuration.quietTime { return false }
        guard let first = firstSpike else {
            firstSpike = timestamp
            return false
        }
        let gap = timestamp - first
        if gap < configuration.minimumGap { return false }
        if gap > configuration.maximumGap {
            firstSpike = timestamp
            return false
        }
        firstSpike = nil
        cooldownEnd = timestamp + configuration.cooldown
        return true
    }

    /// Forgets the signal history, e.g. after the sensor was paused.
    public mutating func reset() {
        lastTimestamp = nil
        filtered = 0
        lastAboveThreshold = nil
        firstSpike = nil
    }

    private mutating func restart(at timestamp: TimeInterval, z: Double) {
        lastTimestamp = timestamp
        lastRaw = z
        filtered = 0
        lastAboveThreshold = nil
        firstSpike = nil
    }
}
