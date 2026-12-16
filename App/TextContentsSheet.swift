import DesignSystem
import Foundation
import SwiftUI
import TextEngine

@MainActor
struct TextContentsSheet: View {
    let bookID: UUID
    let contents: TextViewerViewModel.Contents
    let byteOffset: UInt64
    var slowRules: [String] = []
    var refreshing = false
    let jump: (UInt64) -> Void
    @Environment(ViewerSettingsStore.self) private var settings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsRules = false
    @State private var positionedAtCurrentChapter = false
    @State private var query = ""
    @State private var pendingCurrentScroll = false
    @FocusState private var searchFocused: Bool

    private enum RowID { static let rules = "textChapterRules" }

    private var chapters: [TextChapter] {
        guard case .ready(let rows) = contents else { return [] }
        return rows
    }

    private func currentChapter(in rows: [TextChapter]) -> UInt64? {
        var low = rows.startIndex
        var high = rows.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if rows[mid].byteOffset <= byteOffset { low = mid + 1 } else { high = mid }
        }
        return low > rows.startIndex ? rows[low - 1].id : nil
    }

    var body: some View {
        let rows = chapters
        let current = currentChapter(in: rows)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFiltering = !term.isEmpty
        let visible = isFiltering ? matchingChapters(rows, term: term) : rows
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !rows.isEmpty {
                    contentsControls(total: rows.count, visible: isFiltering ? visible.count : nil,
                                     current: current, proxy: proxy)
                }
                List {
                    if showsRules {
                        rulesEditor.id(RowID.rules)
                        rulesScopeRow
                    }
                    ruleStatusRows
                    contentsRows(visible, current: current)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .onChange(of: current, initial: true) { _, current in
                guard !isFiltering, !showsRules, !positionedAtCurrentChapter, let current else { return }
                positionedAtCurrentChapter = true
                proxy.scrollTo(current, anchor: .center)
            }
            .onChange(of: isFiltering) { _, filtering in
                guard !filtering, pendingCurrentScroll else { return }
                pendingCurrentScroll = false
                if let current { scrollToCurrent(current, proxy: proxy) }
            }
            .onChange(of: showsRules) { _, shown in
                if shown { proxy.scrollTo(RowID.rules, anchor: .top) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("감지 규칙") {
                    withAnimation(FluidMotion.motion(FluidMotion.snappy, reduceMotion: reduceMotion)) {
                        showsRules.toggle()
                    }
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityValue(showsRules ? "펼쳐짐" : "접힘")
            }
        }
    }

    private func matchingChapters(_ rows: [TextChapter], term: String) -> [TextChapter] {
        let number = Int(term.folding(options: .widthInsensitive, locale: .current))
        return rows.enumerated().compactMap { index, row in
            index + 1 == number ||
                row.title.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                locale: .current) != nil ? row : nil
        }
    }

    private func contentsControls(total: Int, visible: Int?, current: UInt64?, proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            HStack(spacing: ReadingSpacing.compact) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("장 제목 또는 번호 검색", text: $query)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("검색어 지우기")
                }
            }
            .padding(.horizontal, ReadingSpacing.item)
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: ReadingSpacing.item))

            ViewThatFits(in: .horizontal) {
                HStack {
                    contentsCount(total: total, visible: visible)
                    Spacer(minLength: ReadingSpacing.item)
                    currentLocationButton(current, isFiltering: visible != nil, proxy: proxy)
                }
                VStack(alignment: .leading, spacing: 0) {
                    contentsCount(total: total, visible: visible)
                    currentLocationButton(current, isFiltering: visible != nil, proxy: proxy)
                }
            }
        }
        .padding(.horizontal, ReadingSpacing.gutter)
    }

    private func contentsCount(total: Int, visible: Int?) -> some View {
        Group {
            if let visible {
                Text("\(visible.formatted()) / \(total.formatted())")
            } else {
                Text("\(total)개 목차")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    @ViewBuilder
    private func currentLocationButton(_ current: UInt64?, isFiltering: Bool, proxy: ScrollViewProxy) -> some View {
        if let current {
            Button {
                searchFocused = false
                if isFiltering {
                    pendingCurrentScroll = true
                    query = ""
                } else {
                    scrollToCurrent(current, proxy: proxy)
                }
            } label: {
                Label("현재 위치", systemImage: "location")
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .contentShape(Rectangle())
            }
        }
    }

    private func scrollToCurrent(_ current: UInt64, proxy: ScrollViewProxy) {
        positionedAtCurrentChapter = true
        withAnimation(FluidMotion.motion(FluidMotion.smooth, reduceMotion: reduceMotion)) {
            proxy.scrollTo(current, anchor: .center)
        }
    }

    private var rulesEditor: some View {
        let bookRules = TextChapterBookRules.shared
        let id = bookID
        let defaultRules = settings.value.text.chapterKeywords
        return TextChapterKeywordsEditor(keywords: Binding(
            get: { bookRules.effectiveRules(for: id, default: defaultRules) },
            set: { bookRules.setRules($0, for: id, default: defaultRules) }
        ))
    }

    private var rulesScopeRow: some View {
        let bookRules = TextChapterBookRules.shared
        let ownsRules = bookRules.rules(for: bookID) != nil
        return VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Group {
                if ownsRules {
                    Text("이 책은 자기 규칙을 써요. 다른 책에는 영향이 없어요.")
                } else {
                    Text("여기서 적용한 규칙은 이 책에만 쓰여요. 다른 책은 보기 설정의 기본 규칙을 따라요.")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if ownsRules {
                Button("기본 규칙 따르기") { bookRules.setRules(nil, for: bookID) }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityHint("이 책의 규칙을 지우고 보기 설정의 기본 규칙으로 목차를 다시 찾아요.")
            }
        }
    }

    @ViewBuilder
    private var ruleStatusRows: some View {
        ForEach(slowRules, id: \.self) { rule in
            Label {
                Text("규칙 '\(rule)'이(가) 너무 느려 제외했어요")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            .font(.footnote)
            .frame(minHeight: ReadingSpacing.minTouchTarget)
        }
        if refreshing {
            HStack(spacing: ReadingSpacing.item) {
                ProgressView()
                Text("바뀐 규칙으로 목차를 다시 찾는 중…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .accessibilityElement(children: .combine)
            .listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func contentsRows(_ visible: [TextChapter], current: UInt64?) -> some View {
        switch contents {
        case .loading:
            ProgressView("목차를 찾는 중…")
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                .listRowSeparator(.hidden)
        case .ready(let rows) where !rows.isEmpty:
            if visible.isEmpty {
                emptyState("일치하는 목차가 없어요", "검색어를 바꾸거나 지워 보세요.")
            } else {
                ForEach(visible) { row in
                    chapterRow(row, isCurrent: row.id == current)
                        .id(row.id)
                }
            }
        case .ready:
            emptyState("목차가 없어요", "장 제목을 찾지 못했어요. 감지 규칙을 추가해 보세요.")
        case .failed:
            emptyState("목차를 열 수 없어요", "문서는 계속 읽을 수 있어요.")
        case .disabled:
            emptyState("목차 자동 감지가 꺼져 있어요",
                       "보기 설정에서 ‘텍스트 목차 자동 감지’를 켜면 장 제목을 찾아 목차를 만들어요. 책갈피는 그대로 쓸 수 있어요.")
        }
    }

    private func emptyState(_ title: LocalizedStringKey, _ message: LocalizedStringKey) -> some View {
        EmptyState(title: title, message: message, systemImage: "list.bullet.indent")
            .padding(.vertical, ReadingSpacing.gutter)
            .listRowSeparator(.hidden)
    }

    private func chapterRow(_ row: TextChapter, isCurrent: Bool) -> some View {
        let accessible = dynamicTypeSize.isAccessibilitySize
        let indent = accessible ? ReadingSpacing.tight * 2 : ReadingSpacing.item
        return Button { jump(row.byteOffset) } label: {
            HStack(alignment: .firstTextBaseline, spacing: ReadingSpacing.item) {
                Text(row.title)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .foregroundStyle(ReadingColor.text)
                    .multilineTextAlignment(.leading)
                    .lineLimit(accessible ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if isCurrent {
                    Image(systemName: "circle.fill")
                        .font(.caption2)
                        .foregroundStyle(ReadingColor.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, CGFloat(min(row.depth, accessible ? 3 : 5)) * indent)
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityHint("눌러서 이 장으로 이동해요.")
    }
}

@MainActor
struct TextChapterKeywordsEditor: View {
    @Binding private var keywords: String
    @State private var draft: String
    @State private var pastedHeading = ""
    @State private var formatResult: FormatResult?
    @AppStorage("text.chapterRuleHistory") private var history = TextChapterRuleHistory()

    private static let numberedVariants: [TextChapterRulePreset] = [
        .numberDot, .numberDotExceptPeriodEnd, .numberDotWithPartNumber,
    ]

    private enum FormatResult {
        case added(partly: Bool), builtIn, builtInWhenSetApart, unrecognized
    }

    init(keywords: Binding<String>) {
        _keywords = keywords
        _draft = State(initialValue: keywords.wrappedValue)
    }

    private var hasChanges: Bool { draft != keywords }

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.item) {
            presets
            Divider()
            formatFinder
            Divider()
            directInput
            if !history.entries.isEmpty {
                Divider()
                recentRules
            }
            applyBar
        }
        .onChange(of: keywords) { old, new in
            if draft == old { draft = new }
        }
    }

    private var presets: some View {
        let entries = TextChapterRules.entries(in: draft)
        return VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            groupTitle("자주 쓰는 형식")
            HStack(spacing: ReadingSpacing.item) {
                presetLabel(Text("12. 장 제목"), detail: "번호와 마침표로 시작하는 줄")
                Spacer(minLength: 0)
                Picker("12. 장 제목", selection: numberedSelection(entries)) {
                    Text("끄기").tag(TextChapterRulePreset?.none)
                    Text("모든 줄").tag(TextChapterRulePreset?.some(.numberDot))
                    Text("마침표 끝 빼기").tag(TextChapterRulePreset?.some(.numberDotExceptPeriodEnd))
                    Text("괄호 번호 끝만").tag(TextChapterRulePreset?.some(.numberDotWithPartNumber))
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            Text("본문에 ‘1. …’ 같은 번호 목록이 섞이면 ‘마침표 끝 빼기’를 고르세요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            presetToggle(.bracketedNumber, entries: entries, sample: Text("[12] 장 제목"), detail: "대괄호 번호로 시작하는 줄")
            presetToggle(.hashNumber, entries: entries, sample: Text("#12 장 제목"), detail: "# 뒤에 번호가 붙은 줄")
            presetToggle(.numberOnly, entries: entries, sample: Text(verbatim: "12"), detail: "번호만 있는 줄")
        }
    }

    private func numberedSelection(_ entries: [String]) -> Binding<TextChapterRulePreset?> {
        Binding(
            get: { Self.numberedVariants.first { entries.contains($0.rule) } },
            set: { chosen in
                draft = TextChapterRules.editing(
                    draft, adding: chosen.map { [$0.rule] } ?? [], removing: Self.numberedVariants.map(\.rule)
                )
            }
        )
    }

    private func presetToggle(
        _ preset: TextChapterRulePreset, entries: [String], sample: Text, detail: LocalizedStringKey
    ) -> some View {
        Toggle(isOn: Binding(
            get: { entries.contains(preset.rule) },
            set: { on in
                draft = TextChapterRules.editing(draft, adding: on ? [preset.rule] : [], removing: on ? [] : [preset.rule])
            }
        )) {
            presetLabel(sample, detail: detail)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
    }

    private func presetLabel(_ sample: Text, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            sample
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var formatFinder: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            groupTitle("장 제목으로 형식 찾기")
            TextField(
                "장 제목 붙여넣기", text: $pastedHeading,
                prompt: Text("책에 있는 장 제목을 그대로 붙여넣으세요"), axis: .vertical
            )
            .lineLimit(1...3)
            .textFieldStyle(.roundedBorder)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityHint("여러 장 제목을 줄마다 하나씩 넣어도 돼요.")
            Button("형식 찾기", action: findFormat)
                .buttonStyle(.bordered)
                .disabled(pastedHeading.allSatisfy(\.isWhitespace))
                .frame(minHeight: ReadingSpacing.minTouchTarget)
            if let formatResult {
                Text(message(for: formatResult))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: pastedHeading) { formatResult = nil }
    }

    private func findFormat() {
        var rules: [String] = []
        var builtIn = false
        var setApart = false
        var unrecognized = false
        for line in pastedHeading.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
            switch TextChapterRules.suggestion(forHeading: String(line)) {
            case .rule(let rule):
                if !rules.contains(rule) { rules.append(rule) }
            case .builtIn:
                builtIn = true
            case .builtInWhenSetApart:
                setApart = true
            case .unrecognized:
                unrecognized = true
            }
        }
        guard !rules.isEmpty else {
            if unrecognized || !(builtIn || setApart) {
                formatResult = .unrecognized
            } else {
                formatResult = setApart ? .builtInWhenSetApart : .builtIn
            }
            return
        }
        if rules.contains(TextChapterRulePreset.numberDot.rule) {
            rules.removeAll { $0 == TextChapterRulePreset.numberDotExceptPeriodEnd.rule }
        }
        let numbered = Self.numberedVariants.map(\.rule)
        let replaced = rules.contains { numbered.contains($0) } ? numbered.filter { !rules.contains($0) } : []
        draft = TextChapterRules.editing(draft, adding: rules, removing: replaced)
        formatResult = .added(partly: unrecognized || setApart)
    }

    private func message(for result: FormatResult) -> LocalizedStringKey {
        switch result {
        case .added(partly: false): return "규칙에 넣었어요. ‘적용’을 눌러야 목차에 반영돼요."
        case .added(partly: true): return "알아낸 형식만 규칙에 넣었어요. ‘적용’을 눌러야 목차에 반영돼요."
        case .builtIn: return "이 형식은 규칙 없이도 자동으로 찾아요."
        case .builtInWhenSetApart:
            return "보통 자동으로 찾지만, 앞뒤 줄에 따라 빠질 수 있어요. 빠지면 아래에 장 제목의 시작 부분을 직접 적어 보세요."
        case .unrecognized: return "번호나 기호가 없어 형식을 알 수 없어요. 아래에 장 제목의 시작 부분을 직접 적어 보세요."
        }
    }

    private var directInput: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            groupTitle("직접 입력")
            TextField("직접 입력", text: $draft, prompt: Text("장 제목의 시작 부분"), axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityHint("쉼표나 줄바꿈으로 구분해요. re:로 시작하면 정규식이에요.")
            Text("쉼표나 줄바꿈으로 구분 · re:로 시작하면 정규식")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var applyBar: some View {
        HStack(spacing: ReadingSpacing.item) {
            Spacer(minLength: 0)
            if hasChanges {
                Button("변경 취소") { draft = keywords }
                    .buttonStyle(.borderless)
            }
            Button("적용") { apply(draft) }
                .buttonStyle(.borderedProminent)
                .disabled(!hasChanges)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
    }

    private var recentRules: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            groupTitle("최근 적용한 규칙")
            ForEach(history.entries, id: \.self) { entry in
                let summary = TextChapterRules.entries(in: entry).joined(separator: ", ")
                let name = summary.isEmpty ? String(localized: "규칙 없음") : summary
                HStack(spacing: ReadingSpacing.item) {
                    Text(verbatim: name)
                        .font(.footnote)
                        .fontDesign(summary.isEmpty ? .default : .monospaced)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("되돌리기") { draft = entry }
                        .buttonStyle(.borderless)
                        .disabled(draft == entry)
                        .accessibilityLabel(Text("되돌리기: \(name)"))
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
        }
    }

    private func groupTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func apply(_ rules: String) {
        let previous = keywords
        keywords = rules
        draft = keywords
        history.record(replacing: previous, with: keywords)
    }
}
