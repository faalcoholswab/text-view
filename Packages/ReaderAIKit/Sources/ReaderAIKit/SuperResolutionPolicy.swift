import Foundation

// Keep the thermal ordering aligned with `ProcessInfo.ThermalState` and `ReaderThermalLevel`.
public enum AIThermalLevel: Int, Comparable, CaseIterable, Codable, Sendable {
    case nominal, fair, serious, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct AIDiskCacheEntry: Hashable, Sendable {
    public let key: String
    public let byteCount: Int
    public let lastAccess: Date

    public init(key: String, byteCount: Int, lastAccess: Date) {
        self.key = key
        self.byteCount = byteCount
        self.lastAccess = lastAccess
    }
}

public struct AIEvictionPlan: Equatable, Sendable {
    public let evictedKeys: [String]
    public let admitsIncoming: Bool
    public let bytesAfter: Int
}

public struct AIDiskCachePolicy: Equatable, Sendable {
    public let byteLimit: Int

    public init(byteLimit: Int) {
        self.byteLimit = max(0, byteLimit)
    }

    public static let superResolution = AIDiskCachePolicy(byteLimit: 512 * 1_024 * 1_024)

    public func evictionPlan(for entries: [AIDiskCacheEntry], incomingBytes: Int = 0, replacing: String? = nil) -> AIEvictionPlan {
        let incoming = max(0, incomingBytes)
        let admits = incoming <= byteLimit
        let existing = entries.filter { $0.key != replacing }
        var total = existing.reduce(0) { $0 + max(0, $1.byteCount) }
        let target = byteLimit - (admits ? incoming : 0)
        let oldestFirst = existing.sorted {
            if $0.lastAccess != $1.lastAccess { return $0.lastAccess < $1.lastAccess }
            return $0.key < $1.key
        }
        var evicted: [String] = []
        for entry in oldestFirst where total > target {
            evicted.append(entry.key)
            total -= max(0, entry.byteCount)
        }
        return AIEvictionPlan(evictedKeys: evicted, admitsIncoming: admits, bytesAfter: total + (admits ? incoming : 0))
    }
}

public enum SRLanePolicy {
    // Devices sold with 6 GB report slightly less physical memory.
    public static let twoLaneMemory: UInt64 = 5_500 * 1_024 * 1_024

    public static func lanes(physicalMemory: UInt64) -> Int {
        physicalMemory >= twoLaneMemory ? 2 : 1
    }
}

public enum SRWorkGate {
    public enum PauseReason: String, Codable, Sendable {
        case thermal, lowPower, memoryPressure
    }

    public enum Decision: Equatable, Sendable {
        case run(lanes: Int)
        case paused(PauseReason)
    }

    public static func decide(
        thermal: AIThermalLevel, lowPowerMode: Bool, memoryPressure: Bool, physicalMemory: UInt64
    ) -> Decision {
        if memoryPressure { return .paused(.memoryPressure) }
        if thermal >= .serious { return .paused(.thermal) }
        if lowPowerMode { return .paused(.lowPower) }
        let lanes = SRLanePolicy.lanes(physicalMemory: physicalMemory)
        return .run(lanes: thermal == .fair ? 1 : lanes)
    }
}

public enum SRApplicability {
    public static func displayMagnification(decoded: AISize, viewport: AISize, fitsWidthOnly: Bool) -> Double {
        guard !decoded.isEmpty, !viewport.isEmpty else { return 0 }
        let horizontal = viewport.width / decoded.width
        return fitsWidthOnly ? horizontal : min(horizontal, viewport.height / decoded.height)
    }

    public static func shouldEnhance(
        source: AISize, decoded: AISize, viewport: AISize, fitsWidthOnly: Bool, minimumMagnification: Double = 1.2
    ) -> Bool {
        guard !source.isEmpty, !decoded.isEmpty else { return false }
        let fullResolution = decoded.width >= source.width * 0.98 && decoded.height >= source.height * 0.98
        return fullResolution
            && displayMagnification(decoded: decoded, viewport: viewport, fitsWidthOnly: fitsWidthOnly) >= minimumMagnification
    }

    public static func outputSize(
        decoded: AISize, modelScale: Int, viewport: AISize, fitsWidthOnly: Bool, maxPixels: Double
    ) -> (width: Int, height: Int) {
        guard !decoded.isEmpty, decoded.width.isFinite, decoded.height.isFinite,
              viewport.width.isFinite, viewport.height.isFinite else { return (1, 1) }
        var factor = Double(max(modelScale, 1))
        let magnification = displayMagnification(decoded: decoded, viewport: viewport, fitsWidthOnly: fitsWidthOnly)
        if magnification.isFinite, magnification > 0 { factor = min(factor, max(magnification, 1)) }
        let area = decoded.width * decoded.height * factor * factor
        if maxPixels.isFinite, maxPixels > 0, area > maxPixels { factor *= (maxPixels / area).squareRoot() }
        factor = factor.isFinite ? max(factor, 1) : 1
        let scaledWidth = (decoded.width * factor).rounded(.down)
        let scaledHeight = (decoded.height * factor).rounded(.down)
        guard let width = Int(exactly: scaledWidth), let height = Int(exactly: scaledHeight) else { return (1, 1) }
        return (max(1, width), max(1, height))
    }
}
