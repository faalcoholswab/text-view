import DesignSystem
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

extension BookFormat {
    var usesTextTypography: Bool {
        switch self {
        case .plainText, .epub, .html, .markdown, .fb2, .docx, .mobi: return true
        case .pdf, .comicArchive: return false
        }
    }
}

@MainActor
struct ViewerSettingsFields<DocumentFields: View>: View {
    @Bindable var store: ViewerSettingsStore
    let showsReadingMode: Bool
    let format: BookFormat
    private let documentFields: DocumentFields
    private let hasDocumentFields: Bool
    @State private var showsReplacementRules = false

    init(
        store: ViewerSettingsStore, showsReadingMode: Bool = true, format: BookFormat = .plainText,
        @ViewBuilder documentFields: () -> DocumentFields
    ) {
        self.init(
            store: store, showsReadingMode: showsReadingMode, format: format,
            documentFields: documentFields(), hasDocumentFields: true
        )
    }

    private init(
        store: ViewerSettingsStore, showsReadingMode: Bool, format: BookFormat,
        documentFields: DocumentFields, hasDocumentFields: Bool
    ) {
        _store = Bindable(store)
        self.showsReadingMode = showsReadingMode
        self.format = format
        self.documentFields = documentFields
        self.hasDocumentFields = hasDocumentFields
    }

    private var isTextual: Bool { format.usesTextTypography }
    private var usesEPUBReader: Bool { isTextual && format != .plainText }

    var body: some View {
        ReaderSettingsScopeSection(store: store)
        ReaderThemeSection(store: store, showsSavedPresets: isTextual)
        if isTextual {
            ReaderTypographyFields(store: store, part: .quickSize)
            ReaderTypographyFields(store: store, part: .margins)
            ReaderSettingsPreviewSection(store: store)
        }
        if isTextual && showsReadingMode {
            ReaderPageTurnSection(store: store)
        }
        if isTextual {
            TextWritingDirectionSection(store: store)
        }
        formatLayout
        ReaderOverlaySettingsSection(store: store)
        comfort
        if isTextual || format == .pdf {
            ReaderAutoScrollAppearanceSection(store: store)
        }
        if format == .plainText {
            textCleanup
        }
        if isTextual {
            ReaderTypographyFields(store: store, part: .advanced, includesTXTChapterRules: format == .plainText)
        }
    }

    private var comfort: some View {
        Section("읽기 편의") {
            comfortSlider("따뜻한 색감", value: $store.value.comfort.warmthIntensity,
                          range: ViewerSettings.Comfort.warmthIntensityRange)
            comfortSlider("야간 어둡게", value: $store.value.comfort.extraDimOpacity,
                          range: ViewerSettings.Comfort.extraDimOpacityRange)
            Toggle("왼쪽 가장자리로 밝기 조절", isOn: $store.value.comfort.edgeBrightnessSwipeEnabled)
                .disabled(usesEPUBReader && store.value.readingMode != .paged)
            if usesEPUBReader && store.value.readingMode != .paged {
                Text("페이지 넘김 모드에서만 사용할 수 있어요.")
                    .font(.caption)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isTextual {
                Toggle("두 손가락으로 글자 크기 조절", isOn: $store.value.comfort.pinchFontSizeEnabled)
            }
            if format == .plainText {
                Toggle("두 번 탭하여 이전 페이지", isOn: $store.value.comfort.doubleTapForPrevious)
            }
            Toggle("햅틱 피드백", isOn: $store.value.comfort.hapticsEnabled)
        }
    }

    private func comfortSlider(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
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

    private var textCleanup: some View {
        Section("텍스트 정리") {
            Picker("빈 줄 정리", selection: $store.value.textCleanup.blankLineMode) {
                Text("원본").tag(ViewerSettings.BlankLineMode.original)
                Text("연속 빈 줄 줄이기").tag(ViewerSettings.BlankLineMode.collapseExcess)
                Text("문단 사이 빈 줄 하나").tag(ViewerSettings.BlankLineMode.singleBetweenParagraphs)
                Text("빈 줄 모두 제거").tag(ViewerSettings.BlankLineMode.stripAll)
            }
            Toggle("줄 끝 공백 제거", isOn: $store.value.textCleanup.trimTrailingWhitespace)
            Toggle("대화문 앞뒤에 빈 줄", isOn: $store.value.textCleanup.spaceAroundDialogue)
            Toggle("대사 강조", isOn: $store.value.textCleanup.highlightDialogue)
            Toggle("집중 읽기", isOn: $store.value.textCleanup.bionicReadingEnabled)
            Button {
                showsReplacementRules = true
            } label: {
                Label("치환 규칙", systemImage: "text.badge.checkmark")
            }
            .badge(store.value.textCleanup.replacementRules.filter(\.isEnabled).count)
            .sheet(isPresented: $showsReplacementRules) {
                TextReplacementRulesSheet(rules: $store.value.textCleanup.replacementRules)
            }
        }
    }

    @ViewBuilder
    private var formatLayout: some View {
        switch format {
        case .epub, .html, .markdown, .fb2, .docx, .mobi:
            EPUBRenderModeSection(store: store, showsImageZoom: false)
        case .plainText:
            if hasDocumentFields {
                Section {
                    documentFields
                } header: {
                    Text("이 문서")
                } footer: {
                    Text("여기 설정은 지금 연 문서에만 적용돼요.")
                }
            }
        case .comicArchive:
            ComicLayoutSection(store: store)
        case .pdf:
            PDFLayoutSection(store: store)
        }
    }
}

extension ViewerSettingsFields where DocumentFields == EmptyView {
    init(store: ViewerSettingsStore, showsReadingMode: Bool = true, format: BookFormat = .plainText) {
        self.init(
            store: store, showsReadingMode: showsReadingMode, format: format,
            documentFields: EmptyView(), hasDocumentFields: false
        )
    }
}

@MainActor
struct ReaderSettingsPreviewSection: View {
    let store: ViewerSettingsStore

    var body: some View {
        let value = store.value
        Section("미리보기") {
            ReaderTypographyPreview(text: value.text, theme: value.shownTheme, palette: value.palette)
                .listRowInsets(EdgeInsets())
        }
    }
}

@MainActor
struct ReaderThemeSection: View {
    @Bindable var store: ViewerSettingsStore
    var showsSavedPresets = false
    var showsPresetManagement = false
    @State private var systemSlot = ReaderThemeSlot.light
    @State private var namingPreset = false
    @State private var draftPresetName = ""

    var body: some View {
        let current = store.value
        let followsSystem = current.themePolicy == .followSystem
        let slot = followsSystem ? systemSlot : .light
        Section {
            Toggle("시스템 화면 모드 따라가기", isOn: Binding(
                get: { store.value.themePolicy == .followSystem },
                set: { store.value.themePolicy = $0 ? .followSystem : .fixed }
            ))
            if followsSystem {
                Picker("화면 모드", selection: $systemSlot) {
                    Text("밝은 모드").tag(ReaderThemeSlot.light)
                    Text("다크 모드").tag(ReaderThemeSlot.dark)
                }
            }
            ThemeSwatchPicker(settings: $store.value, slot: slot, showsSavedPresets: showsSavedPresets) {
                if showsPresetManagement { savePresetButton(slot: slot) }
            }
            if current[keyPath: slot.theme] == .custom {
                customColorsLink("직접 지정 색 편집", slot: slot, colors: current[keyPath: slot.colors])
            }
            if showsPresetManagement && !current.userPresets.isEmpty {
                NavigationLink {
                    ReadingPresetManager(store: store)
                } label: {
                    LabeledContent("내 프리셋 관리", value: String(localized: "\(current.userPresets.count)개"))
                }
            }
        } header: {
            Text("테마")
        } footer: {
            if followsSystem {
                Text("기기가 다크 모드로 바뀌면 읽는 중에도 다크 모드 테마로 바로 바뀌어요.")
            } else if showsPresetManagement {
                Text("테마와 글자 설정을 저장해 다시 사용할 수 있어요.")
            }
        }
    }

    private func customColorsLink(
        _ title: LocalizedStringKey, slot: ReaderThemeSlot, colors: CustomThemeColors
    ) -> some View {
        NavigationLink {
            CustomThemeColorEditor(store: store, slot: slot)
        } label: {
            LabeledContent(title) {
                CustomColorsBadge(colors: colors)
            }
        }
    }

    private func savePresetButton(slot: ReaderThemeSlot) -> some View {
        let full = store.value.userPresets.count >= ViewerSettings.maxUserPresets
        return Button {
            draftPresetName = ""
            namingPreset = true
        } label: {
            Image(systemName: "plus.circle")
                .font(.title2)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(
            full ? "프리셋은 \(ViewerSettings.maxUserPresets)개까지 저장할 수 있어요" : "현재 설정을 프리셋으로 저장"
        ))
        .disabled(full)
        .alert("프리셋 저장", isPresented: $namingPreset) {
            TextField("프리셋 이름", text: $draftPresetName)
            Button("저장") {
                store.value.userPresets.append(ReadingPreset(
                    name: draftPresetName, capturing: store.value, systemIsDark: slot == .dark
                ))
                UIAccessibility.post(notification: .announcement, argument: String(localized: "프리셋을 저장했어요."))
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지금 테마와 글자·여백 설정을 이름을 붙여 저장해요.")
        }
    }
}

@MainActor
private struct CustomColorsBadge: View {
    let colors: CustomThemeColors

    var body: some View {
        Text(verbatim: "가")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(readerRGB: colors.textRGB))
            .frame(width: 28, height: 28)
            .background(Color(readerRGB: colors.backgroundRGB), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.4)) }
            .accessibilityLabel(Text("배경 \(colors.backgroundHex), 글자 \(colors.textHex)"))
    }
}

@MainActor
struct SavedThemePaletteSection: View {
    @Bindable var store: ViewerSettingsStore
    var slot: ReaderThemeSlot = .light
    @State private var draftName = ""
    @State private var nameEdit: NameEdit?
    @State private var showsNameEdit = false
    @State private var deletion: CustomThemePreset?
    @State private var showsDeletion = false
    @State private var editError: String?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    private enum NameEdit {
        case save(CustomThemeColors)
        case rename(CustomThemePreset)

        var title: LocalizedStringKey {
            switch self {
            case .save: return "색 테마 저장"
            case .rename: return "색 테마 이름 바꾸기"
            }
        }
    }

    var body: some View {
        let colors = store.value[keyPath: slot.colors]
        let presets = store.value.customThemePresets
        let isFull = presets.count >= CustomThemePreset.maxPresets
        Group {
            Section {
                ForEach(presets) { preset in
                    presetRow(preset)
                }
                Button {
                    pro.run(.customThemes) { begin(.save(colors), name: "") }
                } label: {
                    ProLockedLabel("현재 색 조합 저장", systemImage: "plus", locked: pro.isLocked(.customThemes))
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
                .disabled(isFull)
                if let editError {
                    Label(editError, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.primary)
                }
            } header: {
                Text("저장한 색 조합")
            } footer: {
                if isFull {
                    Text("색 테마를 \(CustomThemePreset.maxPresets)개까지 저장할 수 있어요. 새로 저장하려면 기존 테마를 삭제해 주세요.")
                } else {
                    Text("배경색과 글자색만 저장해요. 글꼴과 문단 설정은 바뀌지 않아요.")
                }
            }
        }
        .proUpgradeSheet($upgrade)
        .alert(nameEdit?.title ?? "색 테마", isPresented: $showsNameEdit, presenting: nameEdit) { edit in
            TextField("테마 이름", text: $draftName)
                .accessibilityLabel("테마 이름")
            Button("저장") { saveName(edit) }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("이름을 \(CustomThemePreset.maxNameLength)자까지 입력할 수 있어요.")
        }
        .alert("색 테마 삭제", isPresented: $showsDeletion, presenting: deletion) { preset in
            Button("삭제", role: .destructive) {
                editPresets { try CustomThemePreset.deleting(preset.id, from: $0) }
            }
            Button("취소", role: .cancel) {}
        } message: { preset in
            Text("‘\(preset.name)’을 목록에서 삭제해요. 현재 읽기 화면의 색은 그대로예요.")
        }
    }

    @ViewBuilder
    private func presetRow(_ preset: CustomThemePreset) -> some View {
        let selected = store.value[keyPath: slot.theme] == .custom && store.value[keyPath: slot.colors] == preset.colors
        let contrast = CustomThemeContrastBadge(colors: preset.colors)
        HStack(spacing: ReadingSpacing.compact) {
            Button {
                var updated = store.value
                updated.selectCustom(preset.colors, in: slot)
                store.value = updated
                editError = nil
            } label: {
                HStack(spacing: ReadingSpacing.compact) {
                    CustomColorsBadge(colors: preset.colors)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        Text(verbatim: preset.name)
                        contrast
                    }
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark")
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: preset.name))
            .accessibilityValue(contrast.spoken)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .accessibilityHint("이 색 테마를 적용해요.")
            Menu {
                Button("이름 바꾸기", systemImage: "pencil") { begin(.rename(preset), name: preset.name) }
                Button("삭제", systemImage: "trash", role: .destructive) {
                    deletion = preset
                    showsDeletion = true
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("\(preset.name) 관리"))
        }
    }

    private func begin(_ edit: NameEdit, name: String) {
        editError = nil
        draftName = name
        nameEdit = edit
        showsNameEdit = true
    }

    private func saveName(_ edit: NameEdit) {
        switch edit {
        case .save(let colors):
            let preset = CustomThemePreset(name: draftName, colors: colors)
            editPresets { try CustomThemePreset.adding(preset, to: $0) }
        case .rename(let preset):
            editPresets { try CustomThemePreset.renaming(preset.id, to: draftName, in: $0) }
        }
    }

    private func editPresets(_ edit: ([CustomThemePreset]) throws -> [CustomThemePreset]) {
        do {
            store.value.customThemePresets = try edit(store.value.customThemePresets)
            editError = nil
        } catch CustomThemePreset.EditError.limitReached {
            editError = String(localized: "저장 한도에 도달했어요. 기존 색 테마를 삭제한 뒤 다시 시도해 주세요.")
        } catch {
            editError = String(localized: "색 테마를 변경하지 못했어요. 목록을 확인하고 다시 시도해 주세요.")
        }
    }
}

private struct CustomThemeContrastBadge: View {
    private let result: ReaderPaletteMath.TextContrast
    private let ratio: String

    init(colors: CustomThemeColors) {
        let result = ReaderPaletteMath.evaluateTextContrast(background: colors.backgroundRGB, text: colors.textRGB)
        self.result = result
        ratio = ((result.ratio * 100).rounded(.down) / 100).formatted(.number.precision(.fractionLength(2)))
    }

    var spoken: Text {
        result.meetsAA
            ? Text("명암 대비 \(ratio) 대 1. WCAG AA 기준 4.5 대 1 통과.")
            : Text("명암 대비 \(ratio) 대 1. WCAG AA 기준 4.5 대 1 미달.")
    }

    var body: some View {
        HStack(spacing: ReadingSpacing.tight) {
            Image(systemName: result.meetsAA ? "checkmark.circle" : "exclamationmark.triangle")
                .accessibilityHidden(true)
            if result.meetsAA {
                Text("\(ratio):1 · AA 통과")
            } else {
                Text("\(ratio):1 · AA 미달")
            }
        }
        .font(.footnote)
        .foregroundStyle(.primary)
        .padding(.horizontal, ReadingSpacing.compact)
        .padding(.vertical, ReadingSpacing.tight)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }
}

@MainActor
struct ReaderTypographyFields: View {
    enum Part {
        case quickSize
        case font
        case textLines
        case paragraphs
        case margins
        case advanced
        case reset
    }

    @Bindable var store: ViewerSettingsStore
    let part: Part
    var includesTXTChapterRules = false
    @State private var showsFontPicker = false
    @State private var confirmResetTypography = false

    var body: some View {
        switch part {
        case .quickSize:
            Section("글자") {
                fontSizeButtonsRow
                lineHeightRow
            }
        case .font:
            fontSection
        case .textLines:
            Section("글자와 줄") {
                fontSizeRow
                lineHeightRow
            }
        case .paragraphs:
            Section("문단") { paragraphRows }
        case .margins:
            Section("여백") {
                horizontalMarginRow
                verticalMarginRow
            }
        case .reset:
            resetSection
        case .advanced:
            Section {
                DisclosureGroup("세부 조판(고급)") {
                    advancedRows
                    if includesTXTChapterRules && store.value.text.autoDetectTextChapters {
                        TextChapterKeywordsEditor(keywords: $store.value.text.chapterKeywords)
                            .padding(.vertical, ReadingSpacing.tight)
                    }
                }
            }
        }
    }

    private var fontSection: some View {
        let name = store.value.text.customFontName
        let font = ReaderFont.resolve(name)
        let displayName = font.map { Text(verbatim: ReaderFont.displayName(of: $0)) }
            ?? name.map { Text(verbatim: $0) }
            ?? Text("기본 글꼴")

        return Section {
            valueRow("선택한 글꼴", value: displayName)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("선택한 글꼴")
                .accessibilityValue(displayName)
            Button("글꼴 선택 및 관리") { showsFontPicker = true }
                .accessibilityHint("시스템 글꼴을 선택하거나 파일에서 가져온 글꼴을 관리해요.")
                .sheet(isPresented: $showsFontPicker) {
                    FontPickerView(store: store)
                }
            if name != nil {
                Button("기본 글꼴로 되돌리기") { store.value.text.customFontName = nil }
                    .accessibilityHint("선택한 글꼴을 해제하고 기본 글꼴을 사용해요.")
            }
            Picker(
                name == nil ? "글꼴 스타일" : "대체 글꼴 스타일",
                selection: $store.value.text.fontStyle
            ) {
                ForEach(ViewerSettings.Text.FontStyle.allCases, id: \.self) { style in
                    Text(style.localizedName).tag(style)
                }
            }
            Picker("글자 굵기", selection: $store.value.text.fontWeight) {
                ForEach(ViewerSettings.Text.FontWeight.allCases, id: \.self) { weight in
                    Text(weight.localizedName).tag(weight)
                }
            }
        } header: {
            Text("글꼴")
        } footer: {
            if name != nil {
                if font == nil {
                    Text("선택한 글꼴을 찾을 수 없어 기본 글꼴로 표시해요. 대체 글꼴 스타일을 바꿀 수 있어요.")
                } else {
                    Text("선택한 글꼴을 사용할 수 없을 때는 대체 글꼴 스타일로 표시해요. 일부 사용자 글꼴은 글자 굵기 설정이 적용되지 않을 수 있어요.")
                }
            }
        }
    }

    private static func points(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    private var fontSizeRow: some View {
        let fontSize = Self.points(store.value.text.fontSize)
        return Stepper(value: $store.value.text.fontSize, in: 8...72, step: 1) {
            valueRow("글자 크기", value: Text(verbatim: "\(fontSize)pt"))
        }
        .accessibilityLabel("글자 크기")
        .accessibilityValue(Text("\(fontSize)포인트"))
    }

    private var fontSizeButtonsRow: some View {
        let size = store.value.text.fontSize
        let fontSize = Self.points(size)
        return HStack(spacing: ReadingSpacing.compact) {
            Text("글자 크기")
            Spacer(minLength: ReadingSpacing.compact)
            Button { stepFontSize(-1) } label: {
                Text(verbatim: "A−").font(.footnote.weight(.semibold))
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
            }
            .disabled(size <= 8)
            Text(verbatim: "\(fontSize)pt")
                .monospacedDigit()
                .frame(minWidth: 48)
            Button { stepFontSize(1) } label: {
                Text(verbatim: "A+").font(.title3.weight(.semibold))
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
            }
            .disabled(size >= 72)
        }
        .buttonStyle(.borderless)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("글자 크기")
        .accessibilityValue(Text("\(fontSize)포인트"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: stepFontSize(1)
            case .decrement: stepFontSize(-1)
            @unknown default: break
            }
        }
    }

    private func stepFontSize(_ delta: Double) {
        store.value.text.fontSize = (store.value.text.fontSize + delta).rounded()
    }

    private var lineHeightRow: some View {
        let lineHeight = store.value.text.lineHeightMultiple.formatted(.number.precision(.fractionLength(1)))
        return Stepper(value: lineHeightBinding, in: 1...3, step: 0.1) {
            valueRow("줄 간격", value: Text("\(lineHeight)배"))
        }
        .accessibilityLabel("줄 간격")
        .accessibilityValue(Text("\(lineHeight)배"))
    }

    private var letterSpacingRow: some View {
        let letterSpacing = store.value.text.letterSpacing
        return Stepper(
            value: letterSpacingBinding,
            in: ViewerSettings.Text.letterSpacingRange,
            step: 0.01
        ) {
            valueRow("자간", value: Text(verbatim: formattedLetterSpacing(letterSpacing)))
        }
        .accessibilityLabel("자간")
        .accessibilityValue(Text(verbatim: spokenLetterSpacing(letterSpacing)))
    }

    private var wordSpacingRow: some View {
        let wordSpacing = store.value.text.wordSpacing
        return Stepper(
            value: wordSpacingBinding,
            in: ViewerSettings.Text.wordSpacingRange,
            step: 0.05
        ) {
            valueRow("단어 간격", value: Text(verbatim: formattedLetterSpacing(wordSpacing)))
        }
        .accessibilityLabel("단어 간격")
        .accessibilityValue(Text(verbatim: spokenLetterSpacing(wordSpacing)))
    }

    @ViewBuilder
    private var paragraphRows: some View {
        let paragraph = Self.points(store.value.text.paragraphSpacing)
        Stepper(value: $store.value.text.paragraphSpacing, in: 0...32, step: 2) {
            valueRow("문단 간격", value: Text(verbatim: "\(paragraph)pt"))
        }
        .accessibilityLabel("문단 간격")
        .accessibilityValue(Text("\(paragraph)포인트"))
        Picker("정렬", selection: $store.value.text.alignment) {
            ForEach(ViewerSettings.Text.Alignment.allCases, id: \.self) { alignment in
                Text(alignment.localizedName).tag(alignment)
            }
        }
    }

    @ViewBuilder
    private var advancedRows: some View {
        let indent = store.value.text.firstLineIndent
        letterSpacingRow
        wordSpacingRow
        Stepper(
            value: firstLineIndentBinding,
            in: ViewerSettings.Text.firstLineIndentRange,
            step: 0.5
        ) {
            valueRow("첫 줄 들여쓰기", value: Text(verbatim: formattedFirstLineIndent(indent)))
        }
        .accessibilityLabel("첫 줄 들여쓰기")
        .accessibilityValue(Text(verbatim: spokenFirstLineIndent(indent)))

        Toggle(isOn: $store.value.text.hyphenation) {
            VStack(alignment: .leading, spacing: 2) {
                Text("하이픈 줄바꿈")
                Text("줄 끝에서 긴 영어 단어를 하이픈(-)으로 나눠요. 양쪽 맞춤에서 단어 사이가 덜 벌어져요.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var horizontalMarginRow: some View {
        let horizontal = Self.points(store.value.text.horizontalMargin)
        return Stepper(value: $store.value.text.horizontalMargin, in: 0...64, step: 2) {
            valueRow("좌우 여백", value: Text(verbatim: "\(horizontal)pt"))
        }
        .accessibilityLabel("좌우 여백")
        .accessibilityValue(Text("\(horizontal)포인트"))
    }

    private var verticalMarginRow: some View {
        let vertical = Self.points(store.value.text.verticalMargin)
        return Stepper(value: $store.value.text.verticalMargin, in: 0...64, step: 2) {
            valueRow("위아래 여백", value: Text(verbatim: "\(vertical)pt"))
        }
        .accessibilityLabel("위아래 여백")
        .accessibilityValue(Text("\(vertical)포인트"))
    }

    private var resetSection: some View {
        Section {
            Button("글자와 여백 기본값으로 되돌리기", role: .destructive) {
                confirmResetTypography = true
            }
            .disabled(store.value.text.hasDefaultTypography)
            .accessibilityHint("글꼴, 글자 크기와 굵기, 줄 간격, 자간, 단어 간격, 문단 간격, 들여쓰기, 정렬, 하이픈, 여백을 처음 값으로 되돌려요.")
            .confirmationDialog(
                "글자와 여백 설정을 기본값으로 되돌릴까요?",
                isPresented: $confirmResetTypography,
                titleVisibility: .visible
            ) {
                Button("기본값으로 되돌리기", role: .destructive) {
                    store.value.text = store.value.text.withDefaultTypography()
                    UIAccessibility.post(
                        notification: .announcement,
                        argument: String(localized: "글자와 여백 설정을 기본값으로 되돌렸어요.")
                    )
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("테마와 읽기 방식, 메뉴 설정, TXT 줄바꿈 정리와 목차 설정은 그대로 유지돼요.")
            }
        }
    }

    private var lineHeightBinding: Binding<Double> {
        Binding(
            get: { store.value.text.lineHeightMultiple },
            set: { value in
                store.value.text.lineHeightMultiple = (value * 10).rounded() / 10
            }
        )
    }

    private var letterSpacingBinding: Binding<Double> {
        Binding(
            get: { store.value.text.letterSpacing },
            set: { value in
                let rounded = (value * 100).rounded() / 100
                store.value.text.letterSpacing = abs(rounded) < 0.001 ? 0 : rounded
            }
        )
    }

    private var wordSpacingBinding: Binding<Double> {
        Binding(
            get: { store.value.text.wordSpacing },
            set: { value in
                let rounded = (value * 20).rounded() / 20
                store.value.text.wordSpacing = abs(rounded) < 0.001 ? 0 : rounded
            }
        )
    }

    private var firstLineIndentBinding: Binding<Double> {
        Binding(
            get: { store.value.text.firstLineIndent },
            set: { value in
                let rounded = (value * 2).rounded() / 2
                store.value.text.firstLineIndent = abs(rounded) < 0.01 ? 0 : rounded
            }
        )
    }

    private func formattedLetterSpacing(_ value: Double) -> String {
        if abs(value) < 0.001 { return String(localized: "기본 (0em)") }
        let formatted = value.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()))
        return "\(formatted)em"
    }

    private func spokenLetterSpacing(_ value: Double) -> String {
        if abs(value) < 0.001 { return String(localized: "기본, 0엠") }
        let formatted = value.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()))
        return String(localized: "\(formatted)엠")
    }

    private func formattedFirstLineIndent(_ value: Double) -> String {
        if value < 0.01 { return String(localized: "없음") }
        let formatted = value.formatted(.number.precision(.fractionLength(0...1)))
        return "\(formatted)em"
    }

    private func spokenFirstLineIndent(_ value: Double) -> String {
        if value < 0.01 { return String(localized: "없음") }
        let formatted = value.formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "\(formatted)엠")
    }

    private func valueRow(_ title: LocalizedStringKey, value: Text) -> some View {
        ViewThatFits(in: .horizontal) {
            LabeledContent {
                value.monospacedDigit()
            } label: {
                Text(title)
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Text(title)
                value
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
private struct ReaderTypographyPreview: View {
    private static let previewScale: CGFloat = 0.7

    let text: ViewerSettings.Text
    let theme: ViewerSettings.Theme
    let palette: ReaderPalette
    @Environment(\.layoutDirection) private var layoutDirection

    private var metadataLine: String {
        let size = text.fontSize.formatted(.number.precision(.fractionLength(0...1)))
        let lineHeight = text.lineHeightMultiple.formatted(.number.precision(.fractionLength(1)))
        return String(localized: "\(theme.localizedName) · \(size)pt · \(text.fontWeight.localizedName) · 줄 \(lineHeight)배")
    }

    private var accessibilitySummary: String {
        let size = text.fontSize.formatted(.number.precision(.fractionLength(0...1)))
        let lineHeight = text.lineHeightMultiple.formatted(.number.precision(.fractionLength(1)))
        let spacing = abs(text.letterSpacing) < 0.001
            ? String(localized: "자간 기본")
            : String(localized: "자간 \(text.letterSpacing.formatted(.number.precision(.fractionLength(2))))엠")
        let indent = text.firstLineIndent < 0.01
            ? String(localized: "들여쓰기 없음")
            : String(localized: "첫 줄 들여쓰기 \(text.firstLineIndent.formatted(.number.precision(.fractionLength(0...1))))엠")
        return String(localized: "\(theme.localizedName) 테마, 글자 \(size)포인트, \(text.fontWeight.localizedName), 줄 간격 \(lineHeight)배, \(spacing), \(indent), \(text.alignment.localizedName)")
    }

    var body: some View {
        let hPadding = CGFloat(text.horizontalMargin) * Self.previewScale
        let vPadding = CGFloat(text.verticalMargin) * Self.previewScale

        VStack(alignment: .leading, spacing: 0) {
            ReaderPreviewAttributedText(
                settings: text,
                textColor: UIColor(palette.text),
                scale: Self.previewScale,
                rightToLeft: layoutDirection == .rightToLeft
            )
            .padding(.horizontal, hPadding)
            .padding(.vertical, vPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)

            HStack {
                Text(verbatim: metadataLine)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.vertical, ReadingSpacing.compact)
            .background(palette.chromeBackground)
            .overlay(alignment: .top) {
                palette.chromeBorder.frame(height: 0.5)
            }
        }
        .background(palette.background)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("글꼴과 테마 미리보기")
        .accessibilityValue(Text(verbatim: accessibilitySummary))
    }
}

@MainActor
private struct ReaderPreviewAttributedText: UIViewRepresentable {
    private static let sampleText = String(localized: "창밖으로 천천히 어스름이 내려앉고, 책장 넘기는 소리만 조용히 방 안을 채웠어요.\n글자 크기와 자간, 여백을 바꾸면 이곳에서 바로 확인할 수 있어요.")

    let settings: ViewerSettings.Text
    let textColor: UIColor
    let scale: CGFloat
    let rightToLeft: Bool

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.backgroundColor = .clear
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        return label
    }

    final class Coordinator {
        var rendered: (settings: ViewerSettings.Text, color: UIColor, scale: CGFloat, rightToLeft: Bool)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIView(_ label: UILabel, context: Context) {
        if let rendered = context.coordinator.rendered, rendered.settings == settings, rendered.color == textColor,
           rendered.scale == scale, rendered.rightToLeft == rightToLeft {
            return
        }
        context.coordinator.rendered = (settings, textColor, scale, rightToLeft)
        label.attributedText = makeAttributedText()
        label.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? 300
        guard width > 0 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitted.height))
    }

    private func makeAttributedText() -> NSAttributedString {
        let size = CGFloat(settings.fontSize) * scale
        let font = ReaderFont.resolvedUIFont(for: settings, size: size)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = settings.alignment == .justified ? .justified : (rightToLeft ? .right : .left)
        paragraph.lineHeightMultiple = CGFloat(settings.lineHeightMultiple)
        paragraph.paragraphSpacing = CGFloat(settings.paragraphSpacing) * scale
        paragraph.firstLineHeadIndent = CGFloat(settings.firstLineIndent) * size
        paragraph.hyphenationFactor = settings.hyphenation ? 1 : 0
        paragraph.lineBreakStrategy = .hangulWordPriority
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]
        if settings.letterSpacing != 0 {
            attributes[.kern] = CGFloat(settings.letterSpacing) * size
        }
        let text = NSMutableAttributedString(string: Self.sampleText, attributes: attributes)
        if settings.wordSpacing != 0 {
            TextPageTypesetting.widenWordSpaces(
                text, by: CGFloat(settings.wordSpacing) * size, kern: attributes[.kern] as? CGFloat
            )
        }
        return text
    }
}

@MainActor
struct ThemeSwatchPicker<Accessory: View>: View {
    @Binding var settings: ViewerSettings
    let slot: ReaderThemeSlot
    let showsSavedPresets: Bool
    var inOpenReader = false
    var onInteraction: (() -> Void)? = nil
    @ViewBuilder let accessory: () -> Accessory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: inOpenReader) }
    private var selection: ViewerSettings.Theme { settings[keyPath: slot.theme] }

    private func swatchPalette(for theme: ViewerSettings.Theme) -> ReaderPalette {
        theme.palette(custom: settings[keyPath: slot.colors])
    }

    private var gatedSelection: Binding<ViewerSettings.Theme> {
        pro.binding(Binding(get: { selection }, set: { settings[keyPath: slot.theme] = $0 }), .customThemes) {
            $0 == .custom
        }
    }

    private func showsProBadge(_ theme: ViewerSettings.Theme) -> Bool {
        theme == .custom && selection != .custom && pro.isLocked(.customThemes)
    }

    var body: some View {
        let presets = showsSavedPresets ? settings.userPresets.filter { $0.applies(to: slot, in: settings) } : []
        let selectedPreset = presets.first { $0.matches(settings) }?.id
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                    ForEach(ViewerSettings.Theme.allCases, id: \.self) { theme in
                        accessibleSwatch(for: theme, selected: selectedPreset == nil && selection == theme)
                    }
                    savedThemes(presets, selected: selectedPreset)
                    accessory()
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: ReadingSpacing.compact) {
                        ForEach(ViewerSettings.Theme.allCases, id: \.self) { theme in
                            compactSwatch(for: theme, selected: selectedPreset == nil && selection == theme)
                        }
                        savedThemes(presets, selected: selectedPreset)
                        accessory()
                    }
                    .padding(.vertical, ReadingSpacing.compact)
                }
            }
        }
        .proUpgradeSheet($upgrade)
    }

    private func savedThemes(_ presets: [ReadingPreset], selected: UUID?) -> some View {
        ForEach(presets) { preset in
            ReadingPresetChip(preset: preset, selected: preset.id == selected) {
                onInteraction?()
                if inOpenReader && showsProBadge(preset.theme) {
                    pro.present(.customThemes)
                    return
                }
                settings = preset.applied(to: settings)
                UIAccessibility.post(
                    notification: .announcement,
                    argument: String(localized: "\(preset.name) 프리셋을 적용했어요.")
                )
            }
        }
    }

    private func compactSwatch(for theme: ViewerSettings.Theme, selected: Bool) -> some View {
        let palette = swatchPalette(for: theme)

        return Button {
            onInteraction?()
            gatedSelection.wrappedValue = theme
        } label: {
            VStack(spacing: ReadingSpacing.tight) {
                HStack(spacing: 3) {
                    Text(verbatim: "가")
                        .font(.headline)
                        .foregroundStyle(palette.text)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                    }
                }
                Text(theme.localizedName)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? palette.text : palette.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(minWidth: 60, minHeight: 60)
            .padding(.horizontal, ReadingSpacing.tight)
            .padding(.vertical, ReadingSpacing.compact)
            .background(palette.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? palette.accent : palette.chromeBorder, lineWidth: selected ? 2 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if showsProBadge(theme) {
                    ProBadge().offset(x: 4, y: -6)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.localizedName)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("읽기 화면 테마를 변경해요.")
    }

    private func accessibleSwatch(for theme: ViewerSettings.Theme, selected: Bool) -> some View {
        let palette = swatchPalette(for: theme)

        return Button {
            onInteraction?()
            gatedSelection.wrappedValue = theme
        } label: {
            HStack(spacing: ReadingSpacing.item) {
                Text(verbatim: "가")
                    .font(.headline)
                    .foregroundStyle(palette.text)
                    .accessibilityHidden(true)
                Text(theme.localizedName)
                    .font(.body.weight(selected ? .semibold : .regular))
                    .foregroundStyle(palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if showsProBadge(theme) { ProBadge() }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.vertical, ReadingSpacing.compact)
            .background(palette.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? palette.accent : palette.chromeBorder, lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.localizedName)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("읽기 화면 테마를 변경해요.")
    }
}

@MainActor
struct ReaderPageTurnSection: View {
    @Bindable var store: ViewerSettingsStore
    var showsReadingMode = true
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    private var turnsPages: Bool {
        store.value.readingMode == .paged || store.value.text.writingDirection == .vertical
    }

    var body: some View {
        Section {
            if showsReadingMode {
                Picker("읽기 방식", selection: $store.value.readingMode) {
                    Text("페이지 넘김").tag(ViewerSettings.ReadingMode.paged)
                    Text("세로 스크롤").tag(ViewerSettings.ReadingMode.scroll)
                }
            }
            Picker("페이지 전환", selection: $store.value.reader.pageTransition) {
                ForEach(ViewerSettings.ReaderBehavior.PageTransition.allCases, id: \.self) { transition in
                    Text(transition.localizedName).tag(transition)
                }
            }
            .disabled(!turnsPages)
            Picker(selection: pro.binding($store.value.text.pageSpread, .twoPageSpread) { $0 != .off }) {
                ForEach(ViewerSettings.Text.PageSpread.allCases, id: \.self) { spread in
                    Text(spread.localizedName).tag(spread)
                }
            } label: {
                ProLockedLabel("두 쪽 펼침", locked: pro.isLocked(.twoPageSpread))
            }
            .accessibilityHint("한 화면에 두 쪽을 나란히 보여 줄지 정해요")
            .disabled(!turnsPages)
            .proUpgradeSheet($upgrade)
        } header: {
            Text("넘김")
        } footer: {
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                if !turnsPages {
                    Text("페이지 전환은 페이지 넘김 방식에서만 쓰여요.")
                }
                if store.value.reader.pageTransition == .curl {
                    Text("책장 넘김은 TXT와 EPUB 책에서만 보여요. 만화는 바로 넘겨요.")
                }
                Text("두 쪽 펼침을 자동으로 두면 가로 화면에서 지금 글자 크기로 두 단이 넉넉히 들어갈 때만 두 쪽을 나란히 보여 줘요.")
            }
        }
    }
}

@MainActor
struct ReaderReadingAidSection: View {
    @Bindable var store: ViewerSettingsStore
    var includesReadingGuide = true

    var body: some View {
        Section {
            Toggle("화면 꺼짐 방지", isOn: $store.value.reader.keepScreenAwake)
                .accessibilityHint("책을 읽는 동안 화면이 저절로 꺼지지 않아요.")
            if includesReadingGuide {
                Toggle(isOn: $store.value.reader.readingGuideEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("읽기 가이드")
                        Text("몇 줄만 밝게 두고 나머지를 어둡게 해요. 오른쪽 손잡이를 끌어 옮길 수 있어요.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if store.value.reader.readingGuideEnabled {
                    Picker("가이드 바깥 어둡게", selection: $store.value.reader.readingGuideDimming) {
                        ForEach(ViewerSettings.ReaderBehavior.ReadingGuideDimming.allCases, id: \.self) { dimming in
                            Text(dimming.localizedName).tag(dimming)
                        }
                    }
                }
            }
        } header: {
            Text("읽기 보조")
        }
        ReaderOverlaySettingsSection(store: store)
    }

}

@MainActor
private struct ReaderOverlaySettingsSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section("화면 표시 요소") {
            Toggle("모서리 책갈피 버튼", isOn: $store.value.comfort.showsCornerBookmark)
            Toggle("점프 복귀 버튼", isOn: $store.value.comfort.showsJumpReturn)
        }
    }
}

extension ViewerSettings.ReaderBehavior {
    var hasStatusFooterContent: Bool { showFooterProgress || showClock || showBattery }
}

@MainActor
struct ReaderStatusFooterSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section {
            Toggle("하단 상태 표시", isOn: masterBinding)
            if masterBinding.wrappedValue {
                Toggle("읽은 위치와 비율", isOn: itemBinding(\.showFooterProgress))
                Toggle("현재 시각", isOn: itemBinding(\.showClock))
                Toggle("배터리", isOn: itemBinding(\.showBattery))
            }
        } header: {
            Text("하단 상태 표시")
        } footer: {
            Text("메뉴가 숨어 있을 때 화면 아래에 한 줄로 보여요.")
        }
        .onChange(of: store.value.reader.showStatusFooter && !store.value.reader.hasStatusFooterContent, initial: true) { _, invalid in
            if invalid { store.value.reader.showStatusFooter = false }
        }
    }

    private var masterBinding: Binding<Bool> {
        Binding(
            get: { store.value.reader.showStatusFooter && store.value.reader.hasStatusFooterContent },
            set: { enabled in
                var reader = store.value.reader
                if enabled && !reader.hasStatusFooterContent { reader.showFooterProgress = true }
                reader.showStatusFooter = enabled
                store.value.reader = reader
            }
        )
    }

    private func itemBinding(_ keyPath: WritableKeyPath<ViewerSettings.ReaderBehavior, Bool>) -> Binding<Bool> {
        Binding(
            get: { store.value.reader[keyPath: keyPath] },
            set: { enabled in
                var reader = store.value.reader
                reader[keyPath: keyPath] = enabled
                if !reader.hasStatusFooterContent { reader.showStatusFooter = false }
                store.value.reader = reader
            }
        )
    }
}

@MainActor
struct ReaderMenuSection: View {
    @Bindable var store: ViewerSettingsStore
    var showsQuickNavigation = true

    var body: some View {
        Section("메뉴") {
            Toggle("자동 메뉴 숨김", isOn: $store.value.reader.autoHideChrome)
            if showsQuickNavigation {
                Toggle("하단 장·책갈피 이동 버튼", isOn: $store.value.reader.showQuickNavigationButtons)
            }
        }
    }
}

@MainActor
struct ReaderSpeechSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section {
            Toggle("낭독 중 화면 켜짐 유지", isOn: $store.value.reader.speechKeepsScreenAwake)
                .accessibilityHint("10분 동안 조작하지 않으면 화면이 자동으로 꺼질 수 있어요.")
            Toggle("낭독 중 화면 어둡게", isOn: $store.value.reader.speechDimScreen)
                .accessibilityHint("읽어 주는 동안 읽기 화면을 어둡게 해서 눈부심과 배터리 사용을 줄여요.")
            Toggle("이어폰 연결이 끊기면 멈춤", isOn: $store.value.reader.speechPauseOnHeadphoneDisconnect)
                .accessibilityHint("이어폰을 빼거나 블루투스 연결이 끊기면 낭독을 잠시 멈춰요.")
            Toggle("특수기호·구분선 건너뛰기", isOn: $store.value.reader.speechSkipSymbols)
                .accessibilityHint("음성 낭독 시 반복되는 구분선이나 장식 기호를 읽지 않고 넘어가요.")
            if store.value.reader.speechSkipSymbols {
                DisclosureGroup("기호 목록 편집") {
                    TextField("건너뛸 기호", text: $store.value.reader.speechSkippedCharacters)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityHint("적어 둔 기호는 읽어 주기에서 건너뛰어요. 띄어 쓰지 않고 이어서 적으세요.")
                    Button("건너뛸 기호 기본값으로") {
                        store.value.reader.speechSkippedCharacters = ViewerSettings.ReaderBehavior.defaultSpeechSkippedCharacters
                    }
                    .disabled(
                        store.value.reader.speechSkippedCharacters
                            == ViewerSettings.ReaderBehavior.defaultSpeechSkippedCharacters
                    )
                }
            }
        } header: {
            Text("낭독 (TTS)")
        } footer: {
            Text("화면이 꺼져도 백그라운드에서 낭독이 계속돼요. 읽는 속도와 수면 타이머는 낭독 막대에서 바로 조절할 수 있어요.")
        }
    }
}

@MainActor
struct ReaderTextCleanupSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section {
            Picker("줄바꿈 정리", selection: $store.value.text.lineBreakMode) {
                ForEach(ViewerSettings.Text.LineBreakMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
            .accessibilityHint("자동은 파일을 살펴 화면 폭에 맞춰 끊긴 줄만 이어 붙이고, 줄넘김 제거는 문단 안의 줄바꿈을 모두 이어요.")
            Toggle(isOn: $store.value.text.autoDetectTextChapters) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("텍스트 목차 자동 감지")
                    Text("TXT에서 ‘제1화’, ‘Chapter 1’ 같은 장 제목을 찾아 목차를 만들어요. 목차가 이상하게 잡히면 끄세요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if store.value.text.autoDetectTextChapters {
                DisclosureGroup("목차 감지 규칙(고급)") {
                    TextChapterKeywordsEditor(keywords: $store.value.text.chapterKeywords)
                        .padding(.vertical, ReadingSpacing.tight)
                }
            }
        } header: {
            Text("TXT 줄바꿈과 목차")
        } footer: {
            Text("모든 TXT 문서에 적용돼요.")
        }
    }
}

@MainActor
struct ComicLayoutSection: View {
    @Bindable var store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Section("넘기는 방향") {
            Picker("방향", selection: $store.value.comic.readingDirection) {
                ForEach(ComicReadingDirection.allCases, id: \.self) { direction in
                    Text(direction.localizedName).tag(direction)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Section("쪽 맞춤") {
            Picker("맞춤", selection: $store.value.comic.fitMode) {
                ForEach(ComicFitMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Section {
            Picker(selection: pro.binding($store.value.comic.spreadMode, .twoPageSpread) { $0 != .single }) {
                ForEach(ComicSpreadMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            } label: {
                ProLockedLabel("두 쪽 펼침", locked: pro.isLocked(.twoPageSpread))
            }
            .accessibilityHint("한 화면에 두 쪽을 나란히 보여 줄지 정해요")
            .proUpgradeSheet($upgrade)
            if store.value.comic.spreadMode != .single {
                Toggle("표지는 한 쪽으로", isOn: $store.value.comic.coverPageAlone)
                    .accessibilityHint("첫 쪽을 짝 없이 혼자 보여 줘요")
                Toggle("가로로 긴 쪽은 한 쪽으로", isOn: $store.value.comic.widePageAlone)
                    .accessibilityHint("이미 펼침으로 그려진 넓은 쪽은 혼자 보여 줘요")
            }
        } header: {
            Text("두 쪽 펼침")
        } footer: {
            Text("세로 스크롤로 볼 때는 늘 한 쪽씩 보여요. 오른쪽에서 왼쪽으로 넘기면 두 쪽의 순서도 그 방향을 따라요.")
        }
        Section {
            Picker(selection: pro.binding($store.value.comic.marginCropMode, .marginCrop) { $0 != .off }) {
                ForEach(ComicMarginCropMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            } label: {
                ProLockedLabel("여백 자르기", locked: pro.isLocked(.marginCrop))
            }
            .accessibilityHint("쪽 가장자리의 빈 여백을 잘라 그림을 크게 보여 줘요")
            if store.value.comic.marginCropMode != .off {
                Toggle("이웃 쪽과 크기 맞추기", isOn: $store.value.comic.matchAdjacentCropScale)
                    .accessibilityHint("앞뒤 쪽과 같은 만큼 잘라서 넘길 때 그림 크기가 튀지 않아요")
            }
        } header: {
            Text("여백 자동 자르기")
        } footer: {
            Text("강하게는 옅은 얼룩이 있는 여백도 잘라요. 세로 스크롤에서는 좌우 여백만 잘라요.")
        }
        Section {
            Picker("이미지 보정", selection: $store.value.comic.imageCorrection) {
                Text("끄기").tag(ComicImageCorrectionPreset.off)
                Text("바랜 종이").tag(ComicImageCorrectionPreset.fadedPaper)
                Text("흑백 원고").tag(ComicImageCorrectionPreset.blackAndWhiteManuscript)
            }
        } footer: {
            Text("바랜 종이는 누렇게 변한 배경을 희게 하고 대비를 높여요. 흑백 원고는 색을 빼고 검은 선을 또렷하게 보여 줘요.")
            Text("화면에만 적용하며, 저전력 모드이거나 기기가 뜨거우면 잠시 꺼져요.")
        }
    }
}

@MainActor
struct TextWritingDirectionSection: View {
    @Bindable var store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Section {
            Picker("글 방향", selection: pro.binding($store.value.text.writingDirection, .verticalText) { $0 == .vertical }) {
                ForEach(ViewerSettings.Text.WritingDirection.allCases, id: \.self) { direction in
                    Text(direction.localizedName).tag(direction)
                }
            }
            .pickerStyle(.segmented)
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .accessibilityLabel("글 방향")
            .proUpgradeSheet($upgrade)
        } header: {
            ProLockedLabel("글 방향", locked: pro.isLocked(.verticalText))
        } footer: {
            Text("세로쓰기는 글이 위에서 아래로, 줄은 오른쪽에서 왼쪽으로 흘러요. 쪽도 오른쪽에서 왼쪽으로 넘어가요. TXT는 세로쓰기에서 스크롤 대신 항상 쪽 넘김으로 보여요.")
        }
    }
}

@MainActor
struct PDFLayoutSection: View {
    @Bindable var store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var cropUpgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $cropUpgrade) }

    var body: some View {
        Section("보기 방식") {
            Picker("보기 방식", selection: $store.value.pdf.displayMode) {
                ForEach(ViewerSettings.PDF.DisplayMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Section {
            Picker("쪽 맞춤", selection: $store.value.pdf.fitMode) {
                ForEach(ViewerSettings.PDF.FitMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .accessibilityLabel("쪽 맞춤")
            Toggle("아래쪽 미리보기 막대", isOn: $store.value.pdf.showsThumbnails)
                .accessibilityHint("메뉴가 보일 때 쪽 미리보기를 눌러 바로 이동할 수 있어요")
        } header: {
            Text("맞춤")
        } footer: {
            Text("손가락으로 벌려 확대한 배율은 보기 화면에서 언제든 맞춤으로 되돌릴 수 있어요.")
        }
        Section {
            Picker(selection: pro.binding($store.value.pdf.marginCropMode, .marginCrop) { $0 != .off }) {
                ForEach(ViewerSettings.PDF.MarginCropMode.allCases, id: \.self) { mode in
                    Text(cropLabel(mode)).tag(mode)
                }
            } label: {
                ProLockedLabel("여백 자르기", locked: pro.isLocked(.marginCrop))
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .proUpgradeSheet($cropUpgrade)
        } header: {
            Text("여백 자동 자르기")
        } footer: {
            Text("PDF의 빈 여백은 보기 화면에서만 잘라요. 원본 파일은 바뀌지 않아요.")
        }
    }

    private func cropLabel(_ mode: ViewerSettings.PDF.MarginCropMode) -> LocalizedStringKey {
        switch mode {
        case .off: return "끄기"
        case .uniform: return "모든 쪽에 동일하게"
        case .oddEven: return "홀수·짝수 쪽별로"
        case .perPage: return "쪽마다"
        }
    }
}

@MainActor
struct EPUBRenderModeSection: View {
    @Bindable var store: ViewerSettingsStore
    var showsImageZoom = true

    var body: some View {
        Section {
            Picker("표시 방식", selection: $store.value.epubRenderMode) {
                ForEach(EPUBRenderMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
            Toggle("원본 서식 유지", isOn: $store.value.epubPreferences.respectPublisherStyle)
            Toggle("각주 팝업으로 보기", isOn: $store.value.epubPreferences.footnotePopupEnabled)
            Picker("다크 모드 이미지", selection: $store.value.epubPreferences.darkModeImageMode) {
                ForEach(ViewerSettings.EPUBDarkImageMode.allCases, id: \.self) { mode in
                    Text(mode.localizedName).tag(mode)
                }
            }
        } header: {
            Text("전자책 표시")
        } footer: {
            Text("글자만 보기는 그림과 책 고유의 서식을 빼고 본문 글자만 보여 줘요. 글자 크기와 테마는 두 방식에 모두 적용돼요.")
        }
        if showsImageZoom {
            EPUBImageZoomSection(store: store)
        }
    }
}

@MainActor
struct EPUBImageZoomSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section {
            Picker("삽화 확대", selection: $store.value.reader.imageZoomTrigger) {
                ForEach(ViewerSettings.ReaderBehavior.ImageZoomTrigger.allCases, id: \.self) { trigger in
                    Text(trigger.localizedName).tag(trigger)
                }
            }
            if store.value.reader.imageZoomTrigger != .off {
                Picker("그림 뷰어 닫을 때", selection: $store.value.reader.imageGalleryExitBehavior) {
                    ForEach(ViewerSettings.ReaderBehavior.ImageGalleryExitBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.localizedName).tag(behavior)
                    }
                }
            }
        } footer: {
            Text("길게 누르기를 고르면 그림을 한 번 눌러도 확대되지 않고 다른 곳을 누를 때처럼 쪽을 넘기거나 메뉴를 열어서, 그림이 많은 책도 넘기다 실수로 확대되지 않아요. 한 번 탭은 그림 가운데를 누르면 확대하고, 끄기는 그림을 확대하지 않아요. 그림 뷰어에서는 책 안의 그림을 좌우로 넘겨 볼 수 있어요.")
        }
    }
}

extension EPUBRenderMode {
    var localizedName: String {
        switch self {
        case .richWithImages: return String(localized: "그림과 원래 서식")
        case .textOnly: return String(localized: "글자만 보기")
        }
    }
}

extension ViewerSettings.Theme {
    var localizedName: String {
        switch self {
        case .light: return String(localized: "기본")
        case .sepia: return String(localized: "세피아")
        case .dark: return String(localized: "어둡게")
        case .amoled: return String(localized: "완전 검정")
        case .custom: return String(localized: "직접 지정")
        }
    }

    var palette: ReaderPalette {
        palette(custom: .default)
    }

    func palette(custom colors: CustomThemeColors) -> ReaderPalette {
        switch self {
        case .light: return .light
        case .sepia: return .sepia
        case .dark: return .dark
        case .amoled: return .amoled
        case .custom: return colors.palette
        }
    }
}

extension ViewerSettings {
    @MainActor
    var palette: ReaderPalette {
        let dark = SystemAppearance.shared.isDark
        return displayedTheme(systemIsDark: dark).palette(custom: displayedCustomColors(systemIsDark: dark))
    }

    @MainActor
    var shownTheme: Theme { displayedTheme(systemIsDark: SystemAppearance.shared.isDark) }

    mutating func selectCustom(_ colors: CustomThemeColors, in slot: ReaderThemeSlot) {
        self[keyPath: slot.colors] = colors
        self[keyPath: slot.theme] = .custom
    }
}

enum ReaderThemeSlot: Hashable {
    case light, dark

    var theme: WritableKeyPath<ViewerSettings, ViewerSettings.Theme> {
        self == .light ? \.theme : \.darkTheme
    }

    var colors: WritableKeyPath<ViewerSettings, CustomThemeColors> {
        self == .light ? \.customColors : \.darkCustomColors
    }
}

extension ViewerSettings.ReaderBehavior.ReadingGuideDimming {
    var localizedName: String {
        switch self {
        case .low: return String(localized: "약하게")
        case .medium: return String(localized: "보통")
        case .high: return String(localized: "진하게")
        }
    }
}

extension ViewerSettings.Text.LineBreakMode {
    var localizedName: String {
        switch self {
        case .original: return String(localized: "원문 유지")
        case .automatic: return String(localized: "자동")
        case .removeBreaks: return String(localized: "줄넘김 제거")
        }
    }
}

extension ViewerSettings.Text.Alignment {
    var localizedName: String {
        switch self {
        case .leading: return String(localized: "왼쪽 맞춤")
        case .justified: return String(localized: "양쪽 맞춤")
        }
    }
}

extension ViewerSettings.ReaderBehavior.ImageZoomTrigger {
    var localizedName: String {
        switch self {
        case .longPress: return String(localized: "길게 누르기")
        case .tap: return String(localized: "한 번 탭")
        case .off: return String(localized: "끄기")
        }
    }
}

extension ViewerSettings.ReaderBehavior.ImageGalleryExitBehavior {
    var localizedName: String {
        switch self {
        case .stayAtOriginal: return String(localized: "처음 누른 위치 유지")
        case .moveToLastViewed: return String(localized: "마지막으로 본 그림으로 이동")
        }
    }
}

extension ViewerSettings.ReaderBehavior.PageTransition {
    var localizedName: String {
        switch self {
        case .slide: return String(localized: "밀어서 넘김")
        case .instant: return String(localized: "바로 넘김")
        case .curl: return String(localized: "책장 넘김")
        }
    }
}

extension ViewerSettings.Text.PageSpread {
    var localizedName: String {
        switch self {
        case .off: return String(localized: "끄기")
        case .automatic: return String(localized: "자동")
        }
    }
}

extension ViewerSettings.Text.FontStyle {
    var localizedName: String {
        switch self {
        case .system: return String(localized: "기본")
        case .serif: return String(localized: "명조")
        case .rounded: return String(localized: "둥근 글꼴")
        case .monospaced: return String(localized: "고정폭")
        }
    }

    var fontDesign: Font.Design {
        switch self {
        case .system: return .default
        case .serif: return .serif
        case .rounded: return .rounded
        case .monospaced: return .monospaced
        }
    }
}

extension ViewerSettings.Text.FontWeight {
    var localizedName: String {
        switch self {
        case .light: return String(localized: "가늘게")
        case .regular: return String(localized: "보통")
        case .medium: return String(localized: "중간")
        case .semibold: return String(localized: "조금 굵게")
        case .bold: return String(localized: "굵게")
        }
    }
}
