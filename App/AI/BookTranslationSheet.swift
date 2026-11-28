import DesignSystem
import ReaderAIKit
import SwiftUI
#if canImport(Translation)
import Translation
#endif

extension View {
    /// Presents the translation of the reading position as a half-height sheet over the reader
    /// (the page stays visible above it). `source` is read when the sheet opens.
    func bookTranslation(isPresented: Binding<Bool>, source: @escaping @MainActor () -> BookTranslationSource?) -> some View {
        modifier(BookTranslationModifier(isPresented: isPresented, source: source))
    }
}

extension BookTranslationSource {
    @MainActor
    static func text(_ model: TextViewerViewModel) -> BookTranslationSource {
        let book = model.selection.book
        return BookTranslationSource(bookID: book.id, isSecretVault: book.isSecretVault, title: book.title) { [weak model] budget in
            model?.translationParagraphs(maxCharacters: budget) ?? []
        }
    }

    @MainActor
    static func epub(_ model: EPUBViewerViewModel) -> BookTranslationSource {
        let book = model.selection.book
        return BookTranslationSource(bookID: book.id, isSecretVault: book.isSecretVault, title: book.title) { [weak model] budget in
            await model?.translationParagraphs(maxCharacters: budget) ?? []
        }
    }
}

@MainActor
private struct BookTranslationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let source: @MainActor () -> BookTranslationSource?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            Group {
                if let source = source() {
                    BookTranslationSheet(source: source)
                } else {
                    ContentUnavailableView("번역할 글을 찾지 못했어요", systemImage: "character.bubble")
                }
            }
            .readerSheetChrome { isPresented = false }
            .presentationDetents([.medium, .large])
            // The reader behind stays still: touches there would turn pages away from the translation.
            .presentationBackgroundInteraction(.disabled)
        }
    }
}

/// The reader toolbar entry that opens the translation sheet.
struct BookTranslationButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("번역", systemImage: "character.bubble")
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
        }
        .accessibilityHint("지금 읽는 부분을 번역해 원문과 함께 보여 줘요.")
    }
}

@MainActor
struct BookTranslationSheet: View {
    @State private var service: BookTranslationService
    @State private var showsGlossary = false

    init(source: BookTranslationSource) {
        _service = State(initialValue: BookTranslationService(source: source))
    }

    var body: some View {
        VStack(spacing: 0) {
            BookTranslationHeader(service: service)
            Divider()
            BilingualTranslationList(service: service, layout: AIPreferencesStore.shared.value.translationLayout)
        }
        .navigationTitle("번역")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showsGlossary = true } label: { Label("용어집", systemImage: "book.closed") }
            }
        }
        .sheet(isPresented: $showsGlossary) {
            NavigationStack { TranslationGlossaryEditor(service: service) }
        }
        .appleTranslationHost(service)
        .task { service.start() }
        .onDisappear { service.cancel() }
    }
}

/// Engine, target language, layout and progress.
@MainActor
private struct BookTranslationHeader: View {
    let service: BookTranslationService

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            HStack {
                Label(service.engine.title, systemImage: service.engine == .foundationModels ? "sparkles" : "globe")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                languageMenu
                layoutMenu
            }
            statusLine
        }
        .padding(.horizontal, ReadingSpacing.gutter)
        .padding(.vertical, ReadingSpacing.tight)
    }

    private var languageMenu: some View {
        Menu {
            ForEach(AITranslationLanguage.all) { language in
                Button(language.name) { service.setTargetLanguage(language.code) }
            }
        } label: {
            Label(AITranslationLanguage.named(service.targetLanguage).name, systemImage: "arrow.right")
                .labelStyle(.titleAndIcon)
                .font(.subheadline)
        }
        .accessibilityLabel("번역할 언어")
    }

    private var layoutMenu: some View {
        Menu {
            ForEach(AITranslationLayout.allCases) { layout in
                Button(layout.title) { AIPreferencesStore.shared.value.translationLayout = layout }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
        }
        .accessibilityLabel("보기 방식")
    }

    @ViewBuilder
    private var statusLine: some View {
        switch service.phase {
        case .idle:
            Button("다시 번역") { service.start() }
                .font(.footnote)
        case .loading:
            ProgressView("글을 불러오는 중…").font(.footnote)
        case .translating:
            ProgressView(value: Double(service.completedCount), total: Double(max(service.translatableCount, 1))) {
                Text("번역 중 \(service.completedCount)/\(service.translatableCount)").font(.footnote)
            }
        case .finished:
            Text(finishedText).font(.footnote).foregroundStyle(.secondary)
        case let .failed(message):
            HStack(alignment: .firstTextBaseline) {
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("다시 시도") { service.start() }.font(.footnote)
            }
        }
    }

    private var finishedText: String {
        var text = service.failedParagraphs.isEmpty
            ? String(localized: "번역을 마쳤어요.")
            : String(localized: "\(service.failedParagraphs.count)개 문단은 번역하지 못했어요.")
        if service.source.isSecretVault { text += String(localized: " 비밀 서재의 책이라 번역은 이 기기 메모리에만 잠시 두어요.") }
        return text
    }
}

/// Original and translation, side by side or paragraph after paragraph.
@MainActor
struct BilingualTranslationList: View {
    let service: BookTranslationService
    let layout: AITranslationLayout

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: ReadingSpacing.item) {
                ForEach(rows, id: \.self) { index in
                    BilingualParagraphRow(
                        original: service.paragraphs[index], translation: service.translations[index],
                        failed: service.failedParagraphs.contains(index), layout: layout
                    )
                }
            }
            .padding(ReadingSpacing.gutter)
        }
        .textSelection(.enabled)
    }

    private var rows: [Int] {
        service.paragraphs.indices.filter { !service.paragraphs[$0].allSatisfy { $0.isWhitespace || $0.isNewline } }
    }
}

private struct BilingualParagraphRow: View {
    let original: String
    let translation: String?
    let failed: Bool
    let layout: AITranslationLayout

    var body: some View {
        switch layout {
        case .sideBySide:
            HStack(alignment: .top, spacing: ReadingSpacing.item) {
                originalText.frame(maxWidth: .infinity, alignment: .leading)
                translatedText.frame(maxWidth: .infinity, alignment: .leading)
            }
        case .interleaved:
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                originalText
                translatedText
            }
        }
    }

    private var originalText: some View {
        Text(original).font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var translatedText: some View {
        if let translation {
            Text(translation).font(.body)
        } else if failed {
            Text("이 문단은 번역하지 못했어요.").font(.footnote).foregroundStyle(.tertiary)
        } else {
            ProgressView().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: Glossary

/// The per-book glossary (up to 80 names and terms) the on-device model must follow.
@MainActor
struct TranslationGlossaryEditor: View {
    let service: BookTranslationService
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var target = ""
    @State private var note = ""
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                TextField("원문 용어 (예: Hermione)", text: $source)
                TextField("번역 (예: 헤르미온느)", text: $target)
                TextField("메모 (선택)", text: $note)
                Button("추가 또는 바꾸기", action: add)
                    .disabled(source.trimmingCharacters(in: .whitespaces).isEmpty || target.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("용어 \(service.glossary.entries.count)/\(TranslationGlossary.maxEntries)")
            } footer: {
                Text(footer)
            }
            if let message {
                Section { Text(message).foregroundStyle(.secondary) }
            }
            Section("등록한 용어") {
                if service.glossary.entries.isEmpty {
                    Text("아직 등록한 용어가 없어요.").foregroundStyle(.secondary)
                }
                ForEach(service.glossary.entries) { entry in
                    GlossaryEntryRow(entry: entry)
                }
                .onDelete(perform: delete)
            }
        }
        .navigationTitle("용어집")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
        }
    }

    private var footer: String {
        var text = String(localized: "인물·지명 같은 이름을 늘 같은 번역으로 지켜요. 같은 원문을 다시 넣으면 바꿔요. 온디바이스 AI 번역에서만 쓰여요.")
        if service.source.isSecretVault { text += String(localized: " 비밀 서재의 책이라 용어집은 앱을 닫으면 사라져요.") }
        return text
    }

    private func add() {
        switch service.glossary.upsert(TranslationGlossaryEntry(source: source, target: target, note: note)) {
        case .added, .updated:
            source = ""
            target = ""
            note = ""
            message = nil
        case .limitReached:
            message = String(localized: "용어는 \(TranslationGlossary.maxEntries)개까지 등록할 수 있어요. 쓰지 않는 용어를 지워 주세요.")
        case .invalid:
            message = String(localized: "원문과 번역을 모두 입력해 주세요.")
        }
    }

    private func delete(_ offsets: IndexSet) {
        let sources = offsets.map { service.glossary.entries[$0].source }
        for source in sources { service.glossary.remove(source: source) }
    }
}

private struct GlossaryEntryRow: View {
    let entry: TranslationGlossaryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(entry.source) → \(entry.target)")
            if let note = entry.note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Apple Translation host

extension View {
    /// Runs Apple Translation for the service whenever it asks (iOS 18+); nothing earlier.
    @MainActor
    @ViewBuilder
    func appleTranslationHost(_ service: BookTranslationService) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            background {
                if let request = service.appleRequest {
                    // Use a new task view (including configuration) for every request, even
                    // when the target is unchanged; the reader content keeps its identity.
                    AppleTranslationHost(service: service, request: request)
                        .id(request.id)
                }
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
@MainActor
private struct AppleTranslationHost: View {
    private let service: BookTranslationService
    private let requestID: UUID
    @State private var configuration: TranslationSession.Configuration

    init(service: BookTranslationService, request: AppleTranslationRequest) {
        self.service = service
        requestID = request.id
        _configuration = State(initialValue: .init(source: nil, target: Locale.Language(identifier: request.targetLanguage)))
    }

    var body: some View {
        let service = service
        let requestID = requestID
        return Color.clear
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            // The SDK action is not main-actor isolated. Keep its session in this closure.
            .translationTask(configuration) { @Sendable session in
                guard let job = await service.takeAppleTranslationJob(requestID: requestID) else { return }
                for chunk in job.chunks {
                    let requests = chunk.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.index)) }
                    var results: [Int: String] = [:]
                    do {
                        for response in try await session.translations(from: requests) {
                            if let index = response.clientIdentifier.flatMap({ Int($0) }) { results[index] = response.targetText }
                        }
                    } catch {
                        // A replaced or dismissed session cancels the task or advances the run
                        // generation; a user declining the system language download throws
                        // CancellationError while this task is still current and must exit `.translating`.
                        if !Task.isCancelled { await service.appleTranslationFailed(job.context) }
                        return
                    }
                    guard await service.receiveAppleTranslations(results, for: chunk.map(\.index), context: job.context)
                    else { return }
                }
                await service.appleTranslationFinished(job.context)
            }
    }
}
#endif
