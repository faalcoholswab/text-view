import CoreGraphics
import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ReaderQuickSettingsSheet: View {
    enum Mode { case text, epub }

    @Binding var settings: ViewerSettings
    let mode: Mode
    let onOpenAllSettings: () -> Void
    let onOpenReplacementRules: (() -> Void)?
    let onInteraction: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?
    @State private var brightness = 0.0
    @State private var screen: UIScreen?

    init(
        settings: Binding<ViewerSettings>, mode: Mode, onOpenAllSettings: @escaping () -> Void,
        onOpenReplacementRules: (() -> Void)? = nil, onInteraction: (() -> Void)? = nil
    ) {
        _settings = settings
        self.mode = mode
        self.onOpenAllSettings = onOpenAllSettings
        self.onOpenReplacementRules = onOpenReplacementRules
        self.onInteraction = onInteraction
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ReadingSpacing.gutter) {
                Text("빠른 설정")
                    .font(ReadingTypography.heading)
                    .accessibilityAddTraits(.isHeader)
                themeControls
                Divider()
                comfortControls
                Divider()
                typographyControls
                Divider()
                formatControls
            }
            .frame(maxWidth: 560)
            .padding(ReadingSpacing.gutter)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button {
                onInteraction?()
                onOpenAllSettings()
            } label: {
                Text("모든 설정 보기")
                    .frame(maxWidth: 560, minHeight: ReadingSpacing.minTouchTarget)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.compact)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .proUpgradeSheet($upgrade)
        .onAppear {
            screen = ReaderScreenBrightness.activeScreen
            if let screen { brightness = Double(screen.brightness) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { notification in
            if let screen, (notification.object as? UIScreen) === screen { brightness = Double(screen.brightness) }
        }
    }

    private var themeControls: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            heading("테마")
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: ReadingSpacing.compact) { themeSwatches }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: ReadingSpacing.compact)],
                          spacing: ReadingSpacing.compact) {
                    themeSwatches
                }
            }
        }
    }

    private var themeSwatches: some View {
        ForEach(ViewerSettings.Theme.allCases, id: \.self) { theme in
            themeSwatch(theme)
        }
    }

    private func themeSwatch(_ theme: ViewerSettings.Theme) -> some View {
        let systemIsDark = SystemAppearance.shared.isDark
        let darkSlot = settings.showsDarkChoice(systemIsDark: systemIsDark)
        let selected = theme == settings.displayedTheme(systemIsDark: systemIsDark)
        let palette = theme.palette(custom: settings.displayedCustomColors(systemIsDark: systemIsDark))
        let gate = ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true)
        let locked = theme == .custom && !selected && gate.isLocked(.customThemes)

        return Button {
            onInteraction?()
            guard !selected else { return }
            if locked {
                gate.present(.customThemes)
            } else if darkSlot {
                settings.darkTheme = theme
            } else {
                settings.theme = theme
            }
        } label: {
            VStack(spacing: ReadingSpacing.tight) {
                Image(systemName: selected ? "checkmark" : locked ? "lock" : "textformat")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selected ? palette.accent : palette.text)
                    .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                    .background(palette.background, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(selected ? palette.accent : palette.chromeBorder, lineWidth: selected ? 2 : 1)
                    }
                    .accessibilityHidden(true)
                Text(theme.koreanName)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.koreanName)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint(locked ? Text("Pro 기능") : Text(verbatim: ""))
    }

    private var comfortControls: some View {
        VStack(spacing: ReadingSpacing.compact) {
            metricSlider("화면 밝기", value: Binding(
                get: { brightness },
                set: { value in
                    guard let screen else { return }
                    brightness = value
                    screen.brightness = CGFloat(value)
                    onInteraction?()
                }
            ), range: 0...1)
            .disabled(screen == nil)
            metricSlider("화면 온기", value: tracking($settings.comfort.warmthIntensity),
                         range: ViewerSettings.Comfort.warmthIntensityRange)
            metricSlider("추가 어둡게", value: tracking($settings.comfort.extraDimOpacity),
                         range: ViewerSettings.Comfort.extraDimOpacityRange)
            Toggle("읽기 가이드", isOn: tracking($settings.reader.readingGuideEnabled))
                .frame(minHeight: ReadingSpacing.minTouchTarget)
        }
    }

    private func metricSlider(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(ReadingTypography.label)
                Spacer(minLength: ReadingSpacing.compact)
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            Slider(value: value, in: range) { Text(title) }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
        }
    }

    private var typographyControls: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.item) {
            heading("글자 크기")
            let size = settings.text.fontSize.formatted(.number.precision(.fractionLength(0...1)))
            HStack(spacing: ReadingSpacing.compact) {
                fontStep("A−", accessibilityLabel: "글자 크기 줄이기", amount: -1)
                Text("\(size) pt")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                fontStep("A+", accessibilityLabel: "글자 크기 늘리기", amount: 1)
            }
            presetPicker("줄 간격", value: $settings.text.lineHeightMultiple, presetValue: \.lineHeight)
            presetPicker("좌우 여백", value: $settings.text.horizontalMargin, presetValue: \.margin)
        }
    }

    private func fontStep(_ label: String, accessibilityLabel: LocalizedStringKey, amount: Double) -> some View {
        let size = settings.text.fontSize
        let range = ViewerSettings.Text.fontSizeRange
        return Button {
            settings.text.fontSize += amount
            onInteraction?()
        } label: {
            Text(verbatim: label)
                .font(.title3.weight(.semibold))
                .frame(minWidth: 64, minHeight: ReadingSpacing.minTouchTarget)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .accessibilityLabel(Text(accessibilityLabel))
        .disabled(amount < 0 ? size <= range.lowerBound : size >= range.upperBound)
    }

    private enum SpacingPreset: CaseIterable, Hashable {
        case narrow, normal, wide

        var title: LocalizedStringKey {
            switch self {
            case .narrow: "좁게"
            case .normal: "보통"
            case .wide: "넓게"
            }
        }

        var lineHeight: Double {
            switch self {
            case .narrow: 1.2
            case .normal: ViewerSettings.Text.defaultLineHeightMultiple
            case .wide: 1.8
            }
        }

        var margin: Double {
            switch self {
            case .narrow: 12
            case .normal: ViewerSettings.Text.defaultHorizontalMargin
            case .wide: 32
            }
        }
    }

    private func presetPicker(
        _ title: LocalizedStringKey, value: Binding<Double>, presetValue: KeyPath<SpacingPreset, Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text(title).font(ReadingTypography.label)
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: ReadingSpacing.compact))
                : AnyLayout(HStackLayout(spacing: ReadingSpacing.compact))
            layout {
                ForEach(SpacingPreset.allCases, id: \.self) { preset in
                    let option = preset[keyPath: presetValue]
                    let selected = value.wrappedValue == option
                    Button {
                        value.wrappedValue = option
                        onInteraction?()
                    } label: {
                        HStack(spacing: ReadingSpacing.tight) {
                            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                            Text(preset.title)
                        }
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                        .background(selected ? ReadingColor.accent.opacity(0.12) : ReadingColor.panel, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(title))
                    .accessibilityValue(Text(preset.title))
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
        }
    }

    @ViewBuilder private var formatControls: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            switch mode {
            case .epub:
                Toggle("원본 서식 유지", isOn: tracking($settings.epubPreferences.respectPublisherStyle))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                Toggle("각주 팝업", isOn: tracking($settings.epubPreferences.footnotePopupEnabled))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    if !dynamicTypeSize.isAccessibilitySize { Text("다크 이미지").font(ReadingTypography.label) }
                    if dynamicTypeSize.isAccessibilitySize {
                        darkImagePicker.pickerStyle(.menu)
                    } else {
                        darkImagePicker.pickerStyle(.segmented)
                    }
                }
            case .text:
                Toggle("빈 줄 정리", isOn: tracking(blankLineCleanup))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                Toggle("대사 강조", isOn: tracking($settings.textCleanup.highlightDialogue))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                Toggle("집중 읽기", isOn: tracking($settings.textCleanup.bionicReadingEnabled))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                if let onOpenReplacementRules {
                    Button {
                        onInteraction?()
                        onOpenReplacementRules()
                    } label: {
                        HStack {
                            Text("치환 규칙")
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var darkImagePicker: some View {
        Picker("다크 이미지", selection: tracking($settings.epubPreferences.darkModeImageMode)) {
            Text("원본").tag(ViewerSettings.EPUBDarkImageMode.original)
            Text("어둡게").tag(ViewerSettings.EPUBDarkImageMode.dimmed)
            Text("도표 반전").tag(ViewerSettings.EPUBDarkImageMode.invertDiagrams)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
    }

    private var blankLineCleanup: Binding<Bool> {
        Binding(
            get: { settings.textCleanup.blankLineMode != .original },
            set: { enabled in
                if !enabled {
                    settings.textCleanup.blankLineMode = .original
                } else if settings.textCleanup.blankLineMode == .original {
                    settings.textCleanup.blankLineMode = .collapseExcess
                }
            }
        )
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func tracking<Value>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: { value in
            binding.wrappedValue = value
            onInteraction?()
        })
    }
}
