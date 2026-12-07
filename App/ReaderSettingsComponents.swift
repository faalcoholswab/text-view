import CoreGraphics
import DesignSystem
import ReaderCore
import SwiftUI
import UIKit

enum AppAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    static let storageKey = "appAppearanceMode"

    var id: Self { self }

    var koreanName: String {
        switch self {
        case .system: return String(localized: "시스템")
        case .light: return String(localized: "밝게")
        case .dark: return String(localized: "어둡게")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

@MainActor
private struct AppAppearanceModifier: ViewModifier {
    @AppStorage(AppAppearanceMode.storageKey) private var mode: AppAppearanceMode = .system

    func body(content: Content) -> some View {
        content.preferredColorScheme(mode.colorScheme)
    }
}

extension View {
    @MainActor
    func appAppearance() -> some View {
        modifier(AppAppearanceModifier())
    }
}

@MainActor
struct AppAppearancePicker: View {
    @AppStorage(AppAppearanceMode.storageKey) private var mode: AppAppearanceMode = .system

    var body: some View {
        Picker("앱 화면 모드", selection: $mode) {
            ForEach(AppAppearanceMode.allCases) { mode in
                Text(mode.koreanName).tag(mode)
            }
        }
        .pickerStyle(.menu)
        .accessibilityHint("서재와 설정 화면의 밝기만 바꿔요. 책 읽는 화면은 읽기 테마를 따라요.")
    }
}

@MainActor
struct ReaderSettingsScopeSection: View {
    let store: ViewerSettingsStore
    @State private var pendingWidening: Widening?

    private struct Widening {
        let target: ViewerSettingsStore.EditLevel
        let removals: ViewerSettingsStore.WideningRemovals
    }

    private var isFolder: Bool {
        if case .folder? = store.activeGroupScope { return true }
        return false
    }

    var body: some View {
        if store.canKeepActiveBookSettings {
            let level = store.activeEditLevel
            let hasChanges = store.activeLevelHasChanges
            Section {
                Picker("적용 범위", selection: Binding(
                    get: { store.activeEditLevel },
                    set: { choice in
                        if let removals = store.wideningRemovals(to: choice) {
                            pendingWidening = Widening(target: choice, removals: removals)
                        } else {
                            store.setActiveEditLevel(choice, keepingChanges: false)
                        }
                    }
                )) {
                    Text("모든 책").tag(ViewerSettingsStore.EditLevel.allBooks)
                    if store.activeGroupScope != nil {
                        Text(isFolder ? LocalizedStringKey("이 폴더") : LocalizedStringKey("이 시리즈"))
                            .tag(ViewerSettingsStore.EditLevel.group)
                    }
                    Text("이 책만").tag(ViewerSettingsStore.EditLevel.book)
                }
                .pickerStyle(.segmented)
                if level != .allBooks {
                    Button("기본값 사용") {
                        store.resetActiveLevel()
                        announce(String(localized: "바꾼 설정을 지웠어요."))
                    }
                    .disabled(!hasChanges)
                    Button(saveTitle(level)) {
                        store.saveActiveLevelAsDefaults()
                        announce(String(localized: "모든 책의 기본값으로 저장했어요."))
                    }
                    .disabled(!hasChanges)
                }
            } footer: {
                switch level {
                case .book:
                    Text("테마, 글자, 레이아웃은 이 책에만 적용돼요. 넘김, 메뉴, 낭독 설정은 모든 책에 함께 적용돼요.")
                case .group where isFolder:
                    Text("테마, 글자, 레이아웃은 이 폴더에서 시리즈가 없는 책에 적용돼요. 넘김, 메뉴, 낭독 설정은 모든 책에 함께 적용돼요.")
                case .group:
                    Text("테마, 글자, 레이아웃은 이 시리즈의 모든 책에 적용돼요. 넘김, 메뉴, 낭독 설정은 모든 책에 함께 적용돼요.")
                case .allBooks:
                    Text("여기서 바꾸는 설정은 모든 책에 적용돼요.")
                }
            }
            .confirmationDialog(
                "바꾼 설정을 어떻게 할까요?",
                isPresented: Binding(get: { pendingWidening != nil }, set: { if !$0 { pendingWidening = nil } }),
                titleVisibility: .visible, presenting: pendingWidening
            ) { widening in
                wideningButtons(widening)
            } message: { widening in
                wideningMessage(widening)
            }
        }
    }

    @ViewBuilder
    private func wideningButtons(_ widening: Widening) -> some View {
        let target = widening.target
        switch (widening.removals.book, widening.removals.group) {
        case (true, true):
            Button(grouped(series: "이 책과 이 시리즈 설정을 기본값으로 옮기기", folder: "이 책과 이 폴더 설정을 기본값으로 옮기기")) {
                store.setActiveEditLevel(target, keepingChanges: true)
            }
            Button(grouped(series: "이 책 설정만 지우고 이 시리즈 설정은 유지", folder: "이 책 설정만 지우고 이 폴더 설정은 유지")) {
                store.setActiveEditLevel(.group, keepingChanges: false)
            }
            Button(grouped(series: "이 책과 이 시리즈 설정 지우기", folder: "이 책과 이 폴더 설정 지우기"), role: .destructive) {
                store.setActiveEditLevel(target, keepingChanges: false)
            }
        case (false, true):
            Button(grouped(series: "이 시리즈 설정을 기본값으로 옮기기", folder: "이 폴더 설정을 기본값으로 옮기기")) {
                store.setActiveEditLevel(target, keepingChanges: true)
            }
            Button(grouped(series: "이 시리즈 설정 지우기", folder: "이 폴더 설정 지우기"), role: .destructive) {
                store.setActiveEditLevel(target, keepingChanges: false)
            }
        case (_, false):
            Button(target == .group
                   ? (grouped(series: "이 책 설정을 이 시리즈 설정으로 옮기기", folder: "이 책 설정을 이 폴더 설정으로 옮기기"))
                   : LocalizedStringKey("이 책 설정을 기본값으로 옮기기")) {
                store.setActiveEditLevel(target, keepingChanges: true)
            }
            Button("이 책 설정 지우기", role: .destructive) { store.setActiveEditLevel(target, keepingChanges: false) }
        }
        Button("취소", role: .cancel) {}
    }

    private func wideningMessage(_ widening: Widening) -> Text {
        if widening.removals.group && widening.removals.book {
            return Text(grouped(series: "이 책 설정과 이 시리즈 설정을 함께 바꿔요. 이 시리즈 설정은 이 시리즈의 다른 책에도 적용되고 있어서, 지우면 그 책들도 바뀌어요.", folder: "이 책 설정과 이 폴더 설정을 함께 바꿔요. 이 폴더 설정은 이 폴더에서 시리즈가 없는 다른 책에도 적용되고 있어서, 지우면 그 책들도 바뀌어요."))
        }
        if widening.removals.group {
            return Text(grouped(series: "이 시리즈 설정은 이 시리즈의 다른 책에도 적용되고 있어요. 기본값으로 옮기면 모든 책이, 지우면 이 시리즈의 모든 책이 바뀌어요.", folder: "이 폴더 설정은 이 폴더에서 시리즈가 없는 다른 책에도 적용되고 있어요. 기본값으로 옮기면 모든 책이, 지우면 그 책들이 함께 바뀌어요."))
        }
        if widening.target == .group {
            return Text(grouped(series: "이 책 설정을 이 시리즈 설정으로 옮기면 이 시리즈의 다른 책에도 적용돼요. 지우면 이 책만 바뀌어요.", folder: "이 책 설정을 이 폴더 설정으로 옮기면 이 폴더에서 시리즈가 없는 다른 책에도 적용돼요. 지우면 이 책만 바뀌어요."))
        }
        return Text("이 책 설정을 기본값으로 옮기면 모든 책이 바뀌고, 지우면 이 책만 바뀌어요.")
    }

    private func grouped(series: LocalizedStringKey, folder: LocalizedStringKey) -> LocalizedStringKey {
        isFolder ? folder : series
    }

    private func saveTitle(_ level: ViewerSettingsStore.EditLevel) -> LocalizedStringKey {
        switch level {
        case .group: return isFolder ? "이 폴더 설정을 기본값으로 저장" : "이 시리즈 설정을 기본값으로 저장"
        case .book, .allBooks: return "이 책 설정을 기본값으로 저장"
        }
    }

    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

extension Color {
    init(readerRGB rgb: UInt32) {
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }

    var readerRGB: UInt32? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return byte(red) << 16 | byte(green) << 8 | byte(blue)
    }
}

extension CustomThemeColors {
    var palette: ReaderPalette { .custom(backgroundRGB: backgroundRGB, textRGB: textRGB) }

    var contrastRatio: Double { ReaderPaletteMath.contrastRatio(backgroundRGB, textRGB) }
}

extension ReadingPreset {
    var palette: ReaderPalette { theme.palette(custom: customColors) }

    var localizedDisplayName: String {
        guard isBuiltIn else { return name }
        switch name {
        case "문단 산책": return String(localized: "문단 산책")
        case "잉크 정원": return String(localized: "잉크 정원")
        case "새벽 안개": return String(localized: "새벽 안개")
        case "선명한 활자": return String(localized: "선명한 활자")
        default: return name
        }
    }

    var summary: String {
        let size = text.fontSize.formatted(.number.precision(.fractionLength(0...1)))
        let lineHeight = text.lineHeightMultiple.formatted(.number.precision(.fractionLength(1)))
        return String(localized: "테마: \(theme.koreanName), 글자: \(size) pt, 행 높이: \(lineHeight)배")
    }
}

@MainActor
struct ReadingPresetChip: View {
    let preset: ReadingPreset
    let selected: Bool
    let action: () -> Void

    var body: some View {
        let palette = preset.palette
        Button(action: action) {
            VStack(spacing: ReadingSpacing.tight) {
                HStack(spacing: 3) {
                    Text(verbatim: "가")
                        .font(.system(size: CGFloat(min(max(preset.text.fontSize * 0.8, 13), 22)), weight: .medium,
                                      design: preset.text.fontStyle.fontDesign))
                        .foregroundStyle(palette.text)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                    }
                }
                Text(verbatim: preset.localizedDisplayName)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? palette.text : palette.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 72, minHeight: 60)
            .padding(.horizontal, ReadingSpacing.compact)
            .background(palette.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? palette.accent : palette.chromeBorder, lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: preset.localizedDisplayName))
        .accessibilityValue(Text(verbatim: preset.summary))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("테마와 글자 설정을 이 프리셋으로 바꿔요.")
    }
}

@MainActor
struct ReadingPresetManager: View {
    @Bindable var store: ViewerSettingsStore
    @State private var renamingID: UUID?
    @State private var draftName = ""

    var body: some View {
        Form {
            Section {
                ForEach(store.value.userPresets) { preset in
                    row(preset)
                }
                .onDelete { store.value.userPresets.remove(atOffsets: $0) }
                .onMove { store.value.userPresets.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text("눌러서 적용해요. 왼쪽으로 밀면 삭제하고, 오른쪽으로 밀거나 길게 누르면 이름을 바꿀 수 있어요.")
            }
        }
        .navigationTitle("내 프리셋")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .alert("이름 바꾸기", isPresented: Binding(
            get: { renamingID != nil },
            set: { if !$0 { renamingID = nil } }
        )) {
            TextField("프리셋 이름", text: $draftName)
            Button("저장") { rename() }
            Button("취소", role: .cancel) { renamingID = nil }
        }
    }

    private func row(_ preset: ReadingPreset) -> some View {
        let palette = preset.palette
        let selected = preset.matches(store.value)
        return Button {
            store.value = preset.applied(to: store.value)
            UIAccessibility.post(notification: .announcement, argument: String(localized: "\(preset.name) 프리셋을 적용했어요."))
        } label: {
            HStack(spacing: ReadingSpacing.item) {
                Text(verbatim: "가")
                    .font(.headline)
                    .foregroundStyle(palette.text)
                    .frame(width: 36, height: 36)
                    .background(palette.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.chromeBorder)
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: preset.name).foregroundStyle(.primary)
                    Text(verbatim: preset.summary).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("이 프리셋을 적용해요.")
        .swipeActions(edge: .leading) {
            Button("이름 바꾸기") { beginRename(preset) }.tint(.blue)
        }
        .contextMenu {
            Button { beginRename(preset) } label: { Label("이름 바꾸기", systemImage: "pencil") }
            Button(role: .destructive) {
                store.value.userPresets.removeAll { $0.id == preset.id }
            } label: {
                Label("삭제", systemImage: "trash")
            }
        }
        .accessibilityAction(named: "이름 바꾸기") { beginRename(preset) }
    }

    private func beginRename(_ preset: ReadingPreset) {
        draftName = preset.name
        renamingID = preset.id
    }

    private func rename() {
        guard let id = renamingID, let index = store.value.userPresets.firstIndex(where: { $0.id == id }) else { return }
        store.value.userPresets[index].name = draftName
        renamingID = nil
    }
}

@MainActor
struct CustomThemeColorEditor: View {
    @Bindable var store: ViewerSettingsStore
    var slot: ReaderThemeSlot = .light
    @State private var backgroundDraft = ""
    @State private var textDraft = ""
    @State private var invalidField: Field?

    enum Field { case background, text }

    private struct Swatch: Identifiable {
        let name: String
        let background: UInt32
        let text: UInt32
        var id: String { name }
    }

    private static let swatches: [Swatch] = [
        Swatch(name: "미색", background: 0xF6F1E1, text: 0x2E2A24),
        Swatch(name: "회색", background: 0xE6E6E6, text: 0x1F1F1F),
        Swatch(name: "연두", background: 0xE3EDD8, text: 0x24331C),
        Swatch(name: "하늘", background: 0xE1ECF4, text: 0x1D2C3A),
        Swatch(name: "연분홍", background: 0xF8E8E8, text: 0x3B2424),
        Swatch(name: "남색", background: 0x1B2333, text: 0xE7E2D3),
        Swatch(name: "짙은 녹색", background: 0x15261E, text: 0xD6E6D2),
        Swatch(name: "호박색", background: 0x000000, text: 0xFFB000),
    ]

    private var colors: CustomThemeColors { store.value[keyPath: slot.colors] }

    var body: some View {
        Form {
            CustomThemePreview(colors: colors)
            pickerSection
            swatchSection
            SavedThemePaletteSection(store: store, slot: slot)
            actionSection
        }
        .navigationTitle("직접 지정 색 편집")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: colors, initial: true) { _, colors in
            backgroundDraft = colors.backgroundHex
            textDraft = colors.textHex
            invalidField = nil
        }
    }

    private var pickerSection: some View {
        Section {
            ColorPicker("배경색", selection: colorBinding(.background), supportsOpacity: false)
            hexField("배경색 코드", text: $backgroundDraft, field: .background)
            ColorPicker("글자색", selection: colorBinding(.text), supportsOpacity: false)
            hexField("글자색 코드", text: $textDraft, field: .text)
        } header: {
            Text("색 고르기")
        } footer: {
            if invalidField != nil {
                Text("색 코드는 #RRGGBB처럼 16진수 6자리(또는 3자리)로 적어 주세요.")
                    .foregroundStyle(.red)
            } else {
                contrastFooter
            }
        }
    }

    @ViewBuilder
    private var contrastFooter: some View {
        let ratio = colors.contrastRatio
        let formatted = ratio.formatted(.number.precision(.fractionLength(1)))
        if ratio < 3 {
            Label("명암 대비 \(formatted):1 — 대비가 매우 낮아 글자를 알아보기 어려워요. 4.5:1 이상을 권장해요.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        } else if ratio < ReaderPaletteMath.minimumTextContrast {
            Label("명암 대비 \(formatted):1 — 대비가 낮아 오래 읽기 힘들 수 있어요. 4.5:1 이상을 권장해요.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        } else {
            Text("명암 대비 \(formatted):1 — 읽기에 충분해요.")
        }
    }

    private func hexField(_ title: LocalizedStringKey, text: Binding<String>, field: Field) -> some View {
        LabeledContent(title) {
            TextField("#RRGGBB", text: text)
                .font(.body.monospaced())
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { commit(text.wrappedValue, field: field) }
        }
        .accessibilityHint("16진수 색 코드를 적고 완료를 누르면 적용돼요.")
    }

    private var swatchSection: some View {
        Section("추천 색 조합") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: ReadingSpacing.compact)],
                      spacing: ReadingSpacing.compact) {
                ForEach(Self.swatches) { swatch in
                    swatchButton(swatch)
                }
            }
            .padding(.vertical, ReadingSpacing.tight)
        }
    }

    private func swatchButton(_ swatch: Swatch) -> some View {
        let selected = colors.backgroundRGB == swatch.background && colors.textRGB == swatch.text
        return Button {
            update(CustomThemeColors(backgroundRGB: swatch.background, textRGB: swatch.text))
        } label: {
            VStack(spacing: 2) {
                Text(verbatim: "가").font(.headline)
                Text(LocalizedStringKey(swatch.name)).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(Color(readerRGB: swatch.text))
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Color(readerRGB: swatch.background), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(swatch.name)))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("배경색과 글자색을 이 조합으로 바꿔요.")
    }

    private var actionSection: some View {
        Section {
            Button("배경색과 글자색 맞바꾸기") {
                update(CustomThemeColors(backgroundHex: colors.textHex, textHex: colors.backgroundHex))
            }
            Button("기본 색으로 되돌리기") { update(.default) }
                .disabled(colors == .default)
        }
    }

    private func colorBinding(_ field: Field) -> Binding<Color> {
        Binding(
            get: { Color(readerRGB: field == .background ? colors.backgroundRGB : colors.textRGB) },
            set: { color in
                guard let rgb = color.readerRGB else { return }
                var next = colors
                if field == .background { next.backgroundHex = CustomThemeColors.hex(rgb) } else { next.textHex = CustomThemeColors.hex(rgb) }
                update(next)
            }
        )
    }

    private func commit(_ text: String, field: Field) {
        guard let hex = CustomThemeColors.normalizedHex(text) else {
            invalidField = field
            return
        }
        invalidField = nil
        var next = colors
        if field == .background { next.backgroundHex = hex } else { next.textHex = hex }
        update(next)
    }

    private func update(_ colors: CustomThemeColors) {
        var value = store.value
        value.selectCustom(colors, in: slot)
        store.value = value
    }
}

@MainActor
private struct CustomThemePreview: View {
    let colors: CustomThemeColors

    var body: some View {
        let palette = colors.palette
        Section("미리보기") {
            VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                Text("창밖으로 천천히 \(Text("어스름").foregroundStyle(palette.accent))이 내려앉았어요.")
                    .foregroundStyle(palette.text)
                Text("책장 넘기는 소리만 조용히 방 안을 채웠어요.")
                    .foregroundStyle(palette.text)
                    .padding(.horizontal, 2)
                    .background(palette.highlight, in: RoundedRectangle(cornerRadius: 3))
                Text("12 / 340쪽 · 4%")
                    .font(ReadingTypography.statusFooter.monospacedDigit())
                    .foregroundStyle(palette.footerText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ReadingSpacing.gutter)
            .background(palette.background)
            .listRowInsets(EdgeInsets())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("직접 지정 색 미리보기")
            .accessibilityValue(Text("배경 \(colors.backgroundHex), 글자 \(colors.textHex)"))
        }
    }
}

@MainActor
struct ReaderTapZoneSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        let layout = store.value.reader.tapZoneLayout
        Section {
            TapZoneLayoutPicker(selection: $store.value.reader.tapZoneLayout, reversed: store.value.reader.reverseTapZones)
            Toggle(layout.reversalLabel, isOn: $store.value.reader.reverseTapZones)
                .disabled(layout == .allNext)
                .accessibilityHint("이전 쪽과 다음 쪽으로 넘기는 영역을 서로 바꿔요.")
        } header: {
            Text("탭 영역")
        } footer: {
            Text(layout.helpText)
        }
    }
}

@MainActor
private struct TapZoneLayoutPicker: View {
    @Binding var selection: ViewerSettings.ReaderBehavior.TapZoneLayout
    let reversed: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: ReadingSpacing.compact))
                : AnyLayout(HStackLayout(spacing: ReadingSpacing.compact))
            ViewThatFits(in: .horizontal) {
                layout {
                    options
                }
                VStack(spacing: ReadingSpacing.compact) {
                    options
                }
            }
            TapZoneLegend()
        }
        .padding(.vertical, ReadingSpacing.tight)
    }

    private var options: some View {
        ForEach(ViewerSettings.ReaderBehavior.TapZoneLayout.allCases, id: \.self) { option in
            optionButton(option)
        }
    }

    private func optionButton(_ option: ViewerSettings.ReaderBehavior.TapZoneLayout) -> some View {
        let selected = selection == option
        return Button {
            selection = option
        } label: {
            VStack(spacing: ReadingSpacing.tight) {
                TapZoneMiniMap(layout: option, reversed: reversed)
                    .frame(width: 48, height: 72)
                    .accessibilityHidden(true)
                Text(option.koreanName)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
            .padding(ReadingSpacing.compact)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.koreanName)
        .accessibilityValue(Text(option.helpText))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private enum TapZoneColors {
    static let previous = Color.orange.opacity(0.6)
    static let next = Color.accentColor.opacity(0.6)
    static let menu = Color.secondary.opacity(0.18)

    static func color(for action: ReaderTapAction) -> Color {
        switch action {
        case .previous: return previous
        case .next: return next
        case .toggleChrome: return menu
        }
    }
}

@MainActor
private struct TapZoneMiniMap: View {
    private static let columns = 30
    private static let rows = 50

    let layout: ViewerSettings.ReaderBehavior.TapZoneLayout
    let reversed: Bool

    var body: some View {
        let layout = layout, reversed = reversed, columns = Self.columns, rows = Self.rows
        Canvas { context, size in
            if layout == .diagonal {
                drawDiagonal(in: context, size: size, reversed: reversed)
                return
            }
            let cellWidth = size.width / CGFloat(columns)
            let cellHeight = size.height / CGFloat(rows)
            for row in 0..<rows {
                let y = (Double(row) + 0.5) / Double(rows)
                var runStart = 0
                var runAction = layout.action(x: 0.5 / Double(columns), y: y, reversed: reversed)
                for column in 1...columns {
                    let action = column < columns
                        ? layout.action(x: (Double(column) + 0.5) / Double(columns), y: y, reversed: reversed)
                        : nil
                    guard action != runAction else { continue }
                    let rect = CGRect(
                        x: CGFloat(runStart) * cellWidth, y: CGFloat(row) * cellHeight,
                        width: CGFloat(column - runStart) * cellWidth, height: cellHeight + 0.5
                    )
                    context.fill(Path(rect), with: .color(TapZoneColors.color(for: runAction)))
                    if let action {
                        runStart = column
                        runAction = action
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1)
        }
    }

    nonisolated private func drawDiagonal(in context: GraphicsContext, size: CGSize, reversed: Bool) {
        let previous = TapZoneColors.color(for: reversed ? .next : .previous)
        let next = TapZoneColors.color(for: reversed ? .previous : .next)
        let width = size.width
        let height = size.height
        let x = ViewerSettings.ReaderBehavior.TapZoneLayout.centerBoxX
        let y = ViewerSettings.ReaderBehavior.TapZoneLayout.centerBoxY
        let center = CGRect(
            x: width * CGFloat(x.lowerBound), y: height * CGFloat(y.lowerBound),
            width: width * CGFloat(x.upperBound - x.lowerBound), height: height * CGFloat(y.upperBound - y.lowerBound)
        )
        var upper = Path()
        upper.move(to: .zero)
        upper.addLine(to: CGPoint(x: width, y: 0))
        upper.addLine(to: CGPoint(x: 0, y: height))
        upper.closeSubpath()
        var lower = Path()
        lower.move(to: CGPoint(x: width, y: 0))
        lower.addLine(to: CGPoint(x: width, y: height))
        lower.addLine(to: CGPoint(x: 0, y: height))
        lower.closeSubpath()
        let outside = Path {
            $0.addRect(CGRect(origin: .zero, size: size))
            $0.addRect(center)
        }
        var zones = context
        zones.clip(to: outside, style: FillStyle(eoFill: true))
        zones.fill(upper, with: .color(previous))
        zones.fill(lower, with: .color(next))
        context.fill(Path(center), with: .color(TapZoneColors.menu))
    }
}

@MainActor
private struct TapZoneLegend: View {
    var body: some View {
        HStack(spacing: ReadingSpacing.item) {
            item("이전 쪽", color: TapZoneColors.previous)
            item("다음 쪽", color: TapZoneColors.next)
            item("메뉴", color: TapZoneColors.menu)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func item(_ title: LocalizedStringKey, color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 12, height: 12)
            Text(title)
        }
    }
}

extension ViewerSettings.ReaderBehavior.TapZoneLayout {
    var reversalLabel: LocalizedStringKey {
        switch self {
        case .leftRight, .allNext: "좌우 탭 반전"
        case .topBottom: "위아래 탭 반전"
        case .diagonal: "대각선 탭 반전"
        }
    }

    var koreanName: String {
        switch self {
        case .leftRight: return String(localized: "좌우 나눔")
        case .topBottom: return String(localized: "위아래 나눔")
        case .diagonal: return String(localized: "대각선")
        case .allNext: return String(localized: "다음 쪽 전용")
        }
    }

    var helpText: String {
        switch self {
        case .leftRight:
            return String(localized: "가운데를 누르면 메뉴가 나타나거나 숨어요. 왼쪽은 이전 쪽, 오른쪽과 아래쪽은 다음 쪽이에요.")
        case .topBottom:
            return String(localized: "가운데를 누르면 메뉴가 나타나거나 숨어요. 화면 위쪽 절반은 이전 쪽, 아래쪽 절반은 다음 쪽이에요.")
        case .diagonal:
            return String(localized: "가운데를 누르면 메뉴가 나타나거나 숨어요. 왼쪽 위는 이전 쪽, 오른쪽 아래는 다음 쪽이에요.")
        case .allNext:
            return String(localized: "가운데를 누르면 메뉴가 나타나거나 숨어요. 나머지 어디를 눌러도 다음 쪽으로 넘어가요.")
        }
    }
}
