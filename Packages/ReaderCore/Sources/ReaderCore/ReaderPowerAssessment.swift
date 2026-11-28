import Foundation

/// Mirrors `ProcessInfo.ThermalState` so the power policy stays testable off iOS.
public enum ReaderThermalLevel: Int, Comparable, CaseIterable, Sendable {
    case nominal, fair, serious, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What the readers should cut back for the current thermal state and Low Power Mode.
public struct ReaderPowerAssessment: Equatable, Sendable {
    /// Decode size multiplier for comic pages while `reduced`.
    public static let reducedDecodeScale: Double = 0.75

    public var thermal: ReaderThermalLevel
    public var lowPowerMode: Bool

    public init(thermal: ReaderThermalLevel = .nominal, lowPowerMode: Bool = false) {
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
    }

    /// Skip optional work: slide animations, prefetch, backdrop blur, full-size decoding.
    public var reduced: Bool { thermal >= .serious || lowPowerMode }
    /// Stop unattended work such as automatic page turning.
    public var critical: Bool { thermal == .critical }
    public var decodeScale: Double { reduced ? Self.reducedDecodeScale : 1 }
    public var coverDecodeConcurrency: Int { reduced ? 1 : 2 }
}
