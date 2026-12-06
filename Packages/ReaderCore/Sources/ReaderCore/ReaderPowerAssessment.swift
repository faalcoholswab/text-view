import Foundation

public enum ReaderThermalLevel: Int, Comparable, CaseIterable, Sendable {
    case nominal, fair, serious, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct ReaderPowerAssessment: Equatable, Sendable {
    public static let reducedDecodeScale: Double = 0.75

    public var thermal: ReaderThermalLevel
    public var lowPowerMode: Bool

    public init(thermal: ReaderThermalLevel = .nominal, lowPowerMode: Bool = false) {
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
    }

    public var reduced: Bool { thermal >= .serious || lowPowerMode }
    public var critical: Bool { thermal == .critical }
    public var decodeScale: Double { reduced ? Self.reducedDecodeScale : 1 }
    public var coverDecodeConcurrency: Int { reduced ? 1 : 2 }
}
