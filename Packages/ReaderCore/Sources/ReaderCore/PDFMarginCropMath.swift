import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum PDFMarginCropMath {
    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    public struct Page: Sendable {
        fileprivate let box: CGRect
        fileprivate let rotation: Int
        fileprivate let content: CGRect

        public init(box: CGRect, rotation: Int, rasterInk: CGRect, protectedBounds: CGRect = .null) {
            self.box = box
            self.rotation = rotation % 360
            guard PDFMarginCropMath.isUsableBox(box), self.rotation.isMultiple(of: 90),
                  rasterInk.isNull || PDFMarginCropMath.isFinite(rasterInk),
                  protectedBounds.isNull || PDFMarginCropMath.isFinite(protectedBounds) else {
                content = PDFMarginCropMath.unit
                return
            }
            let protected = protectedBounds.intersection(box)
            let normalized = protected.isEmpty ? .null : CGRect(
                x: (protected.minX - box.minX) / box.width, y: (protected.minY - box.minY) / box.height,
                width: protected.width / box.width, height: protected.height / box.height
            )
            content = PDFMarginCropMath.rotate(rasterInk.union(normalized).intersection(PDFMarginCropMath.unit), degrees: self.rotation)
        }
    }

    public struct Crop: Sendable, Equatable {
        public let original: CGRect
        public let bounds: CGRect
    }

    public struct MeasurementSource<Identity: Equatable & Sendable>: Sendable {
        private let identity: Identity?
        private let scan: Measurements

        public init(beforeOpen: Identity?, afterOpen: Identity?, pageCount: Int) {
            identity = beforeOpen == afterOpen ? beforeOpen : nil
            scan = Measurements(pageCount: pageCount)
        }

        public func measurements(for current: Identity?, pageCount: Int) -> Measurements? {
            guard let identity, identity == current, scan.pageCount == pageCount else { return nil }
            return scan
        }
    }

    /// Geometry only. Overlapping mode requests may finish the same scan, including unmeasurable pages.
    public final class Measurements: @unchecked Sendable {
        public let pageCount: Int
        private let lock = NSLock()
        private var pages: [Page?] = []

        public init(pageCount: Int) {
            self.pageCount = pageCount
        }

        public func advance(measuring: (Int) throws -> Page?) rethrows -> [Page?]? {
            try lock.withLock {
                if pages.count < pageCount {
                    let page = try measuring(pages.count)
                    pages.append(page)
                }
                return pages.count == pageCount ? pages : nil
            }
        }
    }

    public static func isUsableBox(_ box: CGRect) -> Bool {
        isFinite(box) && box.maxX > box.origin.x && box.maxY > box.origin.y
    }

    private static func isFinite(_ rect: CGRect) -> Bool {
        !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && (rect.origin.x + rect.size.width).isFinite && (rect.origin.y + rect.size.height).isFinite
    }

    /// Bitmap rows run top-down; PDF page coordinates start at the bottom left.
    public static func inkBounds(inRGBX pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int) -> CGRect {
        var minX = width
        var minRow = height
        var maxX = -1
        var maxRow = -1
        for row in 0..<height {
            for x in 0..<width {
                let index = (row * width + x) * 4
                if min(pixels[index], pixels[index + 1], pixels[index + 2]) != 255 {
                    minX = min(minX, x)
                    minRow = min(minRow, row)
                    maxX = max(maxX, x)
                    maxRow = max(maxRow, row)
                }
            }
        }
        guard maxX >= 0 else { return .null }
        // Keep two proxy pixels for antialiasing and rasterization rounding.
        let left = max(0, minX - 2)
        let right = min(width, maxX + 3)
        let top = max(0, minRow - 2)
        let bottom = min(height, maxRow + 3)
        return CGRect(
            x: CGFloat(left) / CGFloat(width), y: CGFloat(height - bottom) / CGFloat(height),
            width: CGFloat(right - left) / CGFloat(width), height: CGFloat(bottom - top) / CGFloat(height)
        )
    }

    /// A nil page is unmeasurable and prevents its group from hiding any margins. A measured
    /// blank page uses its group's crop, if any, without constraining pages that contain ink.
    public static func crops(for mode: ViewerSettings.PDF.MarginCropMode, pages: [Page?]) -> [Int: Crop] {
        guard mode != .off else { return [:] }
        let separatesParity = mode == .oddEven
        var shared = [CGRect.null, CGRect.null]
        if mode != .perPage {
            for (index, page) in pages.enumerated() {
                let group = separatesParity ? index % 2 : 0
                shared[group] = shared[group].union(page?.content ?? unit)
            }
        }
        var crops: [Int: Crop] = [:]
        var invalidGroups = Set<Int>()
        for (index, page) in pages.enumerated() {
            guard let page else { continue }
            let group = separatesParity ? index % 2 : 0
            let displayed = (mode == .perPage ? page.content : shared[group]).intersection(unit)
            guard !displayed.isEmpty, displayed != unit else { continue }
            let rect = rotate(displayed, degrees: -page.rotation)
            let bounds = CGRect(
                x: page.box.minX + rect.minX * page.box.width, y: page.box.minY + rect.minY * page.box.height,
                width: rect.width * page.box.width, height: rect.height * page.box.height
            ).intersection(page.box)
            guard isUsableBox(bounds), bounds != page.box else {
                if mode != .perPage { invalidGroups.insert(group) }
                continue
            }
            crops[index] = Crop(original: page.box, bounds: bounds)
        }
        guard !invalidGroups.isEmpty else { return crops }
        return crops.filter { !invalidGroups.contains(separatesParity ? $0.key % 2 : 0) }
    }

    private static func rotate(_ rect: CGRect, degrees: Int) -> CGRect {
        guard !rect.isEmpty else { return .null }
        switch degrees % 360 {
        case 90, -270:
            return CGRect(x: rect.minY, y: 1 - rect.maxX, width: rect.height, height: rect.width)
        case 180, -180:
            return CGRect(x: 1 - rect.maxX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
        case 270, -90:
            return CGRect(x: 1 - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        default:
            return rect
        }
    }
}
