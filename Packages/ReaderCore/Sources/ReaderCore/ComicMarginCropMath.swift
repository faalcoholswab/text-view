import Foundation

// Insets are fractions of the corresponding page dimension.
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

    public var remainingWidth: Double { 1 - left - right }
    public var remainingHeight: Double { 1 - top - bottom }
    public var isZero: Bool { self == .zero }
}

// Normalized page coordinates, with a top-left origin.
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

public enum ComicMarginCropMath {
    public static let maxInsetPerSide = 0.25
    public static let minRemainingFraction = 0.5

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

    public static func rect(for insets: ComicCropInsets) -> ComicCropRect {
        let insets = clamped(insets)
        return ComicCropRect(x: insets.left, y: insets.top, width: insets.remainingWidth, height: insets.remainingHeight)
    }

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

    // Supply a top-down, row-major 8-bit grayscale proxy.
    public static func detectInsets(gray: [UInt8], width: Int, height: Int, aggressive: Bool) -> ComicCropInsets? {
        guard width >= 8, height >= 8,
              let pixelCount = width.multipliedReportingOverflow(by: height).overflow ? nil : width * height,
              gray.count >= pixelCount else { return nil }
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
        // Leave room for artwork edges softened by downsampling.
        let top = max(firstRow - 1, 0)
        let bottom = max(height - 1 - lastRow - 1, 0)
        let left = max(firstColumn - 1, 0)
        let right = max(width - 1 - lastColumn - 1, 0)
        return ComicCropInsets(
            top: Double(top) / Double(height), left: Double(left) / Double(width),
            bottom: Double(bottom) / Double(height), right: Double(right) / Double(width)
        )
    }

    public static func detectBandedInsets(bands: [ComicGrayBand], aggressive: Bool) -> ComicCropInsets? {
        detectBandedInsets(bandCount: bands.count, aggressive: aggressive) { bands[$0] }
    }

    // Supply bands at one scale, top to bottom; rasterize one at a time.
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
            let width = band.width
            let height = band.height
            let gray = band.gray
            let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
            let (nextOffset, offsetOverflow) = rowOffset.addingReportingOverflow(height)
            guard width >= 8, height >= 1, !pixelOverflow, !offsetOverflow, gray.count >= pixelCount else { return nil }
            defer { rowOffset = nextOffset }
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
            let rows = (0..<height).first(where: rowHasContent).flatMap { first in
                (0..<height).reversed().first(where: rowHasContent).map { first...$0 }
            }
            guard rows != nil || hasDifferentPixel else { continue }
            let columns = (0..<width).first(where: columnHasContent).flatMap { first in
                (0..<width).reversed().first(where: columnHasContent).map { first...$0 }
            }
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

    private static func extent(
        of lines: ClosedRange<Int>, across count: Int, differs: (Int, Int) -> Bool
    ) -> ClosedRange<Int> {
        let hit = { (position: Int) in lines.contains { differs($0, position) } }
        guard let first = (0..<count).first(where: hit), let last = (0..<count).reversed().first(where: hit) else {
            return 0...(count - 1)
        }
        return first...last
    }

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
