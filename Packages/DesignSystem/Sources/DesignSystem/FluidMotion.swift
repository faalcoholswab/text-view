import Foundation

public enum FluidMotion {
    public static let normalDecelerationRate: Double = 0.998
    public static let fastDecelerationRate: Double = 0.99
    public static let rubberBandConstant: Double = 0.55

    public static func project(
        velocity: Double,
        decelerationRate: Double = FluidMotion.normalDecelerationRate
    ) -> Double {
        guard velocity.isFinite, decelerationRate > 0, decelerationRate < 1 else { return 0 }
        return (velocity / 1000) * decelerationRate / (1 - decelerationRate)
    }

    public static func rubberBand(
        offset: Double,
        dimension: Double,
        constant: Double = FluidMotion.rubberBandConstant
    ) -> Double {
        guard offset.isFinite, dimension.isFinite, dimension > 0,
              constant.isFinite, constant > 0 else { return 0 }

        let scaled = abs(offset) * constant
        let magnitude: Double
        if scaled <= dimension {
            magnitude = scaled / (1 + scaled / dimension)
        } else {
            let ratio = scaled.isInfinite ? (dimension / constant) / abs(offset) : dimension / scaled
            magnitude = dimension / (1 + ratio)
        }
        let bounded = min(magnitude, dimension.nextDown)
        return offset < 0 ? -bounded : bounded
    }

    public static func rubberBandClamp(
        _ value: Double,
        lower: Double,
        upper: Double,
        dimension: Double,
        constant: Double = FluidMotion.rubberBandConstant
    ) -> Double {
        let low = min(lower, upper)
        let high = max(lower, upper)
        guard value.isFinite else { return value == .infinity ? high : low }
        if value >= low, value <= high { return value }
        let edge = value < low ? low : high
        return edge + rubberBand(offset: value - edge, dimension: dimension, constant: constant)
    }

    public static func shouldCommitGesture(
        translation: Double,
        velocity: Double,
        threshold: Double,
        minimumTranslation: Double = 0,
        decelerationRate: Double = FluidMotion.fastDecelerationRate
    ) -> Bool {
        guard translation.isFinite, velocity.isFinite, decelerationRate.isFinite,
              threshold.isFinite, threshold > 0, minimumTranslation.isFinite, minimumTranslation >= 0,
              translation != 0, abs(translation) >= minimumTranslation else { return false }

        let projected = translation + project(velocity: velocity, decelerationRate: decelerationRate)
        return projected.sign == translation.sign && abs(projected) >= threshold
    }
}
