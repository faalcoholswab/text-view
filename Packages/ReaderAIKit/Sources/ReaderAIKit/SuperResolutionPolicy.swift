import Foundation

/// Mirrors `ProcessInfo.ThermalState` (and ReaderCore's `ReaderThermalLevel`) so AI policies stay
/// testable off iOS without depending on the app's packages.
public enum AIThermalLevel: Int, Comparable, CaseIterable, Codable, Sendable {
    case nominal, fair, serious, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One file of a size-capped disk cache.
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
    /// Least recently used first.
    public let evictedKeys: [String]
    /// False when the incoming item alone is larger than the cache; it is then not stored.
    public let admitsIncoming: Bool
    /// Bytes on disk after evicting (and storing the incoming item when admitted).
    public let bytesAfter: Int
}

/// A least-recently-used byte budget for a disk cache.
public struct AIDiskCachePolicy: Equatable, Sendable {
    public let byteLimit: Int

    public init(byteLimit: Int) {
        self.byteLimit = max(0, byteLimit)
    }

    /// The super-resolution page cache: 512 MB.
    public static let superResolution = AIDiskCachePolicy(byteLimit: 512 * 1_024 * 1_024)

    /// What to delete so the cache, plus `incomingBytes` about to be written, fits the limit.
    /// An existing entry under `replacing` is overwritten by the incoming item and is counted out.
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

/// How many super-resolution tiles may run at once.
public enum SRLanePolicy {
    /// Devices with about 6 GB of RAM or more (the OS reports a little less than the nominal size).
    public static let twoLaneMemory: UInt64 = 5_500 * 1_024 * 1_024

    public static func lanes(physicalMemory: UInt64) -> Int {
        physicalMemory >= twoLaneMemory ? 2 : 1
    }
}

/// Whether optional AI image work may run now.
public enum SRWorkGate {
    public enum PauseReason: String, Codable, Sendable {
        case thermal, lowPower, memoryPressure
    }

    public enum Decision: Equatable, Sendable {
        case run(lanes: Int)
        case paused(PauseReason)
    }

    /// Paused while the device is hot (serious or critical, the reader's `reduced`/`critical`
    /// power states), in Low Power Mode, or recovering from a memory warning; one lane while
    /// merely warm (`fair`); otherwise the RAM-based lane count.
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

/// When enhancing a comic page is worth it and how large the result should be.
public enum SRApplicability {
    /// Display pixels per decoded pixel when the page is fitted into the viewport (both in pixels).
    public static func displayMagnification(decoded: AISize, viewport: AISize, fitsWidthOnly: Bool) -> Double {
        guard !decoded.isEmpty, !viewport.isEmpty else { return 0 }
        let horizontal = viewport.width / decoded.width
        return fitsWidthOnly ? horizontal : min(horizontal, viewport.height / decoded.height)
    }

    /// Only a page decoded at its full source resolution and still magnified on screen gains
    /// detail from super-resolution; a page already downsampled to the screen does not.
    public static func shouldEnhance(
        source: AISize, decoded: AISize, viewport: AISize, fitsWidthOnly: Bool, minimumMagnification: Double = 1.2
    ) -> Bool {
        guard !source.isEmpty, !decoded.isEmpty else { return false }
        let fullResolution = decoded.width >= source.width * 0.98 && decoded.height >= source.height * 0.98
        return fullResolution
            && displayMagnification(decoded: decoded, viewport: viewport, fitsWidthOnly: fitsWidthOnly) >= minimumMagnification
    }

    /// The enhanced bitmap size: `decoded × modelScale`, but never larger than the screen needs
    /// nor more than `maxPixels`; aspect ratio kept. Integer pixels, at least 1.
    public static func outputSize(
        decoded: AISize, modelScale: Int, viewport: AISize, fitsWidthOnly: Bool, maxPixels: Double
    ) -> (width: Int, height: Int) {
        guard !decoded.isEmpty else { return (1, 1) }
        var factor = Double(max(modelScale, 1))
        let magnification = displayMagnification(decoded: decoded, viewport: viewport, fitsWidthOnly: fitsWidthOnly)
        if magnification > 0 { factor = min(factor, max(magnification, 1)) }
        let area = decoded.width * decoded.height * factor * factor
        if maxPixels > 0, area > maxPixels { factor *= (maxPixels / area).squareRoot() }
        factor = max(factor, 1)
        return (max(1, Int((decoded.width * factor).rounded(.down))), max(1, Int((decoded.height * factor).rounded(.down))))
    }
}
