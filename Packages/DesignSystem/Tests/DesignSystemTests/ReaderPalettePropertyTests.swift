import DesignSystem
import Foundation
import XCTest

final class ReaderPalettePropertyTests: XCTestCase {
    func testGrayBackgroundsPreserveContrastAtToneAndAAEdges() {
        let tones = Array(stride(from: 0, through: 255, by: 4)) + [255]
        let grayLuminance = (0...255).map { luminance(UInt32($0) * 0x010101) }
        for background in grayLuminance.indices {
            let luma = grayLuminance[background]
            var samples = Set(tones)
            for text in [background - 1, background, background + 1, background - 10, background + 10] {
                if grayLuminance.indices.contains(text) { samples.insert(text) }
            }
            for text in 1..<grayLuminance.count {
                let previousMeetsAA = ratio(luma, grayLuminance[text - 1]) >= 4.5
                let meetsAA = ratio(luma, grayLuminance[text]) >= 4.5
                if previousMeetsAA != meetsAA { samples.formUnion([text - 1, text]) }
            }
            for text in samples.sorted() {
                if let failure = violation(background: UInt32(background) * 0x010101, text: UInt32(text) * 0x010101) {
                    return XCTFail("gray background=\(background) text=\(text): \(failure)")
                }
            }
        }
    }

    func testSeededColorPairsPreserveTheReadersContrastFloor() {
        let seed: UInt64 = 0xC010A
        var random = PalettePropertyRandom(state: seed)
        for trial in 0..<2_048 {
            let background = random.nextRGB()
            let text = random.nextRGB()
            if let failure = violation(background: background, text: text) {
                return XCTFail("seed=\(seed) trial=\(trial) background=\(background) text=\(text): \(failure)")
            }
        }
    }

    private func violation(background: UInt32, text: UInt32) -> String? {
        let palette = ReaderPaletteMath.derive(background: background, text: text)
        let luma = luminance(background), textLuma = luminance(text)
        let textRatio = ratio(luma, textLuma)
        let target = min(4.5, textRatio)
        let dark = luma < textLuma
        guard palette.background == background, palette.text == text, palette.isDark == dark else {
            return "palette changed the chosen colors or polarity"
        }
        guard min(ratio(luminance(palette.secondary), luma), ratio(luminance(palette.footerText), luma),
                  ratio(luminance(palette.accent), luma)) + 1e-12 >= target else {
            return "derived color fell below contrast floor \(target)"
        }
        let presetAccent: UInt32 = dark ? 0x83C5D6 : 0x245D71
        if ratio(luminance(presetAccent), luma) > target + 1e-12, palette.accent != presetAccent {
            return "moved an accent that already met contrast floor \(target)"
        }
        let badge = ReaderPaletteMath.evaluateTextContrast(background: background, text: text)
        guard abs(badge.ratio - textRatio) <= 1e-12, badge.meetsAA == (textRatio >= 4.5) else {
            return "contrast badge disagrees with the WCAG ratio \(textRatio)"
        }
        return nil
    }

    private func ratio(_ lhs: Double, _ rhs: Double) -> Double {
        (max(lhs, rhs) + 0.05) / (min(lhs, rhs) + 0.05)
    }

    private static let linearIntensity = (0...255).map { component -> Double in
        let value = Double(component) / 255
        return value < 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private func luminance(_ rgb: UInt32) -> Double {
        let table = Self.linearIntensity
        return table[Int(rgb >> 16)] * 0.2126 + table[Int(rgb >> 8 & 255)] * 0.7152 + table[Int(rgb & 255)] * 0.0722
    }
}

private struct PalettePropertyRandom {
    var state: UInt64

    mutating func nextRGB() -> UInt32 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return UInt32(state & 0xFF_FFFF)
    }
}
