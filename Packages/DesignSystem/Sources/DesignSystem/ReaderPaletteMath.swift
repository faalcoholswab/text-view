import Foundation

// Colors are sRGB `0xRRGGBB`; higher bits are ignored.
public enum ReaderPaletteMath {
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

    // WCAG AA threshold for normal-sized text.
    public static let minimumTextContrast = 4.5
    static let lightAccent: UInt32 = 0x245D71
    static let darkAccent: UInt32 = 0x83C5D6

    public static func relativeLuminance(_ rgb: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((rgb >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    public static func contrastRatio(_ first: UInt32, _ second: UInt32) -> Double {
        let a = relativeLuminance(first), b = relativeLuminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    public struct TextContrast: Codable, Sendable, Hashable {
        public let ratio: Double
        public var meetsAA: Bool { ratio >= ReaderPaletteMath.minimumTextContrast }
    }

    public static func evaluateTextContrast(background: UInt32, text: UInt32) -> TextContrast {
        TextContrast(ratio: contrastRatio(text, background))
    }

    public static func mix(_ from: UInt32, _ to: UInt32, fraction: Double) -> UInt32 {
        let t = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        var result: UInt32 = 0
        for shift: UInt32 in [16, 8, 0] {
            let a = Double((from >> shift) & 0xFF), b = Double((to >> shift) & 0xFF)
            result |= UInt32((a + (b - a) * t).rounded()) << shift
        }
        return result
    }

    public static func hexString(_ rgb: UInt32) -> String {
        let digits = String(rgb & 0xFFFFFF, radix: 16, uppercase: true)
        return "#" + String(repeating: "0", count: 6 - digits.count) + digits
    }

    public static func highlight(accent: UInt32, background: UInt32) -> UInt32 {
        mix(background & 0xFFFFFF, accent & 0xFFFFFF, fraction: 0.3)
    }

    static func legibleMutedText(_ text: UInt32, on background: UInt32, fade: Double, minimum: Double) -> UInt32 {
        var fraction = fade
        while fraction > 0 {
            let candidate = mix(text, background, fraction: fraction)
            if contrastRatio(candidate, background) >= minimum { return candidate }
            fraction -= 0.025
        }
        return text
    }

    public static func derive(background rawBackground: UInt32, text rawText: UInt32) -> Colors {
        let background = rawBackground & 0xFFFFFF, text = rawText & 0xFFFFFF
        let backgroundLuminance = relativeLuminance(background)
        let isDark = backgroundLuminance < relativeLuminance(text)
        let targetContrast = min(minimumTextContrast, contrastRatio(text, background))
        let secondary = legibleMutedText(text, on: background, fade: 0.3, minimum: targetContrast)
        let footer = legibleMutedText(text, on: background, fade: 0.45, minimum: targetContrast)

        let baseAccent = isDark ? darkAccent : lightAccent
        var accent = baseAccent
        var pull = 0.0
        while contrastRatio(accent, background) < targetContrast, pull < 1 {
            pull += 0.1
            accent = mix(baseAccent, text, fraction: pull)
        }

        let nearBlack = backgroundLuminance < 0.005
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
