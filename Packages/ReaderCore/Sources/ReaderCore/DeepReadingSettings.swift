import Foundation

extension ViewerSettings {
    public struct TTSPronunciationRule: Codable, Sendable, Hashable, Identifiable {
        public var id: UUID
        public var source: String
        public var spoken: String
        public var caseSensitive: Bool
        public var isEnabled: Bool

        public init(
            id: UUID = UUID(), source: String = "", spoken: String = "",
            caseSensitive: Bool = false, isEnabled: Bool = true
        ) {
            self.id = id
            self.source = source
            self.spoken = spoken
            self.caseSensitive = caseSensitive
            self.isEnabled = isEnabled
        }

        private enum CodingKeys: String, CodingKey { case id, source, spoken, caseSensitive, isEnabled }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: (try? values.decode(UUID.self, forKey: .id)) ?? UUID(),
                source: (try? values.decode(String.self, forKey: .source)) ?? "",
                spoken: (try? values.decode(String.self, forKey: .spoken)) ?? "",
                caseSensitive: (try? values.decode(Bool.self, forKey: .caseSensitive)) ?? false,
                isEnabled: (try? values.decode(Bool.self, forKey: .isEnabled)) ?? true
            )
        }
    }

    // Screen, headphone and symbol speech preferences stay in `reader` to keep their persisted keys.
    public struct Speech: Codable, Sendable, Hashable {
        public static let pitchMultiplierRange: ClosedRange<Double> = 0.5...2.0
        public static let defaultPitchMultiplier = 1.0
        public static let maxPronunciationRules = 64

        public var pitchMultiplier: Double {
            didSet { pitchMultiplier = Self.validatedPitch(pitchMultiplier) }
        }
        public var allowManualPageTurn: Bool
        public var skipParentheses: Bool
        public var skipSquareBrackets: Bool
        public var skipCJKBrackets: Bool
        public var pronunciationRules: [TTSPronunciationRule] {
            didSet {
                if pronunciationRules.count > Self.maxPronunciationRules {
                    pronunciationRules.removeLast(pronunciationRules.count - Self.maxPronunciationRules)
                }
            }
        }

        public init(
            pitchMultiplier: Double = Speech.defaultPitchMultiplier, allowManualPageTurn: Bool = true,
            skipParentheses: Bool = false, skipSquareBrackets: Bool = false, skipCJKBrackets: Bool = false,
            pronunciationRules: [TTSPronunciationRule] = []
        ) {
            self.pitchMultiplier = Self.validatedPitch(pitchMultiplier)
            self.allowManualPageTurn = allowManualPageTurn
            self.skipParentheses = skipParentheses
            self.skipSquareBrackets = skipSquareBrackets
            self.skipCJKBrackets = skipCJKBrackets
            self.pronunciationRules = Array(pronunciationRules.prefix(Self.maxPronunciationRules))
        }

        private static func validatedPitch(_ value: Double) -> Double {
            value.isFinite ? (clamped(value, to: pitchMultiplierRange) * 10).rounded() / 10 : defaultPitchMultiplier
        }

        private enum CodingKeys: String, CodingKey {
            case pitchMultiplier, allowManualPageTurn, skipParentheses, skipSquareBrackets, skipCJKBrackets
            case pronunciationRules
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                pitchMultiplier: (try? values.decode(Double.self, forKey: .pitchMultiplier)) ?? Self.defaultPitchMultiplier,
                allowManualPageTurn: (try? values.decode(Bool.self, forKey: .allowManualPageTurn)) ?? true,
                skipParentheses: (try? values.decode(Bool.self, forKey: .skipParentheses)) ?? false,
                skipSquareBrackets: (try? values.decode(Bool.self, forKey: .skipSquareBrackets)) ?? false,
                skipCJKBrackets: (try? values.decode(Bool.self, forKey: .skipCJKBrackets)) ?? false,
                pronunciationRules: (try? values.decode([TTSPronunciationRule].self, forKey: .pronunciationRules)) ?? []
            )
        }
    }

    public struct AutoScroll: Codable, Sendable, Hashable {
        public static let pointsPerSecondRange: ClosedRange<Double> = 10...200
        public static let defaultPointsPerSecond = 40.0

        public var pointsPerSecond: Double {
            didSet { pointsPerSecond = Self.validatedSpeed(pointsPerSecond) }
        }
        public var edgeFadeEnabled: Bool

        public init(pointsPerSecond: Double = AutoScroll.defaultPointsPerSecond, edgeFadeEnabled: Bool = true) {
            self.pointsPerSecond = Self.validatedSpeed(pointsPerSecond)
            self.edgeFadeEnabled = edgeFadeEnabled
        }

        private static func validatedSpeed(_ value: Double) -> Double {
            value.isFinite ? clamped(value, to: pointsPerSecondRange) : defaultPointsPerSecond
        }

        private enum CodingKeys: String, CodingKey { case pointsPerSecond, edgeFadeEnabled }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                pointsPerSecond: (try? values.decode(Double.self, forKey: .pointsPerSecond)) ?? Self.defaultPointsPerSecond,
                edgeFadeEnabled: (try? values.decode(Bool.self, forKey: .edgeFadeEnabled)) ?? true
            )
        }
    }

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
