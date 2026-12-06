import Foundation

// Geometry is in points for TXT and CSS pixels for EPUB.
public enum TextSpreadLayout {
    public static let minimumColumnEms: Double = 22
    public static let maximumLineWidth: Double = 760
    static let minimumTextWidth: Double = 44

    public struct Columns: Equatable, Sendable {
        public let count: Int
        public let leadingMargin: Double
        public let columnWidth: Double
        public let gutter: Double

        public func columnX(_ index: Int) -> Double { leadingMargin + Double(index) * (columnWidth + gutter) }
    }

    public static func spreadSide(horizontalMargin: Double, fontSize: Double) -> Double {
        max(max(0, horizontalMargin), max(0, fontSize))
    }

    public static func minimumSpreadWidth(horizontalMargin: Double, fontSize: Double) -> Double {
        2 * minimumColumnEms * max(0, fontSize) + 4 * spreadSide(horizontalMargin: horizontalMargin, fontSize: fontSize)
    }

    public static func isLandscape(readerWidth: Double, readerHeight: Double) -> Bool {
        readerWidth.isFinite && readerHeight.isFinite && readerWidth > readerHeight
    }

    public static func showsSpread(
        _ mode: ViewerSettings.Text.PageSpread, width: Double, landscape: Bool, horizontalMargin: Double, fontSize: Double
    ) -> Bool {
        mode == .automatic && landscape && width.isFinite
            && width >= minimumSpreadWidth(horizontalMargin: horizontalMargin, fontSize: fontSize)
    }

    public static func columns(
        _ mode: ViewerSettings.Text.PageSpread, width: Double, landscape: Bool, horizontalMargin: Double, fontSize: Double
    ) -> Columns {
        let width = max(0, width)
        if showsSpread(mode, width: width, landscape: landscape, horizontalMargin: horizontalMargin, fontSize: fontSize) {
            let side = max(spreadSide(horizontalMargin: horizontalMargin, fontSize: fontSize),
                           (width / 2 - maximumLineWidth) / 2)
            return Columns(count: 2, leadingMargin: side, columnWidth: max(1, width / 2 - 2 * side), gutter: 2 * side)
        }
        let margin = min(max(0, horizontalMargin) + max(0, (width - maximumLineWidth) / 2),
                         max(0, (width - minimumTextWidth) / 2))
        return Columns(count: 1, leadingMargin: margin, columnWidth: max(1, width - 2 * margin), gutter: 0)
    }
}

public enum SpreadPaging {
    public enum Turn: Equatable, Sendable {
        case show(Int)
        case adjacentWindow
        case followingWindow(from: Int)
        case precedingWindow(endingAt: Int)
        case restartPairing
    }

    public static func leadingPage(showing page: Int, pagesPerScreen: Int, pairing: Int) -> Int {
        let page = max(0, page)
        guard pagesPerScreen > 1 else { return page }
        let offset = ((page - pairing) % 2 + 2) % 2
        return max(0, page - offset)
    }

    public static func pairing(endingWith pageCount: Int) -> Int { max(0, pageCount) % 2 }

    public static func pairing(firstBookPage firstPage: Int) -> Int { max(0, firstPage) % 2 }

    public static func turn(
        from leading: Int, direction: Int, pagesPerScreen: Int, hasPreceding: Bool, hasFollowing: Bool,
        hasPage: (Int) -> Bool
    ) -> Turn {
        let span = max(1, pagesPerScreen)
        if direction > 0 {
            let target = leading + span
            guard hasPage(target) else { return .adjacentWindow }
            if span == 1 || hasPage(target + 1) || !hasFollowing { return .show(target) }
            return .followingWindow(from: target)
        }
        let target = leading - span
        if target >= 0 { return .show(target) }
        guard span > 1, target == -1, leading > 0 else { return .adjacentWindow }
        return hasPreceding ? .precedingWindow(endingAt: leading) : .restartPairing
    }

    public static func follow(
        page: Int, pagesPerScreen: Int, pairing: Int, hasFollowing: Bool, hasPage: (Int) -> Bool
    ) -> Turn {
        let leading = leadingPage(showing: page, pagesPerScreen: pagesPerScreen, pairing: pairing)
        if pagesPerScreen <= 1 || leading == 0 || !hasFollowing || hasPage(leading + 1) { return .show(leading) }
        return .followingWindow(from: leading)
    }

    public static func screen(from leading: Int, pagesPerScreen: Int, shows page: Int) -> Bool {
        page >= leading && page < leading + max(1, pagesPerScreen)
    }

    public static func isAligned(firstPage first: Int, lastPage last: Int, bookPageCount: Int) -> Bool {
        first % 2 == 0 && (last % 2 == 1 || last == bookPageCount - 1)
    }

    public static func alignedWindow(firstPage first: Int, lastPage last: Int, bookPageCount: Int) -> ClosedRange<Int> {
        let start = max(0, first - first % 2)
        var end = max(start, last)
        if end % 2 == 0, end + 1 < bookPageCount { end += 1 }
        return start...end
    }
}
