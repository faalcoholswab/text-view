import Foundation

extension ViewerSettings {
    /// Speech playback controls. Existing screen, headphone and symbol preferences stay in `reader`
    /// so their stored JSON keys and existing call sites remain unchanged.
    public struct Speech: Codable, Sendable, Hashable {
        public static let pitchMultiplierRange: ClosedRange<Double> = 0.5...2.0
        public static let defaultPitchMultiplier = 1.0

        public var pitchMultiplier: Double {
            didSet { pitchMultiplier = Self.validatedPitch(pitchMultiplier) }
        }
        /// Whether the reader may turn pages manually while speech is active.
        public var allowManualPageTurn: Bool

        public init(pitchMultiplier: Double = Speech.defaultPitchMultiplier, allowManualPageTurn: Bool = true) {
            self.pitchMultiplier = Self.validatedPitch(pitchMultiplier)
            self.allowManualPageTurn = allowManualPageTurn
        }

        // Snapped to 0.1 so repeated ±0.1 steps land exactly on values like 1.0.
        private static func validatedPitch(_ value: Double) -> Double {
            value.isFinite ? (clamped(value, to: pitchMultiplierRange) * 10).rounded() / 10 : defaultPitchMultiplier
        }

        private enum CodingKeys: String, CodingKey { case pitchMultiplier, allowManualPageTurn }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                pitchMultiplier: (try? values.decode(Double.self, forKey: .pitchMultiplier)) ?? Self.defaultPitchMultiplier,
                allowManualPageTurn: (try? values.decode(Bool.self, forKey: .allowManualPageTurn)) ?? true
            )
        }
    }

    /// Continuous scrolling speed for the reader's on-screen auto-scroll controls.
    public struct AutoScroll: Codable, Sendable, Hashable {
        public static let pointsPerSecondRange: ClosedRange<Double> = 10...200
        public static let defaultPointsPerSecond = 40.0

        public var pointsPerSecond: Double {
            didSet { pointsPerSecond = Self.validatedSpeed(pointsPerSecond) }
        }

        public init(pointsPerSecond: Double = AutoScroll.defaultPointsPerSecond) {
            self.pointsPerSecond = Self.validatedSpeed(pointsPerSecond)
        }

        private static func validatedSpeed(_ value: Double) -> Double {
            value.isFinite ? clamped(value, to: pointsPerSecondRange) : defaultPointsPerSecond
        }

        private enum CodingKeys: String, CodingKey { case pointsPerSecond }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(pointsPerSecond: (try? values.decode(Double.self, forKey: .pointsPerSecond))
                ?? Self.defaultPointsPerSecond)
        }
    }

    /// Rapid serial visual presentation: pace is measured in words, not chunks, per minute.
    public struct RSVP: Codable, Sendable, Hashable {
        public static let wordsPerMinuteRange: ClosedRange<Int> = 100...900
        public static let chunkSizeRange: ClosedRange<Int> = 1...3
        public static let defaultWordsPerMinute = 300
        public static let defaultChunkSize = 1

        public var wordsPerMinute: Int {
            didSet { wordsPerMinute = clamped(wordsPerMinute, to: Self.wordsPerMinuteRange) }
        }
        public var chunkSize: Int {
            didSet { chunkSize = clamped(chunkSize, to: Self.chunkSizeRange) }
        }

        public init(wordsPerMinute: Int = RSVP.defaultWordsPerMinute, chunkSize: Int = RSVP.defaultChunkSize) {
            self.wordsPerMinute = clamped(wordsPerMinute, to: Self.wordsPerMinuteRange)
            self.chunkSize = clamped(chunkSize, to: Self.chunkSizeRange)
        }

        private enum CodingKeys: String, CodingKey { case wordsPerMinute, chunkSize }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                wordsPerMinute: (try? values.decode(Int.self, forKey: .wordsPerMinute)) ?? Self.defaultWordsPerMinute,
                chunkSize: (try? values.decode(Int.self, forKey: .chunkSize)) ?? Self.defaultChunkSize
            )
        }
    }
}

private func clamped<T: Comparable>(_ value: T, to range: ClosedRange<T>) -> T {
    min(max(value, range.lowerBound), range.upperBound)
}
