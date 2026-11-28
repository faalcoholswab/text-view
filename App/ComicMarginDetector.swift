import CoreGraphics
import Foundation
import ReaderCore

/// Finds a page's blank margins from a small grayscale copy; `ComicMarginCropMath` does the analysis.
enum ComicMarginDetector {
    /// Longest side of the analysed copy.
    static let analysisSide = 256

    /// Raw insets (not yet clamped), nil when the page cannot be analysed. Runs on the decode task,
    /// off the main actor, right after the page bitmap is decoded.
    static func insets(of image: CGImage, mode: ComicMarginCropMode) -> ComicCropInsets? {
        guard mode != .off, image.width > 0, image.height > 0 else { return nil }
        let aggressive = mode == .aggressive
        // A strip much taller than wide would keep too few columns in one small copy.
        // All four sides are detected; vertical reading keeps only left and right at display time.
        if image.height > image.width * tallStripRatio { return bandedInsets(ofStrip: image, aggressive: aggressive) }
        let scale = min(1, Double(analysisSide) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let pixels = grayscale(image, width: width, height: height) else { return nil }
        // Bitmap context memory starts with the top row of the drawn image.
        return ComicMarginCropMath.detectInsets(gray: pixels, width: width, height: height, aggressive: aggressive)
    }

    static let tallStripRatio = 2
    /// At most this many bands; the decoder's 8192 px side cap keeps a band near `analysisSide` tall.
    static let maxBands = 32

    /// Margins of a tall page, from bands up to `analysisSide` wide at one scale.
    private static func bandedInsets(ofStrip image: CGImage, aggressive: Bool) -> ComicCropInsets? {
        let scale = min(1, Double(analysisSide) / Double(image.width))
        let columns = max(1, Int((Double(image.width) * scale).rounded()))
        let bandCount = min(maxBands, max(1, Int((Double(image.height) * scale / Double(analysisSide)).rounded(.up))))
        let bandHeight = Int((Double(image.height) / Double(bandCount)).rounded(.up))
        let actualBandCount = (image.height - 1) / bandHeight + 1
        return ComicMarginCropMath.detectBandedInsets(bandCount: actualBandCount, aggressive: aggressive) { index in
            guard !Task.isCancelled else { return nil }
            let top = index * bandHeight
            let height = min(bandHeight, image.height - top)
            guard let slice = image.cropping(to: CGRect(x: 0, y: top, width: image.width, height: height)) else { return nil }
            let rows = max(1, Int((Double(height) * scale).rounded()))
            guard let pixels = grayscale(slice, width: columns, height: rows) else { return nil }
            return ComicGrayBand(gray: pixels, width: columns, height: rows)
        }
    }

    /// `image` drawn into an 8-bit grayscale buffer of the given size, top row first.
    private static func grayscale(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            // Transparent areas read as white paper rather than black.
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .medium
            context.draw(image, in: bounds)
            return true
        }
        return drawn ? pixels : nil
    }
}
