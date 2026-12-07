import Foundation

extension ViewerSettings {
    public struct Comfort: Codable, Sendable, Hashable {
        public static let warmthIntensityRange: ClosedRange<Double> = 0...0.6
        public static let extraDimOpacityRange: ClosedRange<Double> = 0...0.7

        public var warmthIntensity: Double {
            didSet { warmthIntensity = clampedFinite(warmthIntensity, to: Self.warmthIntensityRange) }
        }
        public var extraDimOpacity: Double {
            didSet { extraDimOpacity = clampedFinite(extraDimOpacity, to: Self.extraDimOpacityRange) }
        }
        public var edgeBrightnessSwipeEnabled: Bool
        public var pinchFontSizeEnabled: Bool
        public var hapticsEnabled: Bool
        public var doubleTapForPrevious: Bool
        public var showsCornerBookmark: Bool
        public var showsJumpReturn: Bool

        public init(
            warmthIntensity: Double = 0, extraDimOpacity: Double = 0,
            edgeBrightnessSwipeEnabled: Bool = true, pinchFontSizeEnabled: Bool = true,
            hapticsEnabled: Bool = true, doubleTapForPrevious: Bool = false,
            showsCornerBookmark: Bool = false, showsJumpReturn: Bool = true
        ) {
            self.warmthIntensity = clampedFinite(warmthIntensity, to: Self.warmthIntensityRange)
            self.extraDimOpacity = clampedFinite(extraDimOpacity, to: Self.extraDimOpacityRange)
            self.edgeBrightnessSwipeEnabled = edgeBrightnessSwipeEnabled
            self.pinchFontSizeEnabled = pinchFontSizeEnabled
            self.hapticsEnabled = hapticsEnabled
            self.doubleTapForPrevious = doubleTapForPrevious
            self.showsCornerBookmark = showsCornerBookmark
            self.showsJumpReturn = showsJumpReturn
        }

        private enum CodingKeys: String, CodingKey {
            case warmthIntensity, extraDimOpacity, edgeBrightnessSwipeEnabled, pinchFontSizeEnabled
            case hapticsEnabled, doubleTapForPrevious, showsCornerBookmark, showsJumpReturn
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                warmthIntensity: (try? values.decode(Double.self, forKey: .warmthIntensity)) ?? 0,
                extraDimOpacity: (try? values.decode(Double.self, forKey: .extraDimOpacity)) ?? 0,
                edgeBrightnessSwipeEnabled: (try? values.decode(Bool.self, forKey: .edgeBrightnessSwipeEnabled)) ?? true,
                pinchFontSizeEnabled: (try? values.decode(Bool.self, forKey: .pinchFontSizeEnabled)) ?? true,
                hapticsEnabled: (try? values.decode(Bool.self, forKey: .hapticsEnabled)) ?? true,
                doubleTapForPrevious: (try? values.decode(Bool.self, forKey: .doubleTapForPrevious)) ?? false,
                showsCornerBookmark: (try? values.decode(Bool.self, forKey: .showsCornerBookmark)) ?? false,
                showsJumpReturn: (try? values.decode(Bool.self, forKey: .showsJumpReturn)) ?? true
            )
        }
    }

    public enum EPUBDarkImageMode: String, Codable, CaseIterable, Sendable, Hashable {
        case original, dimmed, invertDiagrams
    }

    public struct EPUBPreferences: Codable, Sendable, Hashable {
        public var respectPublisherStyle: Bool
        public var darkModeImageMode: EPUBDarkImageMode
        public var footnotePopupEnabled: Bool

        public init(
            respectPublisherStyle: Bool = false, darkModeImageMode: EPUBDarkImageMode = .original,
            footnotePopupEnabled: Bool = true
        ) {
            self.respectPublisherStyle = respectPublisherStyle
            self.darkModeImageMode = darkModeImageMode
            self.footnotePopupEnabled = footnotePopupEnabled
        }

        private enum CodingKeys: String, CodingKey { case respectPublisherStyle, darkModeImageMode, footnotePopupEnabled }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                respectPublisherStyle: (try? values.decode(Bool.self, forKey: .respectPublisherStyle)) ?? false,
                darkModeImageMode: (try? values.decode(EPUBDarkImageMode.self, forKey: .darkModeImageMode)) ?? .original,
                footnotePopupEnabled: (try? values.decode(Bool.self, forKey: .footnotePopupEnabled)) ?? true
            )
        }
    }

    public enum BlankLineMode: String, Codable, CaseIterable, Sendable, Hashable {
        case original, collapseExcess, singleBetweenParagraphs, stripAll
    }

    public struct TextDisplayReplacementRule: Codable, Sendable, Hashable, Identifiable {
        public var id: UUID
        public var pattern: String
        public var replacement: String
        public var isRegex: Bool
        public var caseSensitive: Bool
        public var isEnabled: Bool

        public init(
            id: UUID = UUID(), pattern: String, replacement: String, isRegex: Bool = false,
            caseSensitive: Bool = true, isEnabled: Bool = true
        ) {
            self.id = id
            self.pattern = pattern
            self.replacement = replacement
            self.isRegex = isRegex
            self.caseSensitive = caseSensitive
            self.isEnabled = isEnabled
        }

        private enum CodingKeys: String, CodingKey { case id, pattern, replacement, isRegex, caseSensitive, isEnabled }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: (try? values.decode(UUID.self, forKey: .id)) ?? UUID(),
                pattern: (try? values.decode(String.self, forKey: .pattern)) ?? "",
                replacement: (try? values.decode(String.self, forKey: .replacement)) ?? "",
                isRegex: (try? values.decode(Bool.self, forKey: .isRegex)) ?? false,
                caseSensitive: (try? values.decode(Bool.self, forKey: .caseSensitive)) ?? true,
                isEnabled: (try? values.decode(Bool.self, forKey: .isEnabled)) ?? true
            )
        }
    }

    public struct TextCleanup: Codable, Sendable, Hashable {
        public static let maxReplacementRules = 64

        public var blankLineMode: BlankLineMode
        public var trimTrailingWhitespace: Bool
        public var spaceAroundDialogue: Bool
        public var highlightDialogue: Bool
        public var bionicReadingEnabled: Bool
        public var replacementRules: [TextDisplayReplacementRule] {
            didSet {
                if replacementRules.count > Self.maxReplacementRules {
                    replacementRules = Array(replacementRules.prefix(Self.maxReplacementRules))
                }
            }
        }

        public init(
            blankLineMode: BlankLineMode = .original, trimTrailingWhitespace: Bool = false,
            spaceAroundDialogue: Bool = false, highlightDialogue: Bool = false, bionicReadingEnabled: Bool = false,
            replacementRules: [TextDisplayReplacementRule] = []
        ) {
            self.blankLineMode = blankLineMode
            self.trimTrailingWhitespace = trimTrailingWhitespace
            self.spaceAroundDialogue = spaceAroundDialogue
            self.highlightDialogue = highlightDialogue
            self.bionicReadingEnabled = bionicReadingEnabled
            self.replacementRules = Array(replacementRules.prefix(Self.maxReplacementRules))
        }

        private enum CodingKeys: String, CodingKey {
            case blankLineMode, trimTrailingWhitespace, spaceAroundDialogue, highlightDialogue
            case bionicReadingEnabled, replacementRules
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                blankLineMode: (try? values.decode(BlankLineMode.self, forKey: .blankLineMode)) ?? .original,
                trimTrailingWhitespace: (try? values.decode(Bool.self, forKey: .trimTrailingWhitespace)) ?? false,
                spaceAroundDialogue: (try? values.decode(Bool.self, forKey: .spaceAroundDialogue)) ?? false,
                highlightDialogue: (try? values.decode(Bool.self, forKey: .highlightDialogue)) ?? false,
                bionicReadingEnabled: (try? values.decode(Bool.self, forKey: .bionicReadingEnabled)) ?? false,
                replacementRules: (try? values.decode([TextDisplayReplacementRule].self, forKey: .replacementRules)) ?? []
            )
        }
    }
}

public enum EdgeSwipeBrightnessMath {
    public static func adjustedBrightness(
        startBrightness: Double, startExtraDim: Double, verticalDelta: Double, containerHeight: Double
    ) -> (brightness: Double, extraDim: Double, displayPercent: Int) {
        var brightness = clampedFinite(startBrightness, to: 0...1)
        var extraDim = clampedFinite(startExtraDim, to: ViewerSettings.Comfort.extraDimOpacityRange)
        if verticalDelta.isFinite, containerHeight.isFinite, containerHeight > 0 {
            let delta = verticalDelta / containerHeight
            if delta < 0 {
                brightness = min(1, brightness + max(0, -delta - extraDim))
                extraDim = max(0, extraDim + delta)
            } else {
                extraDim = min(ViewerSettings.Comfort.extraDimOpacityRange.upperBound, extraDim + max(0, delta - brightness))
                brightness = max(0, brightness - delta)
            }
        }
        let level = extraDim > 0 ? -extraDim : brightness
        return (brightness, extraDim, Int((level * 100).rounded()))
    }

    public static let defaultEdgeFraction: Double = 0.14

    public static func isInLeftEdgeZone(x: Double, width: Double, edgeFraction: Double = defaultEdgeFraction) -> Bool {
        guard width.isFinite, width > 0, edgeFraction > 0, edgeFraction <= 1 else { return false }
        return x >= 0 && x <= width * edgeFraction
    }
}

public enum PinchFontSizeMath {
    public static func scaledFontSize(
        baseSize: Double, magnification: Double, range: ClosedRange<Double>, step: Double = 1
    ) -> Double {
        let base = baseSize.isFinite ? baseSize : range.lowerBound
        guard magnification.isFinite, magnification > 0 else { return clamped(base, to: range) }
        let scaled = base * magnification
        guard range.contains(scaled), step.isFinite, step > 0 else { return clamped(scaled, to: range) }
        let steps = scaled / step
        return steps.isFinite ? clamped(steps.rounded() * step, to: range) : scaled
    }
}

private func clampedFinite(_ value: Double, to range: ClosedRange<Double>) -> Double {
    value.isFinite ? clamped(value, to: range) : range.lowerBound
}

private func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
    min(max(value, range.lowerBound), range.upperBound)
}
