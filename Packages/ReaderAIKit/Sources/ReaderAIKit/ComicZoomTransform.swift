import Foundation

// SwiftUI must scale around `.topLeading` before applying the offset in viewport points.
public struct ComicZoomTransform: Hashable, Sendable {
    public var scale: Double
    public var translation: AIPoint

    public init(scale: Double, translation: AIPoint) {
        self.scale = scale
        self.translation = translation
    }

    public static let identity = ComicZoomTransform(scale: 1, translation: .zero)

    public func apply(_ point: AIPoint) -> AIPoint {
        AIPoint(x: point.x * scale + translation.x, y: point.y * scale + translation.y)
    }

    public func apply(_ rect: AIRect) -> AIRect {
        AIRect(origin: apply(rect.origin), size: AISize(width: rect.width * scale, height: rect.height * scale))
    }

    // `panel` is normalized to the unzoomed `imageFrame`, whose units are viewport points.
    public static func focusing(
        on panel: AIRect, imageFrame: AIRect, viewport: AISize, padding: Double = 12,
        maxScale: Double = 4, clampsToImage: Bool = true
    ) -> ComicZoomTransform {
        guard let normalized = panel.clampedToUnit(), !imageFrame.isEmpty, !viewport.isEmpty else { return .identity }
        let target = normalized.denormalized(in: imageFrame)
        let pad = max(0, min(padding, viewport.width / 4, viewport.height / 4))
        let available = AISize(width: viewport.width - 2 * pad, height: viewport.height - 2 * pad)
        let fit = min(available.width / target.width, available.height / target.height)
        let scale = min(max(fit, 1), max(maxScale, 1))
        var translation = AIPoint(
            x: viewport.width / 2 - target.midX * scale,
            y: viewport.height / 2 - target.midY * scale
        )
        if clampsToImage {
            translation.x = clamp(translation.x, imageMin: imageFrame.minX, imageMax: imageFrame.maxX, scale: scale, extent: viewport.width)
            translation.y = clamp(translation.y, imageMin: imageFrame.minY, imageMax: imageFrame.maxY, scale: scale, extent: viewport.height)
        }
        return ComicZoomTransform(scale: scale, translation: translation)
    }

    private static func clamp(_ value: Double, imageMin: Double, imageMax: Double, scale: Double, extent: Double) -> Double {
        let first = -imageMin * scale
        let second = extent - imageMax * scale
        return min(max(value, min(first, second)), max(first, second))
    }
}
