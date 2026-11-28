import DesignSystem
import SwiftUI
import TextEngine

@MainActor
struct TextContentsSheet: View {
    let contents: TextViewerViewModel.Contents
    let byteOffset: UInt64
    /// `re:` rules the detector dropped for being too slow.
    var slowRules: [String] = []
    /// The listed contents are from the previous rules while edited rules are scanned.
    var refreshing = false
    let jump: (UInt64) -> Void
    @Environment(ViewerSettingsStore.self) private var settings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showsRules = false
    @State private var positionedAtCurrentChapter = false

    private enum RowID { static let rules = "textChapterRules" }

    private var currentChapter: UInt64? {
        guard case .ready(let rows) = contents else { return nil }
        var low = rows.startIndex
        var high = rows.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if rows[mid].byteOffset <= byteOffset { low = mid + 1 } else { high = mid }
        }
        return low > rows.startIndex ? rows[low - 1].id : nil
    }

    var body: some View {
        let current = currentChapter
        ScrollViewReader { proxy in
            List {
                if showsRules { rulesEditor.id(RowID.rules) }
                ruleStatusRows
                contentsRows(current: current)
            }
            .onChange(of: current, initial: true) { _, current in
                guard !showsRules, !positionedAtCurrentChapter, let current else { return }
                positionedAtCurrentChapter = true
                proxy.scrollTo(current, anchor: .center)
            }
            .onChange(of: showsRules) { _, shown in
                if shown { proxy.scrollTo(RowID.rules, anchor: .top) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("감지 규칙") { showsRules.toggle() }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityValue(showsRules ? "펼쳐짐" : "접힘")
            }
        }
    }

    private var rulesEditor: some View {
        @Bindable var store = settings
        return TextChapterKeywordsEditor(keywords: $store.value.text.chapterKeywords)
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
    private func contentsRows(current: UInt64?) -> some View {
        switch contents {
        case .loading:
            ProgressView("목차를 찾는 중…")
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                .listRowSeparator(.hidden)
        case .ready(let rows) where !rows.isEmpty:
            ForEach(rows) { row in
                chapterRow(row, isCurrent: row.id == current)
                    .id(row.id)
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
                    Image(systemName: "book")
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
    private static let examples = ["Scene", "★", #"re:^ACT\s+"#]

    init(keywords: Binding<String>) {
        _keywords = keywords
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text("추가 키워드")
                .font(.subheadline.weight(.semibold))
                .accessibilityHidden(true)
            TextField("추가 키워드", text: $keywords, prompt: Text("장 제목의 시작 부분"), axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityHint("쉼표나 줄바꿈으로 구분해요. re:로 시작하면 정규식이에요.")
            Text("쉼표나 줄바꿈으로 구분 · re:로 시작하면 정규식")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ReadingSpacing.item) { exampleChips }
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) { exampleChips }
            }
        }
    }

    private var exampleChips: some View {
        ForEach(Self.examples, id: \.self) { example in
            Button {
                keywords += keywords.isEmpty || keywords.last?.isNewline == true ? example : "\n" + example
            } label: {
                Text(example)
                    .font(.subheadline)
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .accessibilityLabel("예시 추가: \(example)")
        }
    }
}
