public enum ComicImageCorrectionPreset: String, Codable, CaseIterable, Sendable, Hashable {
    case off, fadedPaper, blackAndWhiteManuscript

    public func effective(under power: ReaderPowerAssessment) -> Self {
        power.reduced ? .off : self
    }

    public var tone: Tone? {
        switch self {
        case .off: return nil
        case .fadedPaper: return Tone(blackPoint: 0.10, whitePoint: 0.79, grayscale: false)
        case .blackAndWhiteManuscript: return Tone(blackPoint: 0.22, whitePoint: 0.86, grayscale: true)
        }
    }

    public func render<Bitmap>(
        _ source: Bitmap, applying correction: (Bitmap, Tone) -> Bitmap?
    ) -> (display: Bitmap, separateOriginal: Bitmap?, isFallback: Bool) {
        guard let tone else { return (source, nil, false) }
        guard let display = correction(source, tone) else { return (source, nil, true) }
        return (display, source, false)
    }

    /// An affine RGB transform followed by clamping, in normalized sRGB.
    public struct Tone: Sendable {
        public let red: SIMD3<Double>
        public let green: SIMD3<Double>
        public let blue: SIMD3<Double>
        public let bias: Double

        fileprivate init(blackPoint: Double, whitePoint: Double, grayscale: Bool) {
            let gain = 1 / (whitePoint - blackPoint)
            let luma = SIMD3<Double>(0.2126, 0.7152, 0.0722) * gain
            red = grayscale ? luma : SIMD3(gain, 0, 0)
            green = grayscale ? luma : SIMD3(0, gain, 0)
            blue = grayscale ? luma : SIMD3(0, 0, gain)
            bias = -blackPoint * gain
        }

        public func correctedRGB(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
            func channel(_ weights: SIMD3<Double>) -> Double {
                let weighted = rgb * weights
                return min(1, max(0, weighted.x + weighted.y + weighted.z + bias))
            }
            return SIMD3(channel(red), channel(green), channel(blue))
        }
    }
}
