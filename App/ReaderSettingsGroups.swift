import DesignSystem
import ReaderCore
import SwiftUI

enum ReaderBookKind: CaseIterable {
    case text, ebook, comic, pdf

    init(_ format: BookFormat) {
        switch format {
        case .plainText: self = .text
        case .epub, .html, .markdown, .fb2, .docx, .mobi: self = .ebook
        case .comicArchive: self = .comic
        case .pdf: self = .pdf
        }
    }

    var usesTypography: Bool { self == .text || self == .ebook }

    var title: LocalizedStringKey {
        switch self {
        case .text: "텍스트 (TXT)"
        case .ebook: "전자책"
        case .comic: "만화"
        case .pdf: "PDF"
        }
    }

    var systemImage: String {
        switch self {
        case .text: "doc.plaintext"
        case .ebook: "book"
        case .comic: "book.pages"
        case .pdf: "doc.richtext"
        }
    }
}

/// `kind` is nil in the app settings, where the groups cover every kind of book.
@MainActor
struct ReaderSettingsGroupLinks<DocumentFields: View>: View {
    let store: ViewerSettingsStore
    let kind: ReaderBookKind?
    @ViewBuilder let documentFields: () -> DocumentFields

    private var usesTypography: Bool { kind?.usesTypography ?? true }

    var body: some View {
        let value = store.value
        link("화면", systemImage: "paintpalette", value: value.screenSummary) {
            ReaderScreenSettings(store: store, kind: kind)
        }
        if usesTypography {
            link("글자", systemImage: "textformat.size", value: value.text.typographySummary) {
                ReaderTypographySettings(store: store)
            }
        }
        link("넘김과 조작", systemImage: "hand.tap", value: value.controlSummary(usesTypography: usesTypography)) {
            ReaderControlSettings(store: store, kind: kind)
        }
        if let kind {
            link("이 책", systemImage: kind.systemImage, value: value.summary(of: kind)) {
                ReaderBookKindSettings(store: store, kind: kind, documentFields: documentFields)
            }
        } else {
            ForEach(ReaderBookKind.allCases, id: \.self) { kind in
                link(kind.title, systemImage: kind.systemImage, value: value.summary(of: kind)) {
                    ReaderBookKindSettings(store: store, kind: kind) { EmptyView() }
                }
            }
        }
    }

    private func link<Content: View>(
        _ title: LocalizedStringKey, systemImage: String, value: String, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        NavigationLink {
            SettingsFormPage(title: title, content: content)
        } label: {
            SettingsRowLabel(title, systemImage: systemImage, value: value)
        }
    }
}

@MainActor
struct SettingsFormPage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form { content() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct SettingsRowLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let value: String

    init(_ title: LocalizedStringKey, systemImage: String, value: String) {
        self.title = title
        self.systemImage = systemImage
        self.value = value
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(verbatim: value)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        } icon: {
            Image(systemName: systemImage)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
    }
}

@MainActor
private struct ReaderScreenSettings: View {
    let store: ViewerSettingsStore
    let kind: ReaderBookKind?

    var body: some View {
        let usesTypography = kind?.usesTypography ?? true
        if usesTypography {
            ReaderSettingsPreviewSection(store: store)
        }
        ReaderThemeSection(store: store, showsSavedPresets: usesTypography, showsPresetManagement: kind == nil)
        ReaderScreenToneSection(store: store)
        ReaderStatusFooterSection(store: store)
        ReaderReadingAidSection(store: store, includesReadingGuide: usesTypography)
    }
}

@MainActor
private struct ReaderTypographySettings: View {
    let store: ViewerSettingsStore

    var body: some View {
        ReaderSettingsPreviewSection(store: store)
        ReaderTypographyFields(store: store, part: .font)
        ReaderTypographyFields(store: store, part: .textLines)
        ReaderTypographyFields(store: store, part: .paragraphs)
        ReaderTypographyFields(store: store, part: .margins)
        TextWritingDirectionSection(store: store)
        ReaderTypographyFields(store: store, part: .advanced)
        ReaderTypographyFields(store: store, part: .reset)
    }
}

@MainActor
private struct ReaderControlSettings: View {
    let store: ViewerSettingsStore
    let kind: ReaderBookKind?

    var body: some View {
        let usesTypography = kind?.usesTypography ?? true
        if usesTypography {
            ReaderPageTurnSection(store: store)
        }
        ReaderTapZoneSection(store: store)
        ReaderGestureSection(store: store, kind: kind)
        ReaderMenuSection(store: store, showsQuickNavigation: usesTypography)
        if usesTypography || kind == .pdf {
            ReaderAutoScrollAppearanceSection(store: store)
        }
    }
}

@MainActor
private struct ReaderBookKindSettings<DocumentFields: View>: View {
    let store: ViewerSettingsStore
    let kind: ReaderBookKind
    @ViewBuilder let documentFields: () -> DocumentFields

    var body: some View {
        switch kind {
        case .text:
            if DocumentFields.self != EmptyView.self {
                Section {
                    documentFields()
                } header: {
                    Text("이 문서")
                } footer: {
                    Text("여기 설정은 지금 연 문서에만 적용돼요.")
                }
            }
            ReaderTextCleanupSection(store: store)
        case .ebook:
            EPUBRenderModeSection(store: store)
        case .comic:
            ComicLayoutSection(store: store)
            AIComicSettingsSection()
        case .pdf:
            PDFLayoutSection(store: store)
        }
    }
}

@MainActor
private struct ReaderScreenToneSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section("색감과 어둡기") {
            slider("색감 따뜻하게", value: $store.value.comfort.warmthIntensity,
                   range: ViewerSettings.Comfort.warmthIntensityRange)
            slider("더 어둡게", value: $store.value.comfort.extraDimOpacity,
                   range: ViewerSettings.Comfort.extraDimOpacityRange)
        }
    }

    private func slider(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            LabeledContent {
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            } label: {
                Text(title)
            }
            .accessibilityHidden(true)
            Slider(value: value, in: range) { Text(title) }
                .labelsHidden()
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(value.wrappedValue, format: .percent.precision(.fractionLength(0))))
        }
    }
}

@MainActor
private struct ReaderGestureSection: View {
    @Bindable var store: ViewerSettingsStore
    let kind: ReaderBookKind?

    private var scrollsEbook: Bool { kind == .ebook && store.value.readingMode != .paged }

    var body: some View {
        Section {
            Toggle("왼쪽 가장자리로 밝기 조절", isOn: $store.value.comfort.edgeBrightnessSwipeEnabled)
                .disabled(scrollsEbook)
            if kind?.usesTypography ?? true {
                Toggle("두 손가락으로 글자 크기 조절", isOn: $store.value.comfort.pinchFontSizeEnabled)
            }
            if kind == nil || kind == .text {
                Toggle("두 번 탭하여 이전 페이지", isOn: $store.value.comfort.doubleTapForPrevious)
            }
            Toggle("햅틱 피드백", isOn: $store.value.comfort.hapticsEnabled)
        } header: {
            Text("손동작")
        } footer: {
            if kind == nil {
                Text("두 번 탭하여 이전 페이지는 TXT에서만 쓰여요. 전자책에서 밝기 조절은 페이지 넘김 방식에서만 쓰여요.")
            } else if scrollsEbook {
                Text("밝기 조절은 페이지 넘김 방식에서만 쓰여요.")
            } else if kind == .comic {
                Text("두 손가락으로 벌려 확대하고, 두 번 탭하면 확대·원래 크기를 바꿀 수 있어요. 확대한 쪽은 끌어서 움직이고, 가장자리에서 더 끌면 다음 쪽으로 넘어가요.")
            }
        }
    }
}

@MainActor
private extension ViewerSettings {
    var screenSummary: String {
        let slot: ReaderThemeSlot = showsDarkChoice(systemIsDark: SystemAppearance.shared.isDark) ? .dark : .light
        let theme = userPresets.first { $0.applies(to: slot, in: self) && $0.matches(self) }?.name
            ?? self[keyPath: slot.theme].localizedName
        return [
            theme,
            reader.showStatusFooter && reader.hasStatusContent ? String(localized: "상태 표시") : nil,
            reader.readingGuideEnabled ? String(localized: "읽기 가이드") : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    func controlSummary(usesTypography: Bool) -> String {
        guard usesTypography else { return reader.tapZoneLayout.localizedName }
        let mode = readingMode == .paged ? String(localized: "페이지 넘김") : String(localized: "세로 스크롤")
        return "\(mode) · \(reader.pageTransition.localizedName) · \(reader.tapZoneLayout.localizedName)"
    }

    func summary(of kind: ReaderBookKind) -> String {
        switch kind {
        case .text: String(localized: "줄바꿈 정리: \(text.lineBreakMode.localizedName)")
        case .ebook: epubRenderMode.localizedName
        case .comic: "\(comic.readingDirection.localizedName) · \(comic.fitMode.localizedName)"
        case .pdf: "\(pdf.displayMode.localizedName) · \(pdf.fitMode.localizedName)"
        }
    }
}

private extension ViewerSettings.Text {
    var typographySummary: String {
        let size = fontSize.formatted(.number.precision(.fractionLength(0...1)))
        let lineHeight = lineHeightMultiple.formatted(.number.precision(.fractionLength(1)))
        let margin = horizontalMargin.formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "\(size)pt · 줄 \(lineHeight)배 · 여백 \(margin)pt · \(alignment.localizedName)")
    }
}
