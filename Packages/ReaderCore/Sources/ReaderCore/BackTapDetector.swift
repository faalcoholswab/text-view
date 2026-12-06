import Foundation

public enum BackTapSensitivity: String, Codable, CaseIterable, Sendable {
    case low, medium, high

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

public struct BackTapDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var threshold: Double
        public var minimumGap: TimeInterval
        public var maximumGap: TimeInterval
        public var quietTime: TimeInterval
        public var cooldown: TimeInterval
        public var filterTimeConstant: TimeInterval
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

    // Feed timestamps in seconds and device Z acceleration in g.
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
        // Device Z points out of the screen, so a back knock produces a positive spike.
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
