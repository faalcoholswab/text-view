import Foundation

public struct AIPoint: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = AIPoint(x: 0, y: 0)
}

public struct AISize: Hashable, Codable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public static let zero = AISize(width: 0, height: 0)

    public var area: Double { max(width, 0) * max(height, 0) }
    public var isEmpty: Bool { !(width > 0 && height > 0) }
}

// Top-left origin, unlike Vision's bottom-left normalized boxes.
public struct AIRect: Hashable, Codable, Sendable {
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

    public init(origin: AIPoint, size: AISize) {
        self.init(x: origin.x, y: origin.y, width: size.width, height: size.height)
    }

    public static let zero = AIRect(x: 0, y: 0, width: 0, height: 0)
    public static let unit = AIRect(x: 0, y: 0, width: 1, height: 1)

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var origin: AIPoint { AIPoint(x: x, y: y) }
    public var size: AISize { AISize(width: width, height: height) }
    public var center: AIPoint { AIPoint(x: midX, y: midY) }
    public var area: Double { isEmpty ? 0 : width * height }
    public var isEmpty: Bool { !(width > 0 && height > 0) }
    public var isFinite: Bool { x.isFinite && y.isFinite && width.isFinite && height.isFinite }

    public var standardized: AIRect {
        AIRect(x: min(x, x + width), y: min(y, y + height), width: abs(width), height: abs(height))
    }

    public func intersection(_ other: AIRect) -> AIRect? {
        let left = max(minX, other.minX)
        let top = max(minY, other.minY)
        let right = min(maxX, other.maxX)
        let bottom = min(maxY, other.maxY)
        guard right > left, bottom > top else { return nil }
        return AIRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    public func intersectionArea(_ other: AIRect) -> Double {
        intersection(other)?.area ?? 0
    }

    public func union(_ other: AIRect) -> AIRect {
        let left = min(minX, other.minX)
        let top = min(minY, other.minY)
        return AIRect(x: left, y: top, width: max(maxX, other.maxX) - left, height: max(maxY, other.maxY) - top)
    }

    public func iou(_ other: AIRect) -> Double {
        let shared = intersectionArea(other)
        guard shared > 0 else { return 0 }
        let total = area + other.area - shared
        return total > 0 ? shared / total : 0
    }

    public func containmentRatio(in other: AIRect) -> Double {
        let own = area
        guard own > 0 else { return 0 }
        return intersectionArea(other) / own
    }

    public func insetBy(dx: Double, dy: Double) -> AIRect {
        AIRect(x: x + dx, y: y + dy, width: width - 2 * dx, height: height - 2 * dy)
    }

    public func clampedToUnit() -> AIRect? {
        clamped(to: .unit)
    }

    public func clamped(to bounds: AIRect) -> AIRect? {
        guard isFinite else { return nil }
        return standardized.intersection(bounds)
    }

    // Both inputs use full-page coordinates, not viewport points.
    public func reframed(into frame: AIRect) -> AIRect? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        return AIRect(
            x: (x - frame.x) / frame.width, y: (y - frame.y) / frame.height,
            width: width / frame.width, height: height / frame.height
        )
    }

    public func denormalized(in frame: AIRect) -> AIRect {
        AIRect(
            x: frame.x + x * frame.width, y: frame.y + y * frame.height,
            width: width * frame.width, height: height * frame.height
        )
    }

    public static func aspectFit(_ content: AISize, in container: AIRect) -> AIRect {
        guard content.width > 0, content.height > 0, container.width > 0, container.height > 0 else { return container }
        let scale = min(container.width / content.width, container.height / content.height)
        let width = content.width * scale
        let height = content.height * scale
        return AIRect(
            x: container.x + (container.width - width) / 2, y: container.y + (container.height - height) / 2,
            width: width, height: height
        )
    }
}

public struct AIPixelRect: Hashable, Codable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Int { x }
    public var minY: Int { y }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var area: Int { max(width, 0) * max(height, 0) }

    public func scaled(by factor: Int) -> AIPixelRect {
        AIPixelRect(x: x * factor, y: y * factor, width: width * factor, height: height * factor)
    }
}
