import Foundation

/// Records which short character runs a book contains. A lookup can report a run that is absent,
/// but never misses one that is present, if the book and the query were folded the same way.
public struct SearchSignature: Sendable, Hashable {
    public static let formatVersion = 1
    static let minimumBits = 1 << 13
    static let maximumBits = 1 << 20

    private let words: [UInt64]

    private init(words: [UInt64]) { self.words = words }

    public init?(data: Data) {
        let count = data.count / 8
        guard data.count.isMultiple(of: 8), count.nonzeroBitCount == 1,
              (Self.minimumBits...Self.maximumBits).contains(count * 64) else { return nil }
        words = data.withUnsafeBytes { raw in
            (0..<count).map { UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self)) }
        }
    }

    public var data: Data {
        words.map(\.littleEndian).withUnsafeBytes { Data($0) }
    }

    var bitCount: Int { words.count * 64 }

    public func mayContain(_ folded: [UInt32]) -> Bool {
        var window = Window()
        let mask = UInt64(bitCount - 1)
        for value in folded {
            let runs = window.append(value)
            for hash in [runs.two, runs.four, runs.six] {
                guard let hash else { break }
                let bit = hash & mask
                if words[Int(bit >> 6)] & (1 << (bit & 63)) == 0 { return false }
            }
        }
        return true
    }

    /// Splits Hangul syllables so UTF-16 text and queries get runs long enough to tell books apart.
    public static func scalars(inUTF16Of folded: String) -> [UInt32] {
        var result: [UInt32] = []
        result.reserveCapacity(folded.utf16.count * 2)
        for unit in folded.utf16 { expand(unit) { result.append($0) } }
        return result
    }

    @inline(__always)
    private static func expand(_ unit: UInt16, _ body: (UInt32) -> Void) {
        let value = UInt32(unit)
        guard (0xAC00...0xD7A3).contains(value) else { return body(value) }
        let index = value - 0xAC00
        body(0x1100 + index / 588)
        body(0x1161 + (index % 588) / 28)
        if !index.isMultiple(of: 28) { body(0x11A7 + index % 28) }
    }

    /// The last six scalars, three per word, hashed as runs of two, four and six.
    private struct Window {
        private static let mask: UInt64 = (1 << 63) - 1
        private var recent: UInt64 = 0
        private var older: UInt64 = 0
        private var count = 0

        @inline(__always)
        mutating func append(_ value: UInt32) -> (two: UInt64?, four: UInt64?, six: UInt64?) {
            older = ((older << 21) | (recent >> 42)) & Self.mask
            recent = ((recent << 21) | UInt64(value)) & Self.mask
            if count < 6 { count += 1 }
            guard count >= 2 else { return (nil, nil, nil) }
            let two = Self.hash(recent & ((1 << 42) - 1), 0, seed: 0x9E37_79B9_7F4A_7C15)
            guard count >= 4 else { return (two, nil, nil) }
            let four = Self.hash(recent, older & ((1 << 21) - 1), seed: 0xC2B2_AE3D_27D4_EB4F)
            guard count == 6 else { return (two, four, nil) }
            return (two, four, Self.hash(recent, older, seed: 0x1656_67B1_9E37_79F9))
        }

        @inline(__always)
        private static func hash(_ low: UInt64, _ high: UInt64, seed: UInt64) -> UInt64 {
            var value = (low ^ seed) &* 0xBF58_476D_1CE4_E5B9
            value ^= value >> 32
            value = (value ^ high) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 29)
        }
    }

    public struct Builder: Sendable {
        private var words = [UInt64](repeating: 0, count: SearchSignature.maximumBits / 64)
        private var window = Window()

        public init() {}

        @inline(__always)
        public mutating func append(_ value: UInt32) {
            let runs = window.append(value)
            if let two = runs.two { set(two) }
            if let four = runs.four { set(four) }
            if let six = runs.six { set(six) }
        }

        @inline(__always)
        private mutating func set(_ hash: UInt64) {
            let bit = hash & UInt64(SearchSignature.maximumBits - 1)
            words[Int(bit >> 6)] |= 1 << (bit & 63)
        }

        public mutating func append(utf16Of folded: String) {
            for unit in folded.utf16 { SearchSignature.expand(unit) { append($0) } }
        }

        /// Matches never span separate pages or chapters.
        public mutating func endSection() { window = Window() }

        public func finish() -> SearchSignature {
            var words = words
            while words.count * 64 > SearchSignature.minimumBits {
                let half = words.count / 2
                let folded = (0..<half).map { words[$0] | words[$0 + half] }
                let used = folded.reduce(0) { $0 + $1.nonzeroBitCount }
                guard used * 2 <= folded.count * 64 else { break }
                words = folded
            }
            return SearchSignature(words: words)
        }
    }
}
