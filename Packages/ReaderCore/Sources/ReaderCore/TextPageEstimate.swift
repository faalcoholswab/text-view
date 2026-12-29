import Foundation

public struct TextPageEstimate: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public var byteRange: Range<UInt64>
        public var pageIndex: Int
        public var pageCount: Int
        public var isComplete: Bool
        public var lastPageStartByte: UInt64?

        public init(
            byteRange: Range<UInt64>, pageIndex: Int, pageCount: Int, isComplete: Bool, lastPageStartByte: UInt64? = nil
        ) {
            self.byteRange = byteRange
            self.pageIndex = pageIndex
            self.pageCount = pageCount
            self.isComplete = isComplete
            self.lastPageStartByte = lastPageStartByte
        }
    }

    public let index: Int
    public let count: Int

    public static func resolve(
        _ window: Window, measured: [(range: Range<UInt64>, count: Int)], contentStart: UInt64, fileSize: UInt64
    ) -> TextPageEstimate? {
        let windowRange = window.byteRange
        let currentPages = max(1, window.pageCount)
        let windowBytes = max(UInt64(1), windowRange.upperBound - windowRange.lowerBound)
        let measuredBytes = measured.reduce(UInt64(0)) { $0 + ($1.range.upperBound - $1.range.lowerBound) }
        let measuredPages = measured.reduce(0) { $0 + $1.count }
        let bytesPerPage: Double
        if measuredBytes > 0, measuredPages > 0 {
            bytesPerPage = Double(measuredBytes) / Double(measuredPages)
        } else if window.isComplete {
            bytesPerPage = Double(windowBytes) / Double(currentPages)
        } else if currentPages > 1, let cut = window.lastPageStartByte, cut > windowRange.lowerBound {
            bytesPerPage = Double(cut - windowRange.lowerBound) / Double(currentPages - 1)
        } else {
            return nil
        }
        let windowPages = window.isComplete
            ? currentPages
            : max(currentPages, Int((Double(windowBytes) / max(1, bytesPerPage)).rounded()))
        let preceding = pages(
            in: min(contentStart, windowRange.lowerBound)..<windowRange.lowerBound, measured: measured,
            bytesPerPage: bytesPerPage
        )
        let following = pages(
            in: windowRange.upperBound..<max(fileSize, windowRange.upperBound), measured: measured,
            bytesPerPage: bytesPerPage
        )
        let count = max(1, preceding + windowPages + following)
        let local = min(max(0, window.pageIndex), currentPages - 1)
        return TextPageEstimate(index: min(max(0, preceding + local), count - 1), count: count)
    }

    /// A partial cut can arrive on every frame while one window is being laid out.
    /// Keep its first usable estimate until there is a complete window or a new layout.
    public struct Preview: Sendable {
        private var range: Range<UInt64>?
        private var leading = 0
        private var total = 0

        public init() {}

        public mutating func resolve(
            _ window: Window, measured: [(range: Range<UInt64>, count: Int)], contentStart: UInt64, fileSize: UInt64
        ) -> TextPageEstimate? {
            let local = min(max(0, window.pageIndex), max(1, window.pageCount) - 1)
            if !window.isComplete, range == window.byteRange {
                total = max(total, leading + local + 1)
                return TextPageEstimate(index: leading + local, count: total)
            }
            guard let estimate = TextPageEstimate.resolve(
                window, measured: measured, contentStart: contentStart, fileSize: fileSize
            ) else { return nil }
            range = window.byteRange
            leading = max(0, estimate.index - local)
            total = estimate.count
            return estimate
        }
    }

    private static func pages(
        in span: Range<UInt64>, measured: [(range: Range<UInt64>, count: Int)], bytesPerPage: Double
    ) -> Int {
        let entries = measured.filter { $0.range.lowerBound >= span.lowerBound && $0.range.upperBound <= span.upperBound }
        let exactPages = entries.reduce(0) { $0 + $1.count }
        let exactBytes = entries.reduce(UInt64(0)) { $0 + ($1.range.upperBound - $1.range.lowerBound) }
        let spanBytes = span.upperBound - span.lowerBound
        let unmeasured = spanBytes > exactBytes ? spanBytes - exactBytes : 0
        guard unmeasured > 0 else { return exactPages }
        return exactPages + max(1, Int((Double(unmeasured) / max(1, bytesPerPage)).rounded()))
    }
}
