import Foundation
#if canImport(CoreGraphics)
// Darwin's Foundation does not re-export CGRect geometry such as `intersection`.
import CoreGraphics
#endif

public struct ComicSpreadSlot: Equatable, Hashable, Sendable {
    public let pages: [Int]

    public init(pages: [Int]) {
        self.pages = pages
    }

    public var anchorPage: Int { pages.min() ?? 0 }

    public func contains(_ page: Int) -> Bool { pages.contains(page) }
}

public struct ComicSpreadPlanner: Equatable, Sendable {
    public static let wideAspectRatio = 1.15

    public let slots: [ComicSpreadSlot]
    private let slotByPage: [Int]

    // Aspect ratios are width / height, indexed by page.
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

    public func slotIndex(forPage page: Int) -> Int? {
        guard slotByPage.indices.contains(page) else { return nil }
        return slotByPage[page]
    }

    public func anchorPage(forSlot slot: Int) -> Int? {
        guard slots.indices.contains(slot) else { return nil }
        return slots[slot].anchorPage
    }

    public func anchorPage(forPage page: Int) -> Int? {
        slotIndex(forPage: page).flatMap(anchorPage(forSlot:))
    }

    public var finalSpread: ComicSpreadSlot? {
        guard let last = slots.last, last.pages.count == 2 else { return nil }
        return last
    }

    public func preservesFinalSpreadCompletion(at anchor: Int, from completedPage: Int?) -> Bool {
        finalSpread?.anchorPage == anchor && completedPage == pageCount - 1
    }

    public func visibleFinalPageAnchor(
        screenPages: [Int], lastPageFrame: CGRect, clip: CGRect
    ) -> Int? {
        guard let last = slots.last, last.pages == screenPages else { return nil }
        let visible = clip.intersection(lastPageFrame)
        guard !visible.isNull, visible.width > 0.5, visible.height > 0.5 else { return nil }
        return last.anchorPage
    }
}
