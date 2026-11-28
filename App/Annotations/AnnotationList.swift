import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI

@MainActor
struct AnnotationList: View {
    let library: LibrarySession
    var book: Book? = nil
    let model: ReaderAnnotations
    var showsNavigationTitle = true
    let onJump: (BookAnnotation) -> Void
    @State private var query = ""
    @State private var color: HighlightColor?
    @State private var kind: BookAnnotation.Kind?
    @State private var edit: AnnotationDraft?
    @State private var export: AnnotationExport?
    @State private var exportDirectory: URL?
    @State private var exportTask: Task<Void, Never>?
    @State private var exportError: String?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    private var scope: LibraryOrganizer.Scope { book?.readerAnnotationScope ?? .library }
    private var canSeeScope: Bool { scope == .library || library.isVaultUnlocked }
    private var books: [Book] {
        let catalog = scope == .library ? library.catalog : library.vaultCatalog
        return catalog.map(\.book).filter { scope.includes($0) && (book == nil || $0.id == book?.id) }
    }
    private var filter: AnnotationSearchFilter {
        AnnotationSearchFilter(
            query: query, color: color, kind: kind, bookID: book?.id, sortOrder: book == nil ? .newest : .position
        )
    }

    var body: some View {
        let visibleBooks = books
        let rows = canSeeScope ? filter.apply(to: model.entries, books: visibleBooks, scope: scope) : []
        let titles = Dictionary(uniqueKeysWithValues: visibleBooks.map { ($0.id, $0.title) })
        let visibleIDs = Set(titles.keys)
        titledList(rows, titles: titles)
            .searchable(text: $query, prompt: "구절 또는 메모 검색")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    filters
                    exportMenu(enabled: !rows.isEmpty)
                }
            }
            .sheet(item: $edit) { draft in
                if let entry = draft.existing, titles[entry.bookID] != nil, canSeeScope {
                    AnnotationEditor(draft: draft, bookID: entry.bookID, scope: scope, library: library)
                }
            }
            .sheet(item: $export, onDismiss: cleanExport) { item in
                if canSeeScope, item.bookIDs.isSubset(of: visibleIDs) {
                    AnnotationShareSheet(export: item) { export = nil }
                }
            }
            .annotationNotice($exportError)
            .proUpgradeSheet($upgrade)
            .onChange(of: canSeeScope) { _, allowed in
                if !allowed { edit = nil; upgrade = nil; cancelExport() }
            }
            .onChange(of: visibleIDs) { _, ids in
                if let entry = edit?.existing, !ids.contains(entry.bookID) { edit = nil }
                if let export, !export.bookIDs.isSubset(of: ids) { cancelExport() }
            }
            .onDisappear {
                exportTask?.cancel()
                if export == nil { cleanExport() }
            }
    }

    @ViewBuilder
    private func titledList(_ rows: [BookAnnotation], titles: [UUID: String]) -> some View {
        if showsNavigationTitle {
            list(rows, titles: titles)
                .navigationTitle("형광펜·메모")
                .navigationBarTitleDisplayMode(.inline)
        } else {
            list(rows, titles: titles)
        }
    }

    @ViewBuilder
    private func list(_ rows: [BookAnnotation], titles: [UUID: String]) -> some View {
        if !canSeeScope {
            ContentUnavailableView("비밀 서재가 잠겨 있어요", systemImage: "lock")
        } else if !model.loaded {
            ProgressView("형광펜과 메모를 불러오는 중…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            if model.entries.isEmpty {
                ContentUnavailableView(
                    "저장된 형광펜·메모가 없어요", systemImage: "highlighter",
                    description: Text("읽는 중에 본문을 선택해 형광펜을 표시하거나 메모를 추가하세요.")
                )
            } else {
                ContentUnavailableView(
                    "일치하는 형광펜·메모가 없어요", systemImage: "magnifyingglass",
                    description: Text("검색어를 바꾸거나 필터를 해제해 보세요.")
                )
            }
        } else {
            List(rows) { entry in
                Button {
                    onJump(entry)
                } label: {
                    row(entry, title: book == nil ? titles[entry.bookID] : nil)
                }
                .buttonStyle(.plain)
                .accessibilityHint("책에서 이 구절을 열어요.")
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button { edit = AnnotationDraft(entry) } label: {
                        Label("편집", systemImage: "square.and.pencil")
                    }
                    .tint(.accentColor)
                }
                .contextMenu {
                    Button("편집 또는 삭제", systemImage: "square.and.pencil") {
                        edit = AnnotationDraft(entry)
                    }
                }
                .accessibilityAction(named: Text("편집 또는 삭제")) { edit = AnnotationDraft(entry) }
            }
            .listStyle(.plain)
        }
    }

    private func row(_ entry: BookAnnotation, title: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            Text(entry.selectedText).font(.body).lineLimit(3)
            if let note = entry.noteText {
                Text(note).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 6) {
                Image(systemName: "circle.fill")
                    .foregroundStyle(Color(uiColor: entry.color.annotationColor))
                    .accessibilityHidden(true)
                Text(entry.color.annotationLabel)
                Text("·").accessibilityHidden(true)
                Text(entry.kind == .note ? "메모" : "형광펜")
                Text("·").accessibilityHidden(true)
                Text(location(entry.anchor))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }

    private var filters: some View {
        Menu {
            Picker("색상", selection: $color) {
                Text("모든 색상").tag(HighlightColor?.none)
                ForEach(HighlightColor.allCases) { Text($0.annotationLabel).tag(Optional($0)) }
            }
            Picker("종류", selection: $kind) {
                Text("모든 종류").tag(BookAnnotation.Kind?.none)
                Text("형광펜").tag(Optional(BookAnnotation.Kind.highlight))
                Text("메모").tag(Optional(BookAnnotation.Kind.note))
            }
        } label: {
            Label("필터", systemImage: color == nil && kind == nil ? "line.3.horizontal.decrease.circle"
                  : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityValue(color == nil && kind == nil ? "해제됨" : "적용 중")
    }

    private func exportMenu(enabled: Bool) -> some View {
        Menu {
            ForEach(AnnotationExport.Format.allCases) { format in
                Button {
                    // Exports are Pro; the list itself, editing and deleting stay free.
                    pro.run(.annotations) { makeExport(format) }
                } label: {
                    if pro.isLocked(.annotations) {
                        Label(format.label, systemImage: "lock.fill")
                    } else {
                        Text(format.label)
                    }
                }
            }
        } label: {
            if exportTask != nil {
                ProgressView().accessibilityLabel("내보내기 준비 중")
            } else {
                Label("검색 결과 내보내기", systemImage: "square.and.arrow.up")
            }
        }
        .disabled(!enabled || exportTask != nil)
        .accessibilityHint("현재 검색과 필터에 맞는 항목을 공유해요.")
    }

    private func location(_ anchor: AnnotationAnchor) -> String {
        switch anchor {
        case let .textByteRange(start, _): return String(localized: "\(start.formatted()) 바이트")
        case let .epubChapter(chapter, _, _, _): return String(localized: "\(max(0, chapter).magnitude + 1)장")
        case let .pdfPage(index, _): return String(localized: "\(max(0, index).magnitude + 1)쪽")
        }
    }

    private func makeExport(_ format: AnnotationExport.Format) {
        let activeFilter = filter
        let activeScope = scope
        let bookID = book?.id
        exportTask = Task {
            defer { exportTask = nil }
            do {
                // Recheck the live catalog and store before exporting, including books being moved to the vault.
                let fresh = try await library.annotations(bookID: bookID, scope: activeScope)
                let visibleBooks = books
                let entries = activeFilter.apply(to: fresh, books: visibleBooks, scope: activeScope)
                guard canSeeScope, !entries.isEmpty else { return }
                let output = try await Task.detached(priority: .userInitiated) {
                    try AnnotationExport.create(format, books: visibleBooks, entries: entries, scope: activeScope)
                }.value
                // Preparing a large export may outlive a vault lock or a move/delete operation.
                let approved = Set(books.map(\.id))
                guard !Task.isCancelled, canSeeScope, entries.allSatisfy({ approved.contains($0.bookID) }) else {
                    output.removeFiles()
                    return
                }
                exportDirectory = output.directory
                export = output
            } catch {
                if !Task.isCancelled && canSeeScope { exportError = String(localized: "내보낼 파일을 만들지 못했어요. 다시 시도해 주세요.") }
            }
        }
    }

    private func cancelExport() {
        exportTask?.cancel()
        if let export { export.removeFiles() }
        export = nil
    }

    private func cleanExport() {
        if let directory = exportDirectory { try? FileManager.default.removeItem(at: directory) }
        exportDirectory = nil
    }
}
