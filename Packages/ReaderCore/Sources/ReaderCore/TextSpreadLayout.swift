import Foundation

/// Where the text columns of a paged TXT or EPUB screen sit: one page, or two pages side by side
/// (a spread) on a landscape screen where two comfortable columns fit at the text size. All
/// values are points (CSS pixels in EPUB).
public enum TextSpreadLayout {
    /// A spread shows only where two columns of this many ems of the text size fit; each column
    /// is still at most `maximumLineWidth`, so at large text sizes it holds fewer ems.
    public static let minimumColumnEms: Double = 22
    /// Lines never get longer than this, as in scroll mode.
    public static let maximumLineWidth: Double = 760
    /// A single page always keeps at least this much text width.
    static let minimumTextWidth: Double = 44

    public struct Columns: Equatable, Sendable {
        /// 1, or 2 for a spread.
        public let count: Int
        /// From the leading edge of the screen to the first column.
        public let leadingMargin: Double
        public let columnWidth: Double
        /// Between the two columns of a spread; 0 for a single page.
        public let gutter: Double

        /// The x of column `index` (0 or 1).
        public func columnX(_ index: Int) -> Double { leadingMargin + Double(index) * (columnWidth + gutter) }
    }

    /// A spread's outer margin and half its gutter: the reader's margin, at least one em, so
    /// the two columns never touch.
    public static func spreadSide(horizontalMargin: Double, fontSize: Double) -> Double {
        max(max(0, horizontalMargin), max(0, fontSize))
    }

    /// The narrowest screen that shows a spread: two columns of `minimumColumnEms`, the outer
    /// margins and the gutter.
    public static func minimumSpreadWidth(horizontalMargin: Double, fontSize: Double) -> Double {
        2 * minimumColumnEms * max(0, fontSize) + 4 * spreadSide(horizontalMargin: horizontalMargin, fontSize: fontSize)
    }

    /// Whether the reader is landscape: judged from the reader's whole size, never from the text
    /// area left between bars and margins.
    public static func isLandscape(readerWidth: Double, readerHeight: Double) -> Bool {
        readerWidth.isFinite && readerHeight.isFinite && readerWidth > readerHeight
    }

    /// Whether a page area `width` wide shows a spread in a reader that is (or is not) landscape.
    public static func showsSpread(
        _ mode: ViewerSettings.Text.PageSpread, width: Double, landscape: Bool, horizontalMargin: Double, fontSize: Double
    ) -> Bool {
        mode == .automatic && landscape && width.isFinite
            && width >= minimumSpreadWidth(horizontalMargin: horizontalMargin, fontSize: fontSize)
    }

    /// The columns of a page area `width` wide. A single page keeps the reader's margin, grown to
    /// center lines of at most `maximumLineWidth`; a spread has two equal columns, each at most
    /// `maximumLineWidth`, with margins and gutter of `spreadSide` (grown the same way).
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

/// Page turns over screens of `pagesPerScreen` consecutive pages of one loaded window, the first
/// of which is the screen's leading page (the reading position). Spread screens start at pages
/// of one parity, the window's `pairing` (0 or 1), so every turn moves by a whole spread. A
/// spread is never split across two windows: where a window cannot fill one, the turn reloads
/// the adjacent window from that spread instead.
public enum SpreadPaging {
    /// What a turn does.
    public enum Turn: Equatable, Sendable {
        /// Shows the screen led by this page of the window.
        case show(Int)
        /// Past the window's edge: the adjacent window, as without spreads.
        case adjacentWindow
        /// The window ends inside the coming spread: the following window, starting at this page.
        case followingWindow(from: Int)
        /// The spread before starts in the previous window: the previous window, ending where
        /// this page starts.
        case precedingWindow(endingAt: Int)
        /// Nothing precedes the window: its spreads restart from its first page, shown now.
        case restartPairing
    }

    /// The leading page of the screen showing `page` under `pairing`.
    public static func leadingPage(showing page: Int, pagesPerScreen: Int, pairing: Int) -> Int {
        let page = max(0, page)
        guard pagesPerScreen > 1 else { return page }
        let offset = ((page - pairing) % 2 + 2) % 2
        return max(0, page - offset)
    }

    /// The pairing that ends a window of `pageCount` pages with a whole spread (a turn back
    /// arrived at its end).
    public static func pairing(endingWith pageCount: Int) -> Int { max(0, pageCount) % 2 }

    /// The pairing of a window whose first page is page `firstPage` of the book's index: spreads
    /// start at even book pages.
    public static func pairing(firstBookPage firstPage: Int) -> Int { max(0, firstPage) % 2 }

    /// A turn in `direction` from the screen led by `leading`. `hasPage` cuts pages as needed;
    /// `hasPreceding`/`hasFollowing` say whether the book continues before or after the window.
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

    /// Where read-aloud reaching `page` goes: the screen showing it, or, when the window ends
    /// inside that spread, the following window from its leading page, as a turn there would.
    public static func follow(
        page: Int, pagesPerScreen: Int, pairing: Int, hasFollowing: Bool, hasPage: (Int) -> Bool
    ) -> Turn {
        let leading = leadingPage(showing: page, pagesPerScreen: pagesPerScreen, pairing: pairing)
        // A window from its own first page would be this window again.
        if pagesPerScreen <= 1 || leading == 0 || !hasFollowing || hasPage(leading + 1) { return .show(leading) }
        return .followingWindow(from: leading)
    }

    /// Whether the screen starting at `leading` shows `page`.
    public static func screen(from leading: Int, pagesPerScreen: Int, shows page: Int) -> Bool {
        page >= leading && page < leading + max(1, pagesPerScreen)
    }

    /// Whether an indexed window of book pages `first...last` holds whole spreads: it starts on
    /// an even book page and ends on an odd one, or at the book's last page.
    public static func isAligned(firstPage first: Int, lastPage last: Int, bookPageCount: Int) -> Bool {
        first % 2 == 0 && (last % 2 == 1 || last == bookPageCount - 1)
    }

    /// The indexed window to load for spreads: from the even page at or before `first`, through
    /// `last` or the page after it so it ends on an odd page (never past the book's last page).
    public static func alignedWindow(firstPage first: Int, lastPage last: Int, bookPageCount: Int) -> ClosedRange<Int> {
        let start = max(0, first - first % 2)
        var end = max(start, last)
        if end % 2 == 0, end + 1 < bookPageCount { end += 1 }
        return start...end
    }
}
