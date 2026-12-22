import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct LibraryTextSearchArrival: ViewModifier {
    let ready: Bool
    let jump: () -> Void
    @State private var didJump = false

    func body(content: Content) -> some View {
        content.onChange(of: ready, initial: true) { _, ready in
            guard ready, !didJump else { return }
            didJump = true
            jump()
        }
    }
}

@MainActor
struct LibraryTextSearchView: View {
    let library: LibrarySession
    let open: (LibraryTextSearchMatch, VaultAuthorization?) async throws -> Void

    @Environment(PrivacyLockManager.self) private var privacyLock
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var task: Task<Void, Never>?
    @State private var runID: UUID?
    @State private var authorization: VaultAuthorization?
    @State private var hits: [LibraryTextSearchMatch] = []
    @State private var index = LibraryTextSearchIndex()
    @State private var current: Book?
    @State private var completed = 0
    @State private var total = 0
    @State private var skipped = 0
    @State private var searched = false
    @State private var capped = false
    @State private var cancelled = false
    @State private var opening: LibraryTextSearchMatch?
    @State private var showsOpenError = false

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let visible = hits.filter { canShow($0.book) }
        List {
            Section {
                TextField("본문 검색어", text: $query)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .focused($focused)
                    .onSubmit { start() }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .disabled(current != nil)
                if current != nil, !cancelled {
                    Button("검색 중지", action: stop)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                } else {
                    Button("검색하기", action: start)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .disabled(term.isEmpty || task != nil || opening != nil || privacyLock.isLocked)
                }
            }

            if let current, !cancelled {
                Section {
                    ProgressView(value: Double(completed), total: Double(total)) {
                        if canShow(current) {
                            Text("‘\(current.title)’ 검색 중")
                        } else {
                            Text("검색하는 중…")
                        }
                    } currentValueLabel: {
                        Text("\(completed) / \(total)권 검색 완료")
                    }
                }
            } else if searched && (capped || cancelled || visible.isEmpty || skipped > 0) {
                Section {
                    if capped {
                        Text("검색 결과 \(LibraryTextSearch.limit)개에 도달했어요.")
                    } else if cancelled {
                        Text("검색을 중지했어요.")
                    } else if visible.isEmpty {
                        Text("검색 결과가 없어요")
                        Text("다른 검색어로 다시 찾아보세요.")
                            .foregroundStyle(.secondary)
                    }
                    if skipped > 0 {
                        Text("\(skipped)권을 검색하지 못했어요.")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !visible.isEmpty {
                Section {
                    ForEach(visible) { match in
                        Button {
                            stop()
                            opening = match
                        } label: {
                            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                                Text(match.book.title).font(.headline)
                                if !match.label.isEmpty {
                                    Text(match.label).font(.caption).foregroundStyle(.secondary)
                                }
                                SearchExcerptText(excerpt: match.snippet)
                            }
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityHint("눌러서 해당 위치로 이동해요.")
                        .disabled(opening != nil)
                    }
                }
            }
        }
        .navigationTitle("서재 본문 검색")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onDisappear {
            stop()
            index = LibraryTextSearchIndex()
        }
        .onChange(of: library.isVaultUnlocked) { _, unlocked in
            if !unlocked, authorization != nil { clear() }
        }
        .onChange(of: privacyLock.isLocked) { _, locked in
            if locked { clear() }
        }
        .task(id: opening?.id) {
            guard let match = opening else { return }
            defer { if opening?.id == match.id { opening = nil } }
            do {
                try await open(match, authorization)
            } catch {
                if !Task.isCancelled { showsOpenError = true }
            }
        }
        .alert("책을 열지 못했어요. 서재에서 다시 열어 보세요.", isPresented: $showsOpenError) {
            Button("확인", role: .cancel) {}
        }
    }

    private func canShow(_ book: Book) -> Bool {
        !privacyLock.isLocked && library.librarySearchSourceIsCurrent(book) &&
            (try? LibraryTextSearch.authorize(book, using: authorization)) != nil
    }

    private func stop() {
        guard let task else { return }
        runID = nil
        self.task = nil
        task.cancel()
        current = nil
        cancelled = true
    }

    private func clear() {
        stop()
        authorization = nil
        opening = nil
        query = ""
        hits = []
        index = LibraryTextSearchIndex()
        searched = false
        showsOpenError = false
    }

    private func start() {
        let query = term
        guard !query.isEmpty, task == nil, !privacyLock.isLocked, opening == nil else { return }
        focused = false
        _ = ReaderPowerPolicy.shared
        let authorization = library.currentVaultAuthorization
        self.authorization = authorization
        let books = library.librarySearchBooks()
        let previous = index.begin(query)
        let covered = Set(library.publicGrid.rows.map(\.id))
        Task.detached(priority: .utility) { LibrarySearchSignatureStore.prune(keeping: covered) }
        hits = []
        completed = 0
        total = books.count
        skipped = 0
        cancelled = false
        capped = false
        searched = true
        current = books.first
        guard !books.isEmpty else { return }
        let id = UUID()
        runID = id
        task = Task {
            defer {
                if runID == id {
                    runID = nil
                    current = nil
                    task = nil
                }
            }
            let store: LibraryStoreActor
            do {
                store = try await library.store()
            } catch {
                if runID == id { skipped = books.count }
                return
            }
            for book in books {
                guard runID == id else { return }
                if canShow(book) {
                    current = book
                    let remaining = LibraryTextSearch.limit - hits.count
                    let worker = Task.detached(priority: .utility) { [cached = previous[book.id]] in
                        try await LibraryTextSearch.search(query, book: book, store: store, remaining: remaining,
                                                           authorization: authorization, previous: cached)
                    }
                    do {
                        let result = try await withTaskCancellationHandler {
                            try await worker.value
                        } onCancel: {
                            worker.cancel()
                        }
                        guard runID == id else { return }
                        if canShow(book) {
                            index.record(result)
                            hits.append(contentsOf: result.matches)
                        }
                    } catch {
                        guard runID == id else { return }
                        if canShow(book) { skipped += 1 }
                    }
                }
                completed += 1
                if hits.count == LibraryTextSearch.limit {
                    capped = true
                    return
                }
            }
        }
    }
}
