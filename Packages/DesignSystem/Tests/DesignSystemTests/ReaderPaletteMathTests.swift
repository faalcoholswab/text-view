import XCTest
@testable import DesignSystem

final class ReaderPaletteMathTests: XCTestCase {
    func testLuminanceAndContrastFollowWCAG() {
        XCTAssertEqual(ReaderPaletteMath.relativeLuminance(0x000000), 0, accuracy: 1e-9)
        XCTAssertEqual(ReaderPaletteMath.relativeLuminance(0xFFFFFF), 1, accuracy: 1e-9)
        XCTAssertEqual(ReaderPaletteMath.contrastRatio(0x000000, 0xFFFFFF), 21, accuracy: 1e-9)
        XCTAssertEqual(ReaderPaletteMath.contrastRatio(0xFFFFFF, 0x000000), 21, accuracy: 1e-9)
        XCTAssertEqual(ReaderPaletteMath.contrastRatio(0x777777, 0x777777), 1, accuracy: 1e-9)
        // #767676 on white is the well-known 4.54:1 AA boundary gray.
        XCTAssertEqual(ReaderPaletteMath.contrastRatio(0x767676, 0xFFFFFF), 4.54, accuracy: 0.01)
    }

    func testMixAndHexFormatting() {
        XCTAssertEqual(ReaderPaletteMath.mix(0x000000, 0xFFFFFF, fraction: 0), 0x000000)
        XCTAssertEqual(ReaderPaletteMath.mix(0x000000, 0xFFFFFF, fraction: 1), 0xFFFFFF)
        XCTAssertEqual(ReaderPaletteMath.mix(0x000000, 0xFFFFFF, fraction: 0.5), 0x808080)
        XCTAssertEqual(ReaderPaletteMath.mix(0x102030, 0x102030, fraction: 0.7), 0x102030)
        XCTAssertEqual(ReaderPaletteMath.mix(0x000000, 0xFF0000, fraction: .nan), 0x000000)
        XCTAssertEqual(ReaderPaletteMath.mix(0x000000, 0xFF0000, fraction: 3), 0xFF0000)
        XCTAssertEqual(ReaderPaletteMath.hexString(0x0A0B0C), "#0A0B0C")
        XCTAssertEqual(ReaderPaletteMath.hexString(0xFF123456), "#123456")
    }

    func testDerivedPaletteKeepsMutedTextLegibleAndDetectsDarkness() {
        let samples: [(background: UInt32, text: UInt32, dark: Bool)] = [
            (0xFBFAF7, 0x26221F, false),
            (0xFFFFFF, 0x000000, false),
            (0x000000, 0xFFFFFF, true),
            (0x1E3A2B, 0xE8F0E0, true),
            (0xF0E68C, 0x4B0082, false),
            (0x2B1B3D, 0xFFD27F, true),
        ]
        for sample in samples {
            let colors = ReaderPaletteMath.derive(background: sample.background, text: sample.text)
            let label = ReaderPaletteMath.hexString(sample.background)
            XCTAssertEqual(colors.isDark, sample.dark, label)
            XCTAssertEqual(colors.background, sample.background)
            XCTAssertEqual(colors.text, sample.text)
            for muted in [colors.secondary, colors.footerText, colors.accent] {
                XCTAssertGreaterThanOrEqual(ReaderPaletteMath.contrastRatio(muted, sample.background), 4.5, label)
            }
            // Muted text is actually quieter than the text unless it had to fall back to the text itself.
            XCTAssertLessThanOrEqual(
                ReaderPaletteMath.contrastRatio(colors.footerText, sample.background),
                ReaderPaletteMath.contrastRatio(colors.secondary, sample.background) + 1e-9, label
            )
            XCTAssertNotEqual(colors.highlight, colors.background, label)
            XCTAssertNotEqual(colors.chromeBorder, colors.background, label)
        }
        let black = ReaderPaletteMath.derive(background: 0x000000, text: 0xDDDDDD)
        XCTAssertFalse(black.usesChromeMaterial)
        XCTAssertEqual(black.chromeBackground, 0x000000)
        XCTAssertEqual(black.chromeSurfaceOpacity, 1)
        XCTAssertTrue(ReaderPaletteMath.derive(background: 0x202020, text: 0xDDDDDD).usesChromeMaterial)
    }

    func testLowContrastChoicesFallBackToTheTextColor() {
        // Text barely distinguishable from the background: muted colors cannot be quieter than the text.
        let colors = ReaderPaletteMath.derive(background: 0x808080, text: 0x8A8A8A)
        let textContrast = ReaderPaletteMath.contrastRatio(0x8A8A8A, 0x808080)
        XCTAssertLessThan(textContrast, 4.5)
        XCTAssertEqual(colors.secondary, 0x8A8A8A)
        XCTAssertEqual(colors.footerText, 0x8A8A8A)
        XCTAssertGreaterThanOrEqual(ReaderPaletteMath.contrastRatio(colors.accent, 0x808080), textContrast - 1e-9)
    }

    func testHighlightBlendsAccentIntoBackground() {
        XCTAssertEqual(ReaderPaletteMath.highlight(accent: 0xFFFFFF, background: 0x000000), 0x4D4D4D)
        let preset = ReaderPaletteMath.Colors(
            background: 0xFFFFFF, text: 0x000000, secondary: 0x525252, accent: 0x1D5B79,
            chromeBackground: 0xF7F7F7, chromeBorder: 0xD8D8D8, chromeControlBackground: 0xECECEC,
            footerText: 0x595959, isDark: false, usesChromeMaterial: true, chromeSurfaceOpacity: 0.94
        )
        XCTAssertEqual(preset.highlight, ReaderPaletteMath.highlight(accent: 0x1D5B79, background: 0xFFFFFF))
        XCTAssertEqual(ReaderPaletteMath.contrastRatio(preset.text, preset.background), 21, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(ReaderPaletteMath.contrastRatio(preset.secondary, preset.background), 4.5)
        XCTAssertGreaterThanOrEqual(ReaderPaletteMath.contrastRatio(preset.footerText, preset.background), 4.5)
        XCTAssertGreaterThanOrEqual(ReaderPaletteMath.contrastRatio(preset.accent, preset.background), 4.5)
        XCTAssertGreaterThanOrEqual(ReaderPaletteMath.contrastRatio(preset.text, preset.highlight), 4.5)
    }
}
