import DesignSystem
import Foundation
import ReaderCore
import UIKit

/// How the app script lays out and turns pages; passed to it as JSON.
struct EPUBPageLayout: Equatable {
    /// Discrete pages instead of continuous scrolling along the text's block axis.
    let paged: Bool
    let verticalWriting: Bool
    /// Page turns slide (eased) rather than jump.
    let animated: Bool
    /// Tap-zone scrolling in scroll mode eases unless Reduce Motion is on.
    let smooth: Bool
    /// Swaps the previous and next tap zones (left/right, or top/bottom).
    let reversed: Bool
    /// Which screen areas turn back and forward, as `ReaderTapZone.classify` reads them.
    let tapLayout: ViewerSettings.ReaderBehavior.TapZoneLayout
    let horizontalMargin: Double
    let verticalMargin: Double
    /// What opens a picture in the zoom view: `longPress`, `tap`, or `off`.
    let imageZoom: ViewerSettings.ReaderBehavior.ImageZoomTrigger
    let allowManualPageTurn: Bool

    var object: [String: Any] {
        [
            "paged": paged, "verticalWriting": verticalWriting,
            "animated": animated, "smooth": smooth, "reversed": reversed,
            "tapLayout": tapLayout.rawValue,
            "side": horizontalMargin, "vertical": verticalMargin, "imageZoom": imageZoom.rawValue,
            "allowManualPageTurn": allowManualPageTurn
        ]
    }
}

/// The theme's colors as CSS custom properties. They are applied apart from the layout CSS, so a
/// theme or custom-color change repaints the chapter without reloading or re-paginating it.
struct EPUBReaderColors: Equatable {
    let background: String
    let text: String
    let secondary: String
    let accent: String
    let highlight: String
    let dark: Bool

    init(_ palette: ReaderPalette) {
        background = palette.backgroundHex
        text = palette.textHex
        secondary = palette.secondaryHex
        accent = palette.accentHex
        highlight = palette.highlightHex
        dark = palette.isDark
    }

    var object: [String: Any] {
        [
            "background": background, "text": text, "secondary": secondary, "accent": accent,
            "highlight": highlight, "dark": dark
        ]
    }
}

/// App styling for EPUB/HTML documents, built from the shared text settings and theme.
struct EPUBReaderStyle: Equatable {
    /// Everything but the colors, which it reads from `colors`' custom properties.
    let css: String
    let customFontFamily: String?
    let layout: EPUBPageLayout
    let colors: EPUBReaderColors

    /// Whether `other` differs from this style in its colors alone.
    func differsOnlyInColors(from other: EPUBReaderStyle) -> Bool {
        css == other.css && customFontFamily == other.customFontFamily && layout == other.layout
    }

    private struct Inputs: Equatable {
        let settings: ViewerSettings
        let textScale: Double
        let reduceMotion: Bool
        let reducedPower: Bool
        let importedFontID: UUID?
        /// The colors shown, which change with the system appearance when the theme follows it.
        let colors: EPUBReaderColors
    }

    /// The viewer rebuilds its body on every position and page report; the style it passes along
    /// only changes with the settings, so the last one is reused instead of rebuilt each time.
    @MainActor private static var last: (inputs: Inputs, style: EPUBReaderStyle)?

    @MainActor
    init(settings: ViewerSettings, textScale: Double, reduceMotion: Bool) {
        let reducedPower = ReaderPowerPolicy.shared.reduced
        let imported = ReaderFont.importedRecord(for: settings.text.customFontName)
        let inputs = Inputs(
            settings: settings, textScale: textScale, reduceMotion: reduceMotion, reducedPower: reducedPower,
            importedFontID: imported?.id, colors: EPUBReaderColors(settings.palette)
        )
        if let last = Self.last, last.inputs == inputs {
            self = last.style
            return
        }
        let text = settings.text
        let paged = settings.readingMode == .paged
        let verticalWriting = text.writingDirection.turnsPagesRightToLeft
        layout = EPUBPageLayout(
            paged: paged, verticalWriting: verticalWriting,
            animated: settings.reader.pageTransition == .slide && !reduceMotion && !reducedPower,
            smooth: !reduceMotion, reversed: settings.reader.reverseTapZones != verticalWriting,
            tapLayout: settings.reader.tapZoneLayout, horizontalMargin: text.horizontalMargin,
            verticalMargin: text.verticalMargin, imageZoom: settings.reader.imageZoomTrigger,
            allowManualPageTurn: settings.speech.allowManualPageTurn
        )
        colors = inputs.colors
        let size = Self.number(max(8, text.fontSize * (textScale.isFinite && textScale > 0 ? textScale : 1)))
        let line = Self.number(text.lineHeightMultiple)
        let margin = Self.number(text.horizontalMargin)
        let vertical = Self.number(text.verticalMargin)
        let paragraph = Self.number(text.paragraphSpacing)
        let writingMode = verticalWriting ? "vertical-rl" : "horizontal-tb"
        let firstMargin = verticalWriting ? "margin-right" : "margin-top"
        let justified = text.alignment == .justified
            ? "body, body p { text-align: justify; } body.tv-text p { text-align: justify !important; }"
            : ""
        // At their defaults the book's own spacing, indents and weights stay; text-only pages
        // have none, so there these settings read exactly as in the text viewer.
        let indent = Self.em(text.firstLineIndent)
        let tracking = text.letterSpacing == 0 ? ""
            : "body, body * { letter-spacing: \(Self.em(text.letterSpacing)) !important; }"
        let wordGap = text.wordSpacing == 0 ? ""
            : "body, body * { word-spacing: \(Self.em(text.wordSpacing)) !important; }"
        let indented = text.firstLineIndent == 0 ? "" : "body p { text-indent: \(indent) !important; }"
        // Body text and its neutral wrappers take the weight, over the book's own declarations
        // (inline ones too); headings and strong emphasis stay bolder than the text around them.
        let weight = text.fontWeight == .regular ? ""
            : "body { font-weight: \(Self.cssWeight(text.fontWeight)) !important; } "
            + "body :is(p, div, span, font, a, em, i, cite, dfn, small, sub, sup, u, s, mark, q, abbr, time, "
            + "ruby, rb, rt, label, li, dd, dt, td, blockquote, figcaption, section, article, aside, header, "
            + "footer, main, nav) { font-weight: inherit !important; } "
            + "body :is(b, strong, h1, h2, h3, h4, h5, h6, th) { font-weight: bolder !important; }"
        // A standalone SVG chapter is one page: it fits the viewport instead of scrolling.
        let svgPage = paged ? ":root:not(html) { height: 100vh !important; }" : ""
        // WebKit hyphenates only text whose `lang` it has a dictionary for, so the document's own
        // language attribute stays in charge.
        let hyphens = text.hyphenation ? "body { hyphens: auto; -webkit-hyphens: auto; }" : ""
        // The app script defines these from `colors`, and redefines them alone on a theme change.
        let background = "var(--tv-bg)"
        let foreground = "var(--tv-text)"
        let secondary = "var(--tv-secondary)"
        let accent = "var(--tv-accent)"
        let selection = "var(--tv-highlight)"
        let fallback = Self.family(text.fontStyle)
        let fontFace: String
        if let imported, let face = text.customFontName, let url = EPUBUserFontURL.url(for: imported, face: face) {
            let faceIndex = imported.postScriptNames.firstIndex(of: face) ?? 0
            let alias = Self.cssFontName("tv-user-font-\(imported.id.uuidString)-\(faceIndex)")
            customFontFamily = alias + ", " + fallback
            // Use the existing bridge's targeted font-family override, which leaves book icons,
            // drawings, and code alone in rich mode and also handles the text-only document.
            fontFace = "@font-face { font-family: \(alias); src: url(\(Self.cssFontName(url.absoluteString))); font-display: swap; }"
        } else if let customFont = ReaderFont.resolve(text.customFontName) {
            let names = customFont.fontName == customFont.familyName
                ? [customFont.fontName]
                : [customFont.fontName, customFont.familyName]
            customFontFamily = names.map(Self.cssFontName).joined(separator: ", ") + ", " + fallback
            fontFace = ""
        } else {
            customFontFamily = nil
            fontFace = ""
        }
        // Active custom faces are applied inline to text by the client world, not to every descendant.
        let families = customFontFamily != nil ? "" : (text.fontStyle == .system
            ? "body.tv-text * { font-family: inherit !important; }"
            : "body *:not(pre):not(code):not(kbd):not(samp) { font-family: inherit !important; }")
        css = """
        \(fontFace)
        html { -webkit-text-size-adjust: 100% !important; font-size: \(size)px !important; background-color: \(background) !important; \
        touch-action: manipulation; }
        html, body { writing-mode: \(writingMode) !important; -webkit-writing-mode: \(writingMode) !important; text-orientation: mixed; }
        body { background-color: \(background) !important; color: \(foreground) !important; font-family: \(fallback) !important; \
        font-size: 1rem !important; line-height: \(line) !important; box-sizing: border-box !important; max-width: 760px !important; \
        margin: 0 auto !important; padding: \(vertical)px \(margin)px \(vertical)px !important; overflow-wrap: break-word; word-break: keep-all; }
        body * { color: inherit !important; background-color: transparent !important; line-height: inherit !important; }
        body > :first-child { \(firstMargin): 0 !important; }
        body a, body a * { color: \(accent) !important; }
        \(families)
        img, svg { max-width: 100% !important; height: auto !important; }
        :root:not(html) { width: 100vw !important; max-width: 100vw !important; height: auto !important; \
        background-color: \(background) !important; cursor: zoom-in; }
        \(svgPage)
        img, svg, image, a { -webkit-touch-callout: none; }
        img, svg, image { -webkit-user-select: none; -webkit-user-drag: none; }
        :root:not(html) { -webkit-touch-callout: none; -webkit-user-select: none; }
        img { cursor: zoom-in; }
        pre { white-space: pre-wrap !important; }
        table { max-width: 100% !important; }
        ::selection { background-color: \(selection); }
        body p { margin-block-end: \(paragraph)px !important; }
        \(indented)
        body.tv-text p { margin: 0 !important; margin-block-end: \(paragraph)px !important; text-indent: \(indent) !important; }
        body.tv-text .tv-empty { color: \(secondary) !important; text-align: center; margin-block-start: 3em !important; \
        text-indent: 0 !important; }
        \(tracking)
        \(wordGap)
        \(weight)
        \(justified)
        \(hyphens)
        """
        Self.last = (inputs, self)
    }

    private static func number(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// Three decimals: letter spacing spans only a quarter of an em.
    private static func em(_ value: Double) -> String {
        String(format: "%.3fem", value)
    }

    private static func cssWeight(_ weight: ViewerSettings.Text.FontWeight) -> Int {
        switch weight {
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semibold: return 600
        case .bold: return 700
        }
    }

    private static func family(_ style: ViewerSettings.Text.FontStyle) -> String {
        switch style {
        case .system: return "-apple-system, system-ui, sans-serif"
        case .serif: return "ui-serif, \"AppleMyungjo\", serif"
        case .rounded: return "ui-rounded, -apple-system, sans-serif"
        case .monospaced: return "ui-monospace, Menlo, monospace"
        }
    }

    private static func cssFontName(_ name: String) -> String {
        // Hex escapes keep font names literal in CSS; the bridge separately serializes CSS as JSON.
        let escaped = name.unicodeScalars.map { "\\\(String($0.value, radix: 16)) " }.joined()
        return "\"\(escaped)\""
    }
}
