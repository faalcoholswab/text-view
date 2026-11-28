import Foundation

/// Platform-independent color math behind `ReaderPalette`; colors are `0xRRGGBB`.
public enum ReaderPaletteMath {
    /// The resolved colors of one palette.
    public struct Colors: Sendable, Equatable {
        public let background: UInt32
        public let text: UInt32
        public let secondary: UInt32
        public let accent: UInt32
        public let highlight: UInt32
        public let chromeBackground: UInt32
        public let chromeBorder: UInt32
        public let chromeControlBackground: UInt32
        public let footerText: UInt32
        public let isDark: Bool
        public let usesChromeMaterial: Bool
        public let chromeSurfaceOpacity: Double

        public init(
            background: UInt32, text: UInt32, secondary: UInt32, accent: UInt32, highlight: UInt32? = nil,
            chromeBackground: UInt32, chromeBorder: UInt32, chromeControlBackground: UInt32, footerText: UInt32,
            isDark: Bool, usesChromeMaterial: Bool, chromeSurfaceOpacity: Double
        ) {
            self.background = background & 0xFFFFFF
            self.text = text & 0xFFFFFF
            self.secondary = secondary & 0xFFFFFF
            self.accent = accent & 0xFFFFFF
            self.highlight = (highlight ?? ReaderPaletteMath.highlight(accent: accent, background: background)) & 0xFFFFFF
            self.chromeBackground = chromeBackground & 0xFFFFFF
            self.chromeBorder = chromeBorder & 0xFFFFFF
            self.chromeControlBackground = chromeControlBackground & 0xFFFFFF
            self.footerText = footerText & 0xFFFFFF
            self.isDark = isDark
            self.usesChromeMaterial = usesChromeMaterial
            self.chromeSurfaceOpacity = chromeSurfaceOpacity
        }
    }

    /// WCAG AA for body-size text.
    public static let minimumTextContrast = 4.5
    /// Accent the custom palette starts from on light and dark backgrounds (the light and dark presets' accents).
    static let lightAccent: UInt32 = 0x245D71
    static let darkAccent: UInt32 = 0x83C5D6

    /// WCAG 2 relative luminance, 0 (black) ... 1 (white).
    public static func relativeLuminance(_ rgb: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((rgb >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// WCAG 2 contrast ratio, 1 ... 21, symmetric in its arguments.
    public static func contrastRatio(_ first: UInt32, _ second: UInt32) -> Double {
        let a = relativeLuminance(first), b = relativeLuminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The result for a body-text contrast badge. Compare the unrounded ratio to the AA threshold.
    public struct TextContrast: Codable, Sendable, Hashable {
        public let ratio: Double
        public var meetsAA: Bool { ratio >= ReaderPaletteMath.minimumTextContrast }
    }

    /// Evaluate a text/background pair. For a custom theme, pass its `backgroundRGB` and `textRGB`.
    public static func evaluateTextContrast(background: UInt32, text: UInt32) -> TextContrast {
        TextContrast(ratio: contrastRatio(text, background))
    }

    /// `fraction` 0 gives `from`, 1 gives `to`, per channel in sRGB.
    public static func mix(_ from: UInt32, _ to: UInt32, fraction: Double) -> UInt32 {
        let t = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        var result: UInt32 = 0
        for shift: UInt32 in [16, 8, 0] {
            let a = Double((from >> shift) & 0xFF), b = Double((to >> shift) & 0xFF)
            result |= UInt32((a + (b - a) * t).rounded()) << shift
        }
        return result
    }

    /// Uppercase `#RRGGBB`.
    public static func hexString(_ rgb: UInt32) -> String {
        let digits = String(rgb & 0xFFFFFF, radix: 16, uppercase: true)
        return "#" + String(repeating: "0", count: 6 - digits.count) + digits
    }

    /// Selection, search, and read-aloud tint: the accent faded into the background.
    public static func highlight(accent: UInt32, background: UInt32) -> UInt32 {
        mix(background & 0xFFFFFF, accent & 0xFFFFFF, fraction: 0.3)
    }

    /// The most muted mix of `text` toward `background` (up to `fade`) that still reaches `minimum` contrast;
    /// `text` itself when even that is out of reach.
    static func legibleMutedText(_ text: UInt32, on background: UInt32, fade: Double, minimum: Double) -> UInt32 {
        var fraction = fade
        while fraction > 0 {
            let candidate = mix(text, background, fraction: fraction)
            if contrastRatio(candidate, background) >= minimum { return candidate }
            fraction -= 0.025
        }
        return text
    }

    /// Derives a complete palette from a background and a text color.
    public static func derive(background rawBackground: UInt32, text rawText: UInt32) -> Colors {
        let background = rawBackground & 0xFFFFFF, text = rawText & 0xFFFFFF
        let isDark = relativeLuminance(background) < relativeLuminance(text)
        // Keep the reader's own text as the floor: muted text never needs more contrast than the text itself.
        let textContrast = contrastRatio(text, background)
        let target = min(minimumTextContrast, textContrast)
        let secondary = legibleMutedText(text, on: background, fade: 0.3, minimum: target)
        let footer = legibleMutedText(text, on: background, fade: 0.45, minimum: target)

        var accent = isDark ? darkAccent : lightAccent
        var pull = 0.0
        while contrastRatio(accent, background) < target, pull < 1 {
            pull += 0.1
            accent = mix(isDark ? darkAccent : lightAccent, text, fraction: pull)
        }

        let nearBlack = relativeLuminance(background) < 0.005
        return Colors(
            background: background, text: text, secondary: secondary, accent: accent,
            chromeBackground: mix(background, text, fraction: nearBlack ? 0 : 0.04),
            chromeBorder: mix(background, text, fraction: 0.15),
            chromeControlBackground: mix(background, text, fraction: 0.08),
            footerText: footer, isDark: isDark,
            usesChromeMaterial: !nearBlack, chromeSurfaceOpacity: nearBlack ? 1.0 : 0.90
        )
    }
}
