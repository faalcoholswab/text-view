#if canImport(SwiftUI)
import SwiftUI

public struct ReaderPalette: Sendable {
    public let background: Color
    public let text: Color
    public let secondary: Color
    public let accent: Color
    public let isDark: Bool
    /// Elevated translucent fill for floating top and bottom reader bars.
    public let chromeBackground: Color
    /// Hairline edge separating floating reader bars from reading content.
    public let chromeBorder: Color
    /// Subtle tonal fill for pressed HUD buttons and control surfaces.
    public let chromeControlBackground: Color
    /// Quiet, ≥4.5:1 legible text color for the unbacked bottom mini status footer.
    public let footerText: Color
    /// False for AMOLED so floating bars preserve true OLED black instead of lifting it with material.
    public let usesChromeMaterial: Bool
    /// Opacity of `chromeBackground` over material (or over artwork on AMOLED).
    public let chromeSurfaceOpacity: Double
    /// Selection, search, and read-aloud highlight tint derived from `accent`.
    public let highlight: Color
    /// `#RRGGBB` forms for CSS.
    public let backgroundHex: String
    public let textHex: String
    public let secondaryHex: String
    public let accentHex: String
    public let highlightHex: String
    /// The resolved `0xRRGGBB` values.
    public let colors: ReaderPaletteMath.Colors

    public init(_ colors: ReaderPaletteMath.Colors) {
        self.colors = colors
        background = Self.color(colors.background)
        text = Self.color(colors.text)
        secondary = Self.color(colors.secondary)
        accent = Self.color(colors.accent)
        highlight = Self.color(colors.highlight)
        isDark = colors.isDark
        chromeBackground = Self.color(colors.chromeBackground)
        chromeBorder = Self.color(colors.chromeBorder)
        chromeControlBackground = Self.color(colors.chromeControlBackground)
        footerText = Self.color(colors.footerText)
        usesChromeMaterial = colors.usesChromeMaterial
        chromeSurfaceOpacity = colors.chromeSurfaceOpacity
        backgroundHex = ReaderPaletteMath.hexString(colors.background)
        textHex = ReaderPaletteMath.hexString(colors.text)
        secondaryHex = ReaderPaletteMath.hexString(colors.secondary)
        accentHex = ReaderPaletteMath.hexString(colors.accent)
        highlightHex = ReaderPaletteMath.hexString(colors.highlight)
    }

    /// A palette for reader-chosen colors; muted text, accent, and chrome follow luminance and contrast.
    public static func custom(backgroundRGB: UInt32, textRGB: UInt32) -> ReaderPalette {
        ReaderPalette(ReaderPaletteMath.derive(background: backgroundRGB, text: textRGB))
    }

    public static let light = ReaderPalette(ReaderPaletteMath.Colors(
        background: 0xFFFFFF, text: 0x000000,
        secondary: 0x525252, accent: 0x1D5B79,
        chromeBackground: 0xF7F7F7, chromeBorder: 0xD8D8D8,
        chromeControlBackground: 0xECECEC, footerText: 0x595959,
        isDark: false, usesChromeMaterial: true, chromeSurfaceOpacity: 0.94
    ))
    public static let sepia = ReaderPalette(ReaderPaletteMath.Colors(
        background: 0xF3E5CC, text: 0x34261B,
        secondary: 0x614B38, accent: 0x7A4A28,
        chromeBackground: 0xECDCC0, chromeBorder: 0xCBB79A,
        chromeControlBackground: 0xE2CFAF, footerText: 0x705844,
        isDark: false, usesChromeMaterial: true, chromeSurfaceOpacity: 0.92
    ))
    public static let dark = ReaderPalette(ReaderPaletteMath.Colors(
        background: 0x181B20, text: 0xEEEAE3,
        secondary: 0xB7B1A7, accent: 0x83C5D6,
        chromeBackground: 0x1F232A, chromeBorder: 0x353B45,
        chromeControlBackground: 0x2B303A, footerText: 0x9C968C,
        isDark: true, usesChromeMaterial: true, chromeSurfaceOpacity: 0.90
    ))
    /// Pure black for OLED screens, with soft off-white text to avoid glare.
    public static let amoled = ReaderPalette(ReaderPaletteMath.Colors(
        background: 0x000000, text: 0xDDDDE2,
        secondary: 0x98989F, accent: 0x5AC8FA,
        chromeBackground: 0x000000, chromeBorder: 0x2C2C2E,
        chromeControlBackground: 0x161618, footerText: 0x88888F,
        isDark: true, usesChromeMaterial: false, chromeSurfaceOpacity: 1.0
    ))

    private static func color(_ rgb: UInt32) -> Color {
        Color(
            red: Double((rgb >> 16) & 0xff) / 255,
            green: Double((rgb >> 8) & 0xff) / 255,
            blue: Double(rgb & 0xff) / 255
        )
    }
}
#endif
