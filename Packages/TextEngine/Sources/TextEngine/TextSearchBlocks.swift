import Foundation

/// A bounded filter for large snapshots. One bit records the presence of a
/// run of four folded codes. A set bit is never sufficient to return a hit.
struct TextSearchBlocks: Sendable {
    static let maxFileBytes = 128 * 1024 * 1024
    static let longestPattern = 192
    // Use a short slice of the neighbors for excerpts and cross-block hits.
    // Each slice holds at least 512 source scalars, enough for the longest
    // supported needle plus the context on both sides.
    static let checkpointsPerBlock = 8
    private static let maxBlocks = 2048
    private static let wordsPerBlock = 512

    let stride: Int
    private var words: [UInt64] = []
    private var window: UInt32 = 0
    private var base = 0
    private var overlap = 0

    init(byteCount: Int) {
        let division = Self.checkpointsPerBlock
        let minimum = max(4096, (byteCount + Self.maxBlocks - 1) / Self.maxBlocks)
        stride = ((minimum + division - 1) / division) * division
        words.reserveCapacity(Self.wordsPerBlock * ((byteCount + stride - 1) / stride))
    }

    mutating func startBlock() {
        base = words.count
        words.append(contentsOf: repeatElement(0, count: Self.wordsPerBlock))
        // Any supported pattern starting in the previous block fits in it plus
        // this prefix. Keep the rolling window intact across the boundary.
        overlap = base > 0 ? Self.longestPattern - 1 : 0
    }

    @inline(__always)
    private static func bit(_ value: UInt32) -> Int {
        Int((value &* 0x9E37_79B1) >> 17)
    }

    @inline(__always)
    mutating func append(_ byte: UInt8) {
        window = (window << 8) | UInt32(byte)
        let bit = Self.bit(window)
        let word = base + (bit >> 6)
        let mask = UInt64(1) << (bit & 63)
        words[word] |= mask
        if overlap > 0 {
            words[word - Self.wordsPerBlock] |= mask
            overlap -= 1
        }
    }

    func candidateWindows(_ needle: [UInt8], checkpointCount: Int) throws -> [Range<Int>]? {
        guard (4...Self.longestPattern).contains(needle.count) else { return nil }
        var bits = [Int]()
        var window: UInt32 = 0
        for (index, byte) in needle.enumerated() {
            window = (window << 8) | UInt32(byte)
            if index >= 3 { bits.append(Self.bit(window)) }
        }
        var result = [Range<Int>]()
        var covered = 0
        let count = words.count / Self.wordsPerBlock
        for block in 0..<count {
            if block.isMultiple(of: 32) { try Task.checkCancellation() }
            let base = block * Self.wordsPerBlock
            guard bits.allSatisfy({ words[base + ($0 >> 6)] & (1 << ($0 & 63)) != 0 }) else { continue }
            let lower = max(0, block * Self.checkpointsPerBlock - 1)
            let upper = min(checkpointCount, (block + 1) * Self.checkpointsPerBlock + 1)
            if let last = result.last, lower <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<upper
                covered += upper - last.upperBound
            } else {
                result.append(lower..<upper)
                covered += upper - lower
            }
            if covered * 2 > checkpointCount { return nil }
        }
        return result
    }
}
