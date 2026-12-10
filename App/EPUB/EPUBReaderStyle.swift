import ArchiveKit
import DesignSystem
import Foundation
import ReaderCore
import UIKit

extension EPUBPageProgressionDirection {
    func turnsPagesRightToLeft(verticalWriting: Bool) -> Bool {
        switch self {
        case .ltr: return false
        case .rtl: return true
        case .default: return verticalWriting
        }
    }
}

extension EPUBBookContent {
    var pageProgressionDirection: EPUBPageProgressionDirection {
        if case let .epub(package) = self { return package.pageProgressionDirection }
        return .default
    }
}

struct EPUBPageLayout: Equatable {
    let paged: Bool
    let verticalWriting: Bool
    let animated: Bool
    let smooth: Bool
    let reverseTapZones: Bool
    let tapLayout: ViewerSettings.ReaderBehavior.TapZoneLayout
    let horizontalMargin: Double
    let verticalMargin: Double
    let imageZoom: ViewerSettings.ReaderBehavior.ImageZoomTrigger
    let allowManualPageTurn: Bool
    let forcesRootBackground: Bool

    func pageRTL(_ progression: EPUBPageProgressionDirection) -> Bool {
        progression.turnsPagesRightToLeft(verticalWriting: verticalWriting)
    }

    func object(pageProgression: EPUBPageProgressionDirection) -> [String: Any] {
        let rtl = pageRTL(pageProgression)
        return [
            "paged": paged, "verticalWriting": verticalWriting, "pageRTL": rtl,
            "animated": animated, "smooth": smooth, "reversed": reverseTapZones != rtl,
            "tapLayout": tapLayout.rawValue,
            "side": horizontalMargin, "vertical": verticalMargin, "imageZoom": imageZoom.rawValue,
            "allowManualPageTurn": allowManualPageTurn, "rootBackground": forcesRootBackground
        ]
    }
}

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

struct EPUBReaderStyle: Equatable {
    let css: String
    let customFontFamily: String?
    let layout: EPUBPageLayout
    let colors: EPUBReaderColors
    let respectPublisherStyle: Bool
    let darkModeImageMode: ViewerSettings.EPUBDarkImageMode
    let footnotePopupEnabled: Bool
    let pinchFontSizeEnabled: Bool
    let hapticsEnabled: Bool

    func differsOnlyInColors(from other: EPUBReaderStyle) -> Bool {
        css == other.css && customFontFamily == other.customFontFamily && layout == other.layout
            && respectPublisherStyle == other.respectPublisherStyle && darkModeImageMode == other.darkModeImageMode
            && footnotePopupEnabled == other.footnotePopupEnabled
    }

    private struct Inputs: Equatable {
        let settings: ViewerSettings
        let textScale: Double
        let reduceMotion: Bool
        let reducedPower: Bool
        let importedFontID: UUID?
        let colors: EPUBReaderColors
        let respectPublisherStyle: Bool
        let darkModeImageMode: ViewerSettings.EPUBDarkImageMode
        let footnotePopupEnabled: Bool
    }

    @MainActor private static var last: (inputs: Inputs, style: EPUBReaderStyle)?

    @MainActor
    init(
        settings: ViewerSettings, textScale: Double, reduceMotion: Bool, respectPublisherStyle: Bool,
        darkModeImageMode: ViewerSettings.EPUBDarkImageMode, footnotePopupEnabled: Bool
    ) {
        let reducedPower = ReaderPowerPolicy.shared.reduced
        let imported = ReaderFont.importedRecord(for: settings.text.customFontName)
        let palette = settings.palette
        let inputs = Inputs(
            settings: settings, textScale: textScale, reduceMotion: reduceMotion, reducedPower: reducedPower,
            importedFontID: imported?.id, colors: EPUBReaderColors(palette),
            respectPublisherStyle: respectPublisherStyle, darkModeImageMode: darkModeImageMode,
            footnotePopupEnabled: footnotePopupEnabled
        )
        if let last = Self.last, last.inputs == inputs {
            self = last.style
            return
        }
        let text = settings.text
        let paged = settings.readingMode == .paged
        let verticalWriting = text.writingDirection.turnsPagesRightToLeft
        let publisherStyled = respectPublisherStyle && settings.epubRenderMode == .richWithImages
        layout = EPUBPageLayout(
            paged: paged, verticalWriting: verticalWriting,
            animated: settings.reader.pageTransition == .slide && !reduceMotion && !reducedPower,
            smooth: !reduceMotion, reverseTapZones: settings.reader.reverseTapZones,
            tapLayout: settings.reader.tapZoneLayout, horizontalMargin: text.horizontalMargin,
            verticalMargin: text.verticalMargin, imageZoom: settings.reader.imageZoomTrigger,
            allowManualPageTurn: settings.speech.allowManualPageTurn,
            forcesRootBackground: publisherStyled && palette.colors == ReaderPalette.sepia.colors
        )
        colors = inputs.colors
        self.respectPublisherStyle = respectPublisherStyle
        self.darkModeImageMode = darkModeImageMode
        self.footnotePopupEnabled = footnotePopupEnabled
        pinchFontSizeEnabled = settings.comfort.pinchFontSizeEnabled
        hapticsEnabled = settings.comfort.hapticsEnabled
        let size = Self.number(max(8, text.fontSize * (textScale.isFinite && textScale > 0 ? textScale : 1)))
        let writingMode = verticalWriting ? "vertical-rl" : "horizontal-tb"
        let mediaCSS = Self.mediaCSS(paged: paged, isDark: colors.dark, imageMode: darkModeImageMode)
        if publisherStyled {
            customFontFamily = nil
            css = Self.publisherCSS(size: size, writingMode: writingMode, mediaCSS: mediaCSS, isDark: colors.dark)
            Self.last = (inputs, self)
            return
        }
        let line = Self.number(text.lineHeightMultiple)
        let margin = Self.number(text.horizontalMargin)
        let vertical = Self.number(text.verticalMargin)
        let paragraph = Self.number(text.paragraphSpacing)
        let firstMargin = verticalWriting ? "margin-right" : "margin-top"
        let justified = text.alignment == .justified
            ? "body, body p { text-align: justify; } body.tv-text p { text-align: justify !important; }"
            : ""
        let indent = Self.em(text.firstLineIndent)
        let tracking = text.letterSpacing == 0 ? ""
            : "body, body * { letter-spacing: \(Self.em(text.letterSpacing)) !important; }"
        let wordGap = text.wordSpacing == 0 ? ""
            : "body, body * { word-spacing: \(Self.em(text.wordSpacing)) !important; }"
        let indented = text.firstLineIndent == 0 ? "" : "body p { text-indent: \(indent) !important; }"
        let weight = text.fontWeight == .regular ? ""
            : "body { font-weight: \(Self.cssWeight(text.fontWeight)) !important; } "
            + "body :is(p, div, span, font, a, em, i, cite, dfn, small, sub, sup, u, s, mark, q, abbr, time, "
            + "ruby, rb, rt, label, li, dd, dt, td, blockquote, figcaption, section, article, aside, header, "
            + "footer, main, nav) { font-weight: inherit !important; } "
            + "body :is(b, strong, h1, h2, h3, h4, h5, h6, th) { font-weight: bolder !important; }"
        let hyphens = text.hyphenation ? "body { hyphens: auto; -webkit-hyphens: auto; }" : ""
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
        \(mediaCSS)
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

    private static func publisherCSS(size: String, writingMode: String, mediaCSS: String, isDark: Bool) -> String {
        let theme = isDark ? """
        html, body { background-color: var(--tv-bg) !important; color: var(--tv-text) !important; }
        body *:not(a):not(code):not(pre):not(mark) { color: inherit !important; }
        body *:not(mark):not(img):not(svg) { background-color: transparent !important; }
        body :is(p, li, dd, dt, blockquote, pre, h1, h2, h3, h4, h5, h6, td, th, caption, figcaption), \
        body:has(> :is(p, li, blockquote, h1, h2, h3, h4, h5, h6)), \
        body :is(div, section, article, main):has(> :is(p, li, blockquote, h1, h2, h3, h4, h5, h6)) { \
        background-image: none !important; }
        body a:any-link, body a:any-link * { color: var(--tv-accent) !important; }
        body pre, body code { color: inherit !important; }
        """ : """
        :where(html) { background-color: var(--tv-bg); }
        :where(body) { color: var(--tv-text); }
        :where(body a:any-link) { color: var(--tv-accent); }
        """
        return """
        html { -webkit-text-size-adjust: 100%; font-size: \(size)px !important; touch-action: manipulation; }
        html, body { writing-mode: \(writingMode) !important; -webkit-writing-mode: \(writingMode) !important; }
        \(theme)
        ::selection { background-color: var(--tv-highlight); }
        \(mediaCSS)
        """
    }

    private static func mediaCSS(paged: Bool, isDark: Bool, imageMode: ViewerSettings.EPUBDarkImageMode) -> String {
        let svgPage = paged ? ":root:not(html) { height: 100vh !important; }" : ""
        return """
        :root:not(html) { width: 100vw !important; max-width: 100vw !important; height: auto !important; \
        background-color: var(--tv-bg) !important; cursor: zoom-in; }
        \(svgPage)
        img, svg, image, a { -webkit-touch-callout: none; }
        img, svg, image { -webkit-user-select: none; -webkit-user-drag: none; }
        :root:not(html) { -webkit-touch-callout: none; -webkit-user-select: none; }
        img { cursor: zoom-in; }
        \(darkImageCSS(isDark: isDark, mode: imageMode))
        """
    }

    private static func darkImageCSS(isDark: Bool, mode: ViewerSettings.EPUBDarkImageMode) -> String {
        guard isDark else { return "" }
        switch mode {
        case .original:
            return ""
        case .dimmed:
            return "img, svg:not(:root) { filter: brightness(0.78) contrast(1.04) !important; }"
        case .invertDiagrams:
            return """
            img, svg:not(:root):has(image) { filter: brightness(0.80) contrast(1.05) !important; }
            svg:not(:root):not(:has(image)), img:is(.diagram, .formula, .math, [role="math"], [epub\\:type~="math"]), \
            :is(.diagram, .formula, .math, math, [role="math"]) img { filter: invert(0.88) hue-rotate(180deg) !important; }
            """
        }
    }

    private static func number(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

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
