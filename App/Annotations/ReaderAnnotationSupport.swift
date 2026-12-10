import Combine
import MonetizationKit
import Observation
import ReaderCore
import SwiftUI
import UIKit

extension HighlightColor {
    var annotationLabel: String {
        switch self {
        case .yellow: String(localized: "노란색")
        case .green: String(localized: "초록색")
        case .blue: String(localized: "파란색")
        case .pink: String(localized: "분홍색")
        case .purple: String(localized: "보라색")
        }
    }

    var annotationColor: UIColor {
        switch self {
        case .yellow: UIColor(red: 1, green: 0.79, blue: 0.16, alpha: 1)
        case .green: UIColor(red: 0.22, green: 0.82, blue: 0.41, alpha: 1)
        case .blue: UIColor(red: 0.27, green: 0.66, blue: 1, alpha: 1)
        case .pink: UIColor(red: 1, green: 0.38, blue: 0.63, alpha: 1)
        case .purple: UIColor(red: 0.68, green: 0.44, blue: 1, alpha: 1)
        }
    }
}

struct ReaderAnnotationSelection: Equatable, Sendable {
    let anchor: AnnotationAnchor
    let text: String
}

struct AnnotationDraft: Identifiable {
    let id = UUID()
    let selection: ReaderAnnotationSelection
    let existing: BookAnnotation?

    init(_ selection: ReaderAnnotationSelection) {
        self.selection = selection
        existing = nil
    }

    init(_ annotation: BookAnnotation) {
        selection = ReaderAnnotationSelection(anchor: annotation.anchor, text: annotation.selectedText)
        existing = annotation
    }
}

@MainActor
@Observable
final class ReaderAnnotations {
    private(set) var entries: [BookAnnotation] = []
    private(set) var loaded = false
    @ObservationIgnored private var loadTarget: LoadTarget?
    var draft: AnnotationDraft?
    var dictionary: DictionaryTerm?
    var notice: String?
    var upgrade: ProFeature?
    var hasPresentation: Bool { draft != nil || dictionary != nil || notice != nil || upgrade != nil }

    static var allowsCreation: Bool {
        ProAccessStore.current?.allows(.annotations) ?? ProAccessSnapshot.shared.allows(.annotations)
    }

    struct DictionaryTerm: Identifiable {
        let id = UUID()
        let text: String
    }

    private struct LoadTarget: Equatable {
        let bookID: UUID?
        let scope: LibraryOrganizer.Scope
    }

    func lookUp(_ string: String) {
        let term = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty { dictionary = DictionaryTerm(text: term) }
    }

    func load(library: LibrarySession, bookID: UUID?, scope: LibraryOrganizer.Scope) async {
        guard !Task.isCancelled else { return }
        let target = LoadTarget(bookID: bookID, scope: scope)
        if loadTarget != target {
            loadTarget = target
            entries = []
            loaded = false
        }
        guard library.canWrite, scope != .vaultUnlocked || library.isVaultUnlocked else {
            entries = []
            loaded = true
            return
        }
        do {
            let result = try await library.annotations(bookID: bookID, scope: scope)
            try Task.checkCancellation()
            guard loadTarget == target else { return }
            entries = result.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
            loaded = true
        } catch {
            guard !Task.isCancelled, loadTarget == target else { return }
            entries = []
            loaded = true
            notice = String(localized: "형광펜과 메모를 불러오지 못했어요.")
        }
    }

    func highlight(_ selection: ReaderAnnotationSelection, color: HighlightColor, book: Book, library: LibrarySession) {
        guard Self.allowsCreation else {
            upgrade = .annotations
            return
        }
        Task {
            do {
                try await library.createAnnotation(BookAnnotation(
                    bookID: book.id, kind: .highlight, anchor: selection.anchor,
                    selectedText: selection.text, color: color
                ), scope: book.readerAnnotationScope)
            } catch {
                notice = String(localized: "형광펜을 저장하지 못했어요.")
            }
        }
    }

    func edit(id: UUID) {
        if let annotation = entries.first(where: { $0.id == id }) {
            draft = AnnotationDraft(annotation)
        }
    }
}

extension Book {
    var readerAnnotationScope: LibraryOrganizer.Scope { isSecretVault ? .vaultUnlocked : .library }
}

@MainActor
private struct AnnotationObservation: ViewModifier {
    let model: ReaderAnnotations
    let library: LibrarySession
    let bookID: UUID?
    let scope: LibraryOrganizer.Scope
    @State private var revision = 0

    private struct LoadKey: Equatable {
        let bookID: UUID?
        let scope: LibraryOrganizer.Scope
        let writable: Bool
        let catalog: Int
        let revision: Int
        let vaultAccess: Bool
    }

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: LibrarySession.annotationsDidChange, object: library)) { _ in
                revision += 1
            }
            .task(id: LoadKey(
                bookID: bookID, scope: scope,
                writable: library.canWrite, catalog: library.catalogVersion, revision: revision,
                vaultAccess: scope == .vaultUnlocked && library.isVaultUnlocked
            )) {
                await model.load(library: library, bookID: bookID, scope: scope)
            }
    }
}

@MainActor
extension View {
    func observesAnnotations(
        _ model: ReaderAnnotations, library: LibrarySession, bookID: UUID?, scope: LibraryOrganizer.Scope
    ) -> some View {
        modifier(AnnotationObservation(model: model, library: library, bookID: bookID, scope: scope))
    }

    func readerAnnotationActions(_ model: ReaderAnnotations, book: Book, library: LibrarySession) -> some View {
        modifier(ReaderAnnotationActions(model: model, book: book, library: library))
    }
}

@MainActor
private struct ReaderAnnotationActions: ViewModifier {
    @Bindable var model: ReaderAnnotations
    let book: Book
    let library: LibrarySession

    func body(content: Content) -> some View {
        content
            .observesAnnotations(model, library: library, bookID: book.id, scope: book.readerAnnotationScope)
            .onChange(of: library.isVaultUnlocked) { _, unlocked in
                if book.isSecretVault && !unlocked {
                    model.draft = nil
                    model.dictionary = nil
                    model.notice = nil
                    model.upgrade = nil
                }
            }
            .sheet(item: $model.draft) { draft in
                if draft.existing == nil && !ReaderAnnotations.allowsCreation {
                    ProUpgradeSheet(feature: .annotations)
                } else {
                    AnnotationEditor(draft: draft, bookID: book.id, scope: book.readerAnnotationScope, library: library)
                }
            }
            .proUpgradeSheet($model.upgrade)
            .background {
                DictionaryPresenter(term: $model.dictionary)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .annotationNotice($model.notice)
    }
}

@MainActor
struct AnnotationEditor: View {
    let draft: AnnotationDraft
    let bookID: UUID
    let scope: LibraryOrganizer.Scope
    let library: LibrarySession
    @Environment(\.dismiss) private var dismiss
    @State private var note: String
    @State private var color: HighlightColor
    @State private var working = false
    @State private var confirmDelete = false
    @State private var failure: String?

    init(draft: AnnotationDraft, bookID: UUID, scope: LibraryOrganizer.Scope, library: LibrarySession) {
        self.draft = draft
        self.bookID = bookID
        self.scope = scope
        self.library = library
        _note = State(initialValue: draft.existing?.noteText ?? "")
        _color = State(initialValue: draft.existing?.color ?? .yellow)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("선택한 구절") {
                    Text(draft.selection.text)
                }
                Picker("형광펜 색상", selection: $color) {
                    ForEach(HighlightColor.allCases) { color in
                        Label {
                            Text(color.annotationLabel)
                        } icon: {
                            Image(systemName: "circle.fill").foregroundStyle(Color(uiColor: color.annotationColor))
                        }
                        .tag(color)
                    }
                }
                Section("메모") {
                    TextEditor(text: $note)
                        .frame(minHeight: 120)
                        .accessibilityLabel("메모")
                }
                if let failure {
                    Text(failure).foregroundStyle(.red)
                }
                if draft.existing != nil {
                    Button("삭제", role: .destructive) { confirmDelete = true }
                }
            }
            .disabled(working)
            .navigationTitle(draft.existing == nil ? "메모 추가" : "형광펜·메모 편집")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }.disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView().accessibilityLabel("저장 중")
                    } else {
                        Button("저장", action: save)
                            .disabled(draft.existing == nil && trimmedNote.isEmpty)
                    }
                }
            }
            .confirmationDialog("이 형광펜·메모를 삭제할까요?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("삭제", role: .destructive) { perform(deleting: true) }
                Button("취소", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(working)
    }

    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() { perform(deleting: false) }

    private func perform(deleting: Bool) {
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                if let annotation = draft.existing {
                    if deleting {
                        try await library.deleteAnnotation(annotation, scope: scope)
                    } else {
                        try await library.editAnnotation(annotation, note: trimmedNote, color: color, scope: scope)
                    }
                } else {
                    try await library.createAnnotation(BookAnnotation(
                        bookID: bookID, kind: .note, anchor: draft.selection.anchor,
                        selectedText: draft.selection.text, noteText: trimmedNote, color: color
                    ), scope: scope)
                }
                dismiss()
            } catch {
                failure = deleting
                    ? String(localized: "삭제하지 못했어요. 다시 시도해 주세요.")
                    : String(localized: "저장하지 못했어요. 다시 시도해 주세요.")
            }
        }
    }
}

@MainActor
extension View {
    func annotationNotice(_ notice: Binding<String?>) -> some View {
        alert("형광펜·메모", isPresented: Binding(
            get: { notice.wrappedValue != nil },
            set: { if !$0 { notice.wrappedValue = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(notice.wrappedValue ?? "")
        }
    }
}

@MainActor
private struct DictionaryPresenter: UIViewControllerRepresentable {
    @Binding var term: ReaderAnnotations.DictionaryTerm?

    func makeUIViewController(context: Context) -> DictionaryHostViewController {
        DictionaryHostViewController()
    }

    func updateUIViewController(_ controller: DictionaryHostViewController, context: Context) {
        controller.sync(term: term) { dismissedID in
            if term?.id == dismissedID { term = nil }
        }
    }

    static func dismantleUIViewController(_ controller: DictionaryHostViewController, coordinator: ()) {
        controller.tearDown()
    }
}

@MainActor
private final class DictionaryHostViewController: UIViewController {
    private var desiredTerm: ReaderAnnotations.DictionaryTerm?
    private var presentedTermID: UUID?
    private weak var presentedSheet: DictionaryContainerViewController?
    private var onDismiss: ((UUID) -> Void)?
    private var waitingForTransition = false

    override func loadView() {
        let hostView = UIView()
        hostView.isUserInteractionEnabled = false
        hostView.backgroundColor = .clear
        view = hostView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        reconcilePresentation()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        reconcilePresentation()
    }

    func sync(term: ReaderAnnotations.DictionaryTerm?, onDismiss: @escaping (UUID) -> Void) {
        desiredTerm = term
        self.onDismiss = onDismiss
        reconcilePresentation()
    }

    func tearDown() {
        desiredTerm = nil
        onDismiss = nil
        if let sheet = presentedSheet, !sheet.isBeingDismissed {
            sheet.dismiss(animated: false)
        }
        presentedSheet = nil
        presentedTermID = nil
    }

    private func reconcilePresentation() {
        if let sheet = presentedSheet {
            if desiredTerm?.id == presentedTermID { return }
            guard !sheet.isBeingDismissed else { return }
            presentedSheet = nil
            presentedTermID = nil
            sheet.dismiss(animated: true) { [weak self] in
                Task { @MainActor [weak self] in self?.reconcilePresentation() }
            }
            return
        }
        guard let term = desiredTerm, let root = viewIfLoaded?.window?.rootViewController else { return }
        var presenter = root
        while let next = presenter.presentedViewController, !next.isBeingDismissed {
            presenter = next
        }
        if let blocking = presenter.presentedViewController {
            guard !waitingForTransition else { return }
            waitingForTransition = true
            let retry: @Sendable () -> Void = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.waitingForTransition = false
                    self?.reconcilePresentation()
                }
            }
            if let coordinator = blocking.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in retry() }
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    retry()
                }
            }
            return
        }
        let id = term.id
        let sheet = DictionaryContainerViewController(term: term.text) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.presentedTermID == id {
                    self.presentedSheet = nil
                    self.presentedTermID = nil
                }
                self.onDismiss?(id)
            }
        }
        presentedSheet = sheet
        presentedTermID = id
        presenter.present(sheet, animated: true)
        if sheet.presentingViewController == nil {
            presentedSheet = nil
            presentedTermID = nil
            Task { @MainActor [weak self] in self?.onDismiss?(id) }
        }
    }
}

@MainActor
private final class DictionaryContainerViewController: UIViewController {
    private let libraryController: UIReferenceLibraryViewController
    private let onDismiss: @MainActor () -> Void
    private var notified = false

    init(term: String, onDismiss: @escaping @MainActor () -> Void) {
        libraryController = UIReferenceLibraryViewController(term: term)
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(libraryController)
        libraryController.view.frame = view.bounds
        libraryController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(libraryController.view)
        libraryController.didMove(toParent: self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !notified, isBeingDismissed || presentingViewController == nil else { return }
        notified = true
        onDismiss()
    }
}

@MainActor
struct AnnotationSelectionMenu: View {
    let canAnnotate: Bool
    let highlight: (HighlightColor) -> Void
    let note: () -> Void
    let lookup: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                if canAnnotate {
                    Menu {
                        ForEach(HighlightColor.allCases) { color in
                            Button(color.annotationLabel) { highlight(color) }
                        }
                    } label: {
                        Label("형광펜", systemImage: "highlighter")
                    }
                    Button("메모 추가", systemImage: "square.and.pencil", action: note)
                }
                Button("사전 찾기", systemImage: "book", action: lookup)
            } label: {
                Label("선택한 텍스트", systemImage: "highlighter")
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            Button(action: cancel) {
                Image(systemName: "xmark")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("선택 해제")
        }
        .foregroundStyle(.primary)
        .background(.regularMaterial, in: Capsule())
        .padding(8)
    }
}
