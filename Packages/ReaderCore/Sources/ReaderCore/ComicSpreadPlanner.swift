import Foundation
#if canImport(CoreGraphics)
// Darwin's Foundation does not re-export CGRect geometry such as `intersection`.
import CoreGraphics
#endif

/// One screen of a comic: one page, or two facing pages, in visual left → right order.
public struct ComicSpreadSlot: Equatable, Hashable, Sendable {
    public let pages: [Int]

    public init(pages: [Int]) {
        self.pages = pages
    }

    /// The page read first in this slot (the lower index, in either reading direction).
    public var anchorPage: Int { pages.min() ?? 0 }

    public func contains(_ page: Int) -> Bool { pages.contains(page) }
}

/// Groups comic pages into screens. Deterministic for the same input.
///
/// Rules, in reading order: the cover stands alone when `coverPageAlone`; a wide page (a printed
/// two-page spread, `width / height > 1.15`) stands alone when `widePageAlone`; other pages pair up.
/// Pairing restarts after every lone wide page, so a page left without a partner right before a
/// wide page is shown alone and the page after it opens a new pair. Unknown ratios count as
/// ordinary (not wide) pages.
public struct ComicSpreadPlanner: Equatable, Sendable {
    public static let wideAspectRatio = 1.15

    public let slots: [ComicSpreadSlot]
    private let slotByPage: [Int]

    /// `aspectRatios[i]` is page `i`'s `width / height`; missing entries and nil are unknown.
    public init(
        pageCount: Int, aspectRatios: [Double?] = [], spreads: Bool, coverPageAlone: Bool, widePageAlone: Bool,
        direction: ComicReadingDirection
    ) {
        let count = max(pageCount, 0)
        let pairs = spreads && direction != .vertical
        func isWide(_ page: Int) -> Bool {
            guard widePageAlone, page < aspectRatios.count, let ratio = aspectRatios[page], ratio.isFinite else {
                return false
            }
            return ratio > Self.wideAspectRatio
        }
        var groups: [[Int]] = []
        groups.reserveCapacity(pairs ? count / 2 + 1 : count)
        var page = 0
        if pairs, coverPageAlone, count > 0 {
            groups.append([0])
            page = 1
        }
        while page < count {
            if pairs, !isWide(page), page + 1 < count, !isWide(page + 1) {
                groups.append([page, page + 1])
                page += 2
            } else {
                groups.append([page])
                page += 1
            }
        }
        let rightToLeft = direction == .rightToLeft
        slots = groups.map { ComicSpreadSlot(pages: rightToLeft ? $0.reversed() : $0) }
        var lookup = [Int](repeating: 0, count: count)
        for (index, group) in groups.enumerated() {
            for member in group { lookup[member] = index }
        }
        slotByPage = lookup
    }

    public var pageCount: Int { slotByPage.count }

    /// The slot showing `page`, or nil for a page outside the comic.
    public func slotIndex(forPage page: Int) -> Int? {
        guard slotByPage.indices.contains(page) else { return nil }
        return slotByPage[page]
    }

    /// The navigation anchor of a slot: the page read first.
    public func anchorPage(forSlot slot: Int) -> Int? {
        guard slots.indices.contains(slot) else { return nil }
        return slots[slot].anchorPage
    }

    /// The anchor page of the slot showing `page`.
    public func anchorPage(forPage page: Int) -> Int? {
        slotIndex(forPage: page).flatMap(anchorPage(forSlot:))
    }

    public var finalSpread: ComicSpreadSlot? {
        guard let last = slots.last, last.pages.count == 2 else { return nil }
        return last
    }

    /// The final page was already read on its own; pairing it changes only the saved anchor.
    public func preservesFinalSpreadCompletion(at anchor: Int, from completedPage: Int?) -> Bool {
        finalSpread?.anchorPage == anchor && completedPage == pageCount - 1
    }

    /// A report for a superseded pairing or a bitmap outside the clip cannot finish a spread.
    public func visibleFinalSpreadAnchor(
        screenPages: [Int], lastPageFrame: CGRect, clip: CGRect
    ) -> Int? {
        guard let finalSpread, finalSpread.pages == screenPages else { return nil }
        let visible = clip.intersection(lastPageFrame)
        guard !visible.isNull, visible.width > 0.5, visible.height > 0.5 else { return nil }
        return finalSpread.anchorPage
    }
}
