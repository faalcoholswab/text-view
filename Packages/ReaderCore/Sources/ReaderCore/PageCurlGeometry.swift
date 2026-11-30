import Foundation

/// A page peeling away like paper, cut into vertical strips. The page wraps over a cylinder
/// whose axis runs top to bottom and moves from the lifted edge across the page: the part
/// behind the axis stays flat, the part past it rolls over the cylinder (`radius`) and, past
/// half a turn, lies flat on its back over the page, so the lifted edge travels twice as fast.
/// At progress 1 every strip has left the page area.
public struct PageCurlGeometry: Equatable, Sendable {
    /// One strip's placement: its anchored edge (`anchorX` of the strip, 0 left or 1 right)
    /// moves `offset` along x and `depth` toward the viewer, the strip turns `angle` radians
    /// about the vertical axis (its other edge toward the viewer for a positive angle when
    /// anchored on the left) and is scaled by `scale` along x so neighbors stay joined.
    public struct StripPose: Equatable, Sendable {
        public let offset: Double
        public let depth: Double
        public let angle: Double
        public let scale: Double

        /// Past a quarter turn the reader sees the strip's back.
        public var showsBack: Bool { abs(angle) > .pi / 2 }
    }

    public let width: Double
    public let stripCount: Int
    public let radius: Double
    /// True: the right edge lifts and the page peels toward the left; false: mirrored.
    public let liftsRightEdge: Bool

    public init(width: Double, stripCount: Int, liftsRightEdge: Bool, radius: Double? = nil) {
        self.width = max(1, width.isFinite ? width : 1)
        self.stripCount = max(1, stripCount)
        self.liftsRightEdge = liftsRightEdge
        self.radius = max(1, radius ?? max(24, self.width * 0.08))
    }

    /// Which edge of each strip is its anchor: the one nearer the edge that stays down.
    public var anchorX: Double { liftsRightEdge ? 0 : 1 }

    /// Strip `index`'s span at rest, left to right.
    public func strip(_ index: Int) -> ClosedRange<Double> {
        let step = width / Double(stripCount)
        return (Double(index) * step)...(Double(index + 1) * step)
    }

    /// Strip indices back to front: a strip nearer the lifted edge lies over the ones before it.
    public var drawingOrder: [Int] {
        liftsRightEdge ? Array(0..<stripCount) : Array((0..<stripCount).reversed())
    }

    /// The cylinder axis, measured from the lifted edge: 0 at the start, past the far edge by
    /// the radius at the end.
    func axis(at progress: Double) -> Double {
        min(max(progress, 0), 1) * (width + radius)
    }

    /// Where the point `distance` from the lifted edge lies, in the same measure, with its depth.
    func place(_ distance: Double, axis: Double) -> (along: Double, depth: Double) {
        // Rolled length past the axis, toward the lifted edge.
        let rolled = axis - distance
        if rolled <= 0 { return (distance, 0) }
        let half = Double.pi * radius
        if rolled <= half {
            let theta = rolled / radius
            return (axis - radius * sin(theta), radius * (1 - cos(theta)))
        }
        return (axis + (rolled - half), 2 * radius)
    }

    /// The strips' placements at `progress` (0 flat, 1 gone), indexed left to right.
    public func poses(progress: Double) -> [StripPose] {
        let axis = axis(at: progress)
        return (0..<stripCount).map { index in
            let span = strip(index)
            // Distances from the lifted edge: the anchor is the edge farther from it.
            let near = liftsRightEdge ? width - span.upperBound : span.lowerBound
            let far = liftsRightEdge ? width - span.lowerBound : span.upperBound
            let anchor = place(far, axis: axis)
            let other = place(near, axis: axis)
            // Measured from the anchor toward the strip's other edge, along the screen.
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

    /// How far from the lifted edge the page still reaches at `progress`: the revealed page
    /// beneath starts there. Equals the width once the page is gone.
    public func reach(progress: Double) -> Double {
        let axis = axis(at: progress)
        let rolled = min(axis, Double.pi * radius / 2)
        // The cylinder's crest, or the lifted edge before it rolls that far.
        return min(width, max(0, axis - radius * sin(rolled / radius)))
    }
}
