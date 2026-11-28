import Foundation

/// Blank page margins as fractions of the page's width (`left`, `right`) and height (`top`, `bottom`).
public struct ComicCropInsets: Equatable, Hashable, Sendable {
    public var top: Double
    public var left: Double
    public var bottom: Double
    public var right: Double

    public static let zero = ComicCropInsets(top: 0, left: 0, bottom: 0, right: 0)

    public init(top: Double, left: Double, bottom: Double, right: Double) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    /// Fraction of the width left after cropping.
    public var remainingWidth: Double { 1 - left - right }
    /// Fraction of the height left after cropping.
    public var remainingHeight: Double { 1 - top - bottom }
    public var isZero: Bool { self == .zero }
}

/// A rectangle in normalized page coordinates (0...1, origin at the top left).
public struct ComicCropRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Margin detection on a small grayscale copy of a page and the crop derived from it.
public enum ComicMarginCropMath {
    /// No side loses more than this fraction, so at least half of each dimension remains.
    public static let maxInsetPerSide = 0.25
    public static let minRemainingFraction = 0.5

    /// Each side within 0...25% (non-finite values become 0) and at least 50% remaining per axis.
    public static func clamped(_ insets: ComicCropInsets) -> ComicCropInsets {
        func side(_ value: Double) -> Double {
            guard value.isFinite else { return 0 }
            return min(max(value, 0), maxInsetPerSide)
        }
        func axis(_ lead: Double, _ trail: Double) -> (Double, Double) {
            let lead = side(lead)
            let trail = side(trail)
            let excess = lead + trail - (1 - minRemainingFraction)
            guard excess > 0 else { return (lead, trail) }
            return (lead - excess / 2, trail - excess / 2)
        }
        let (top, bottom) = axis(insets.top, insets.bottom)
        let (left, right) = axis(insets.left, insets.right)
        return ComicCropInsets(top: top, left: left, bottom: bottom, right: right)
    }

    /// The area kept by (clamped) insets.
    public static func rect(for insets: ComicCropInsets) -> ComicCropRect {
        let insets = clamped(insets)
        return ComicCropRect(x: insets.left, y: insets.top, width: insets.remainingWidth, height: insets.remainingHeight)
    }

    /// Unifies the crop scale of neighbouring pages so pages do not change size while turning.
    ///
    /// Each axis keeps the largest remaining fraction among the page and its known neighbours
    /// (the least aggressive crop, so no page loses content), and the current page's crop grows
    /// evenly around its own content to that size, shifting toward the side with margin to spare.
    public static func harmonizedCrop(
        current: ComicCropInsets, previous: ComicCropInsets?, next: ComicCropInsets?
    ) -> ComicCropInsets {
        let own = clamped(current)
        let group = [own] + [previous, next].compactMap { $0 }.map(clamped)
        guard group.count > 1 else { return own }
        let width = group.map(\.remainingWidth).max() ?? own.remainingWidth
        let height = group.map(\.remainingHeight).max() ?? own.remainingHeight
        let (left, right) = expand(own.left, own.right, toRemaining: width)
        let (top, bottom) = expand(own.top, own.bottom, toRemaining: height)
        return ComicCropInsets(top: top, left: left, bottom: bottom, right: right)
    }

    /// One crop scale for pages shown together (a two-page spread). Each axis takes the largest
    /// remaining fraction among the (clamped) `crops`, and every page's crop grows evenly around its
    /// own content to it, so facing pages are drawn at one scale. Insets only shrink, so no page
    /// is cropped beyond its own crop. Returns the crops in the given order.
    public static func unifiedCrops(_ crops: [ComicCropInsets]) -> [ComicCropInsets] {
        let own = crops.map(clamped)
        guard own.count > 1 else { return own }
        let width = own.map(\.remainingWidth).max() ?? 1
        let height = own.map(\.remainingHeight).max() ?? 1
        return own.map { crop in
            let (left, right) = expand(crop.left, crop.right, toRemaining: width)
            let (top, bottom) = expand(crop.top, crop.bottom, toRemaining: height)
            return ComicCropInsets(top: top, left: left, bottom: bottom, right: right)
        }
    }

    /// Vertical (webtoon) scrolling: only left and right margins are trimmed, so strips stay joined.
    public static func horizontalOnly(_ insets: ComicCropInsets) -> ComicCropInsets {
        let insets = clamped(insets)
        return ComicCropInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    private static func expand(_ lead: Double, _ trail: Double, toRemaining target: Double) -> (Double, Double) {
        let extra = target - (1 - lead - trail)
        guard extra > 0 else { return (lead, trail) }
        var lead = lead - extra / 2
        var trail = trail - extra / 2
        if lead < 0 {
            trail += lead
            lead = 0
        }
        if trail < 0 {
            lead += trail
            trail = 0
        }
        return (max(lead, 0), max(trail, 0))
    }

    /// Finds blank margins in an 8-bit grayscale image (row-major, top row first), typically a
    /// ≤256 px copy of the page. The background is the border's median tone, so white and black
    /// margins both work. A page whose border is mostly not background (full bleed) or that is
    /// entirely blank gets no crop. `aggressive` accepts more tone variation and a few stray dots
    /// per line (scanner dust, page numbers' noise). The result is raw; `clamped` limits it.
    public static func detectInsets(gray: [UInt8], width: Int, height: Int, aggressive: Bool) -> ComicCropInsets? {
        guard width >= 8, height >= 8, gray.count >= width * height else { return nil }
        var border: [UInt8] = []
        border.reserveCapacity(2 * (width + height))
        for x in 0..<width {
            border.append(gray[x])
            border.append(gray[(height - 1) * width + x])
        }
        for y in 1..<(height - 1) {
            border.append(gray[y * width])
            border.append(gray[y * width + width - 1])
        }
        guard let differs = backgroundTest(border: border, aggressive: aggressive) else { return .zero }

        let noise = noiseFraction(aggressive: aggressive)
        let rowAllowance = Int(Double(width) * noise)
        let columnAllowance = Int(Double(height) * noise)
        func rowHasContent(_ y: Int) -> Bool {
            var count = 0
            let start = y * width
            for x in 0..<width where differs(gray[start + x]) {
                count += 1
                if count > rowAllowance { return true }
            }
            return false
        }
        func columnHasContent(_ x: Int) -> Bool {
            var count = 0
            for y in 0..<height where differs(gray[y * width + x]) {
                count += 1
                if count > columnAllowance { return true }
            }
            return false
        }
        guard let firstRow = (0..<height).first(where: rowHasContent),
              let lastRow = (0..<height).reversed().first(where: rowHasContent),
              let firstColumn = (0..<width).first(where: columnHasContent),
              let lastColumn = (0..<width).reversed().first(where: columnHasContent) else { return .zero }
        // Keep one analysis pixel of margin so a softened edge of the artwork is not cut.
        let top = max(firstRow - 1, 0)
        let bottom = max(height - 1 - lastRow - 1, 0)
        let left = max(firstColumn - 1, 0)
        let right = max(width - 1 - lastColumn - 1, 0)
        return ComicCropInsets(
            top: Double(top) / Double(height), left: Double(left) / Double(width),
            bottom: Double(bottom) / Double(height), right: Double(right) / Double(width)
        )
    }

    /// Blank margins of a page too tall for one small copy (a webtoon strip), analysed as
    /// horizontal bands taken top to bottom at one common scale. Each band's background comes from
    /// its own left and right edges. A side keeps only what every band leaves blank, so no band
    /// loses content; blank bands (gaps between panels) do not limit it, and a full-bleed band
    /// removes the crop. Top and bottom are the blank rows before the first and after the last
    /// band content, over the whole height (vertical reading drops them with `horizontalOnly`).
    /// nil when a band cannot be analysed.
    public static func detectBandedInsets(bands: [ComicGrayBand], aggressive: Bool) -> ComicCropInsets? {
        detectBandedInsets(bandCount: bands.count, aggressive: aggressive) { bands[$0] }
    }

    /// Requests bands in order, only as they're needed. The caller need not keep each rasterized
    /// band alive while producing the next, and a full-bleed band ends analysis immediately.
    public static func detectBandedInsets(
        bandCount: Int, aggressive: Bool, bandAt: (Int) -> ComicGrayBand?
    ) -> ComicCropInsets? {
        guard bandCount > 0 else { return nil }
        var left = Double.infinity
        var right = Double.infinity
        var firstRow: Int?
        var lastRow = 0
        var rowOffset = 0
        for index in 0..<bandCount {
            guard let band = bandAt(index) else { return nil }
            defer { rowOffset += band.height }
            let width = band.width
            let height = band.height
            let gray = band.gray
            guard width >= 8, height >= 1, gray.count >= width * height else { return nil }
            var border: [UInt8] = []
            border.reserveCapacity(2 * height)
            for y in 0..<height {
                border.append(gray[y * width])
                border.append(gray[y * width + width - 1])
            }
            guard let differs = backgroundTest(border: border, aggressive: aggressive) else { return .zero }
            let noise = noiseFraction(aggressive: aggressive)
            let columnAllowance = Int(Double(height) * noise)
            let rowAllowance = Int(Double(width) * noise)
            func columnHasContent(_ x: Int) -> Bool {
                var count = 0
                for y in 0..<height where differs(gray[y * width + x]) {
                    count += 1
                    if count > columnAllowance { return true }
                }
                return false
            }
            var hasDifferentPixel = false
            func rowHasContent(_ y: Int) -> Bool {
                var count = 0
                for x in 0..<width where differs(gray[y * width + x]) {
                    count += 1
                    if count > rowAllowance { return true }
                }
                if count > 0 { hasDifferentPixel = true }
                return false
            }
            // Rows and columns are separate evidence: a thin rule passes the column test's noise
            // allowance but not the row test's (and a thin vertical line the reverse). Content
            // found by either counts; only a band with neither is blank.
            let rows = (0..<height).first(where: rowHasContent).flatMap { first in
                (0..<height).reversed().first(where: rowHasContent).map { first...$0 }
            }
            // If the row search saw only background, a column pass would scan the whole band again.
            guard rows != nil || hasDifferentPixel else { continue }
            let columns = (0..<width).first(where: columnHasContent).flatMap { first in
                (0..<width).reversed().first(where: columnHasContent).map { first...$0 }
            }
            // Where one test found nothing, the extent of the differing pixels inside the other's
            // range stands in for it.
            let horizontal: ClosedRange<Int>
            let vertical: ClosedRange<Int>
            switch (columns, rows) {
            case let (columns?, rows?):
                horizontal = columns
                vertical = rows
            case let (columns?, nil):
                horizontal = columns
                vertical = extent(of: columns, across: height) { x, y in differs(gray[y * width + x]) }
            case let (nil, rows?):
                horizontal = extent(of: rows, across: width) { y, x in differs(gray[y * width + x]) }
                vertical = rows
            case (nil, nil):
                continue
            }
            // One analysis pixel of margin stays, as in `detectInsets`.
            left = min(left, Double(max(horizontal.lowerBound - 1, 0)) / Double(width))
            right = min(right, Double(max(width - 2 - horizontal.upperBound, 0)) / Double(width))
            if firstRow == nil { firstRow = rowOffset + vertical.lowerBound }
            lastRow = rowOffset + vertical.upperBound
        }
        guard left.isFinite, right.isFinite, let firstRow else { return .zero }
        let rows = Double(rowOffset)
        return ComicCropInsets(
            top: Double(max(firstRow - 1, 0)) / rows, left: left,
            bottom: Double(max(rowOffset - 2 - lastRow, 0)) / rows, right: right
        )
    }

    /// The span of positions `0..<count` holding any differing pixel along the lines `lines`
    /// (`differs(line, position)`); the whole span when none does.
    private static func extent(
        of lines: ClosedRange<Int>, across count: Int, differs: (Int, Int) -> Bool
    ) -> ClosedRange<Int> {
        let hit = { (position: Int) in lines.contains { differs($0, position) } }
        guard let first = (0..<count).first(where: hit), let last = (0..<count).reversed().first(where: hit) else {
            return 0...(count - 1)
        }
        return first...last
    }

    /// The test for "not background" from the median border tone, or nil when the border is
    /// mostly not one tone (artwork reaches the edge).
    private static func backgroundTest(border: [UInt8], aggressive: Bool) -> ((UInt8) -> Bool)? {
        guard !border.isEmpty else { return nil }
        let sorted = border.sorted()
        let background = Int(sorted[sorted.count / 2])
        let tolerance = aggressive ? 48 : 24
        let differs: (UInt8) -> Bool = { abs(Int($0) - background) > tolerance }
        let uniform = sorted.lazy.filter { !differs($0) }.count
        guard Double(uniform) >= Double(sorted.count) * 0.6 else { return nil }
        return differs
    }

    private static func noiseFraction(aggressive: Bool) -> Double { aggressive ? 0.03 : 0.005 }
}

/// One horizontal band of a grayscale page copy (8-bit, row-major, top row first).
public struct ComicGrayBand: Sendable {
    public var gray: [UInt8]
    public var width: Int
    public var height: Int

    public init(gray: [UInt8], width: Int, height: Int) {
        self.gray = gray
        self.width = width
        self.height = height
    }
}
