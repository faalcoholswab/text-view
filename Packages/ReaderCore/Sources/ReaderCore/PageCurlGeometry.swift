import Foundation

public struct PageCurlGeometry: Equatable, Sendable {
    public struct StripPose: Equatable, Sendable {
        public let offset: Double
        public let depth: Double
        public let angle: Double
        public let scale: Double

        public var showsBack: Bool { abs(angle) > .pi / 2 }
    }

    public let width: Double
    public let stripCount: Int
    public let radius: Double
    public let liftsRightEdge: Bool

    public init(width: Double, stripCount: Int, liftsRightEdge: Bool, radius: Double? = nil) {
        self.width = max(1, width.isFinite ? width : 1)
        self.stripCount = max(1, stripCount)
        self.liftsRightEdge = liftsRightEdge
        self.radius = max(1, radius ?? max(24, self.width * 0.08))
    }

    public var anchorX: Double { liftsRightEdge ? 0 : 1 }

    public func strip(_ index: Int) -> ClosedRange<Double> {
        let step = width / Double(stripCount)
        return (Double(index) * step)...(Double(index + 1) * step)
    }

    public var drawingOrder: [Int] {
        liftsRightEdge ? Array(0..<stripCount) : Array((0..<stripCount).reversed())
    }

    func axis(at progress: Double) -> Double {
        min(max(progress, 0), 1) * (width + radius)
    }

    func place(_ distance: Double, axis: Double) -> (along: Double, depth: Double) {
        let rolled = axis - distance
        if rolled <= 0 { return (distance, 0) }
        let half = Double.pi * radius
        if rolled <= half {
            let theta = rolled / radius
            return (axis - radius * sin(theta), radius * (1 - cos(theta)))
        }
        return (axis + (rolled - half), 2 * radius)
    }

    public func poses(progress: Double) -> [StripPose] {
        let axis = axis(at: progress)
        return (0..<stripCount).map { index in
            let span = strip(index)
            let near = liftsRightEdge ? width - span.upperBound : span.lowerBound
            let far = liftsRightEdge ? width - span.lowerBound : span.upperBound
            let anchor = place(far, axis: axis)
            let other = place(near, axis: axis)
            let along = anchor.along - other.along
            let rise = other.depth - anchor.depth
            let length = (along * along + rise * rise).squareRoot()
            let angle = atan2(rise, along)
            let rest = liftsRightEdge ? span.lowerBound : span.upperBound
            let screen = liftsRightEdge ? width - anchor.along : anchor.along
            return StripPose(
                offset: screen - rest, depth: anchor.depth, angle: liftsRightEdge ? angle : -angle,
                scale: length / (span.upperBound - span.lowerBound)
            )
        }
    }

    public func reach(progress: Double) -> Double {
        let axis = axis(at: progress)
        let rolled = min(axis, Double.pi * radius / 2)
        return min(width, max(0, axis - radius * sin(rolled / radius)))
    }
}
