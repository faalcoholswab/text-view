import Foundation

/// Zero-based page coordinates shared by the readout, scrubber and search results.
/// A spread ends at the chapter boundary even if the facing page is blank.
public struct ReaderPageReadout: Equatable, Sendable {
    public let index: Int
    public let count: Int
    public let isExact: Bool
    public let lastIndex: Int

    public init(index: Int, count: Int, isExact: Bool = false, pagesPerScreen: Int = 1) {
        self.count = max(1, count)
        self.index = min(max(0, index), self.count - 1)
        self.isExact = isExact
        lastIndex = self.index + min(max(1, pagesPerScreen), self.count - self.index) - 1
    }

    public func shows(_ page: Int) -> Bool { (index...lastIndex).contains(page) }

    public var fraction: Double {
        if lastIndex == count - 1, index > 0 { return 1 }
        return Double(index) / Double(max(1, count - 1))
    }

    /// The inverse of the page jump. In particular, scrubbing to either end is exact.
    public static func index(at fraction: Double, count: Int) -> Int {
        guard count > 1, fraction.isFinite, fraction > 0 else { return 0 }
        let position = (fraction * Double(count - 1)).rounded()
        return position >= Double(count - 1) ? count - 1 : Int(position)
    }

    public static func fraction(at offset: UInt64, start: UInt64, end: UInt64) -> Double {
        guard end > start, offset > start else { return 0 }
        return Double(min(end, offset) - start) / Double(end - start)
    }
}
