import CoreGraphics
import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ReaderQuickSettingsSheet: View {
    enum Mode: Equatable {
        case text, epub, pdf, comic

        var showsTypography: Bool { self == .text || self == .epub }
    }

    @Binding var settings: ViewerSettings
    let mode: Mode
    let onOpenAllSettings: () -> Void
    let onOpenReplacementRules: (() -> Void)?
    let onInteraction: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var brightness = 0.0
    @State private var screen: UIScreen?
    @State private var upgrade: ProFeature?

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
                HStack {
                    Text("빠른 설정")
                        .font(ReadingTypography.heading)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: ReadingSpacing.minTouchTarget, height: ReadingSpacing.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("닫기")
                    .keyboardShortcut(.cancelAction)
                }
                if !mode.showsTypography {
                    formatControls
                    Divider()
                }
                themeControls
                Divider()
                comfortControls
                if mode.showsTypography {
                    Divider()
                    typographyControls
                    Divider()
                    formatControls
                }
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
                Text(mode.showsTypography ? LocalizedStringKey("모든 설정 보기") : "전체 설정")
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
            ThemeSwatchPicker(
                settings: $settings, slot: settings.showsDarkChoice(systemIsDark: SystemAppearance.shared.isDark) ? .dark : .light,
                showsSavedPresets: true, inOpenReader: true, onInteraction: onInteraction
            ) { EmptyView() }
        }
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
            if mode.showsTypography {
                Toggle("읽기 가이드", isOn: tracking($settings.reader.readingGuideEnabled))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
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

    private var publisherControlsLineSpacing: Bool {
        mode == .epub && settings.epubRenderMode == .richWithImages && settings.epubPreferences.respectPublisherStyle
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
                .disabled(publisherControlsLineSpacing)
            if publisherControlsLineSpacing {
                Text("원본 서식이 줄 간격을 정해요.")
                    .font(.caption)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            presetPicker("좌우 여백", value: $settings.text.horizontalMargin, presetValue: \.margin)
        }
    }

    private func fontStep(_ label: String, accessibilityLabel: LocalizedStringKey, amount: Double) -> some View {
        let size = settings.text.fontSize
        let range = ViewerSettings.Text.fontSizeRange
        return Button {
            settings.text.stepFontSize(amount)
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
            case .pdf:
                formatPicker("보기 방식", selection: $settings.pdf.displayMode, name: \.localizedName)
                formatPicker("쪽 맞춤", selection: $settings.pdf.fitMode, name: \.localizedName)
            case .comic:
                formatPicker("넘기는 방향", selection: $settings.comic.readingDirection, name: \.localizedName)
                let pro = ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true)
                Picker(selection: pro.binding(tracking($settings.comic.spreadMode), .twoPageSpread) { $0 != .single }) {
                    ForEach(ComicSpreadMode.allCases, id: \.self) { spread in
                        Text(spread.localizedName).tag(spread)
                    }
                } label: {
                    ProLockedLabel("두 쪽 펼침", locked: pro.isLocked(.twoPageSpread))
                }
                .pickerStyle(.menu)
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .disabled(settings.comic.readingDirection == .vertical)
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

    private func formatPicker<Option: CaseIterable & Hashable>(
        _ title: LocalizedStringKey, selection: Binding<Option>, name: KeyPath<Option, String>
    ) -> some View {
        Picker(title, selection: tracking(selection)) {
            ForEach(Array(Option.allCases), id: \.self) { option in
                Text(option[keyPath: name]).tag(option)
            }
        }
        .pickerStyle(.menu)
        .frame(minHeight: ReadingSpacing.minTouchTarget)
    }

    private var darkImagePicker: some View {
        Picker("다크 이미지", selection: tracking($settings.epubPreferences.darkModeImageMode)) {
            ForEach(ViewerSettings.EPUBDarkImageMode.allCases, id: \.self) { imageMode in
                Text(imageMode.localizedName).tag(imageMode)
            }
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
