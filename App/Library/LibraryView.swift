import DesignSystem
import Foundation
import Observation
import ReaderCore
import SwiftUI
import UniformTypeIdentifiers

struct PendingBookDeletion: Identifiable {
    let id = UUID()
    let ids: [UUID]
    let title: String?

    var question: String {
        ids.count > 1 ? String(localized: "\(ids.count)권을 삭제할까요?") : String(localized: "이 책을 삭제할까요?")
    }

    var message: String {
        let subject = title.map { String(localized: "‘\($0)’의 ") } ?? ""
        return String(localized: "\(subject)서재 기록과 서재에 복사한 파일이 삭제돼요. 연결된 원본은 남아요. 이 작업은 되돌릴 수 없어요.")
    }
}

extension View {
    func bookDeletionConfirmation(
        _ pending: Binding<PendingBookDeletion?>, onConfirm: @escaping ([UUID]) -> Void
    ) -> some View {
        confirmationDialog(
            Text(verbatim: pending.wrappedValue?.question ?? String(localized: "책을 삭제할까요?")),
            isPresented: Binding(
                get: { pending.wrappedValue != nil },
                set: { if !$0 { pending.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: pending.wrappedValue
        ) { deletion in
            Button("삭제", role: .destructive) { onConfirm(deletion.ids) }
            Button("취소", role: .cancel) {}
        } message: { deletion in
            Text(verbatim: deletion.message)
        }
    }

    func bookDeletionFeedback(failure: Binding<Bool>, cleanupWarning: Binding<BookDeletionSummary?>) -> some View {
        alert(
            "서재에서는 삭제했지만 일부 파일이 남았어요",
            isPresented: Binding(
                get: { cleanupWarning.wrappedValue != nil },
                set: { if !$0 { cleanupWarning.wrappedValue = nil } }
            )
        ) {
            Button("확인", role: .cancel) {}
        } message: {
            if let summary = cleanupWarning.wrappedValue {
                Text(cleanupWarningMessage(for: summary))
            }
        }
        .alert("서재를 변경하지 못했어요", isPresented: failure) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("서재 파일에 접근할 수 있는지 확인한 뒤 다시 시도해 주세요.")
        }
    }

    private func cleanupWarningMessage(for summary: BookDeletionSummary) -> String {
        var sections: [String] = []
        if !summary.remainingFiles.isEmpty {
            let preview = summary.remainingFiles.prefix(5).joined(separator: "\n")
            let more = summary.remainingFiles.count > 5 ? String(localized: "\n그 외 \(summary.remainingFiles.count - 5)개") : ""
            sections.append(String(localized: "남은 책 파일:\n\(preview)\(more)"))
        }
        if !summary.remainingCovers.isEmpty {
            let preview = summary.remainingCovers.prefix(5).joined(separator: "\n")
            let more = summary.remainingCovers.count > 5 ? String(localized: "\n그 외 \(summary.remainingCovers.count - 5)개") : ""
            sections.append(String(localized: "남은 표지 파일:\n\(preview)\(more)"))
        }
        let detail = sections.joined(separator: "\n\n")
        let recoveryHint = summary.remainingFiles.isEmpty
            ? String(localized: "남은 표지 파일은 다음 서재 정리 때 다시 삭제를 시도해요.")
            : String(localized: "남은 책 파일은 ‘복구할 수 있는 파일’에 표시될 수 있어요.")
        return String(localized: "서재 기록과 읽기 위치, 책갈피는 삭제되었지만 일부 파일이 기기에 남아 있어요.\n\n\(detail)\n\n\(recoveryHint)")
    }
}

@MainActor
@Observable
private final class LibraryFileActivity {
    static let shared = LibraryFileActivity()
    private(set) var bookIDs = Set<UUID>()

    func begin(_ id: UUID) -> Bool { bookIDs.insert(id).inserted }
    func finish(_ id: UUID) { bookIDs.remove(id) }
}

@MainActor
@Observable
private final class ReplacementActivity {
    static let shared = ReplacementActivity()
    private var count = 0
    var isRunning: Bool { count > 0 }

    func begin() { count += 1 }
    func end() { count = max(0, count - 1) }
}

@MainActor
struct LibraryView: View {
    let library: LibrarySession
    let isPickingFiles: Bool
    let isImporting: Bool
    let importProgress: (completed: Int, total: Int)?
    let addedCount: Int?
    let pickFiles: () -> Void
    let open: (ReadingSelection) -> Void
    let openAnnotation: ((ReadingSelection, BookAnnotation) -> Void)?
    let openTextMatch: ((LibraryTextSearchMatch, VaultAuthorization?) async throws -> Void)?

    private let fileActivity = LibraryFileActivity.shared
    private let replacementActivity = ReplacementActivity.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(PrivacyLockManager.self) var privacyLock
    @State var organization = OrganizationUIState()
    @State var showsPrivacyLockSettings = false
    @State var showsAnnotations = false
    @AppStorage("library.groupSeries") var groupsSeries = false
    @AppStorage("library.displayMode") private var displayModeRawValue = LibraryDisplayMode.list.rawValue

    @AppStorage("library.sortOrder") private var sortRawValue = LibrarySort.recent.rawValue
    @AppStorage("library.formatFilter") private var formatFilterRawValue = ""

    @State private var filterCache = LibraryFilterCache()
    @State private var preparedOrder: PreparedOrder?
    @State private var replacementPicker = DocumentPickerPresentation()
    @State private var pendingReplacement: ReplacementRequest?
    @State private var replacementFailure: String?
    @State private var search = ""
    @State private var showsTextSearch = false
    @State private var deleteFailure = false
    @State private var recoveryFailure: String?
    @State private var wifiTransfer: WiFiTransferViewModel?
    @State private var isSelecting = false
    @State private var selectedBookIDs: Set<UUID> = []
    @State private var showBulkDeleteConfirmation = false
    @State private var frozenBulkDeleteIDs: Set<UUID> = []
    @State private var bulkDeleteChangedNotice = false
    @State private var deleteCleanupWarning: BookDeletionSummary?
    @State private var isDeletingBulk = false
    @State private var renamingBook: Book?
    @State private var pendingDeletion: PendingBookDeletion?
    @State private var collapsedSeries: Set<String> = []

    init(
        library: LibrarySession, isPickingFiles: Bool, isImporting: Bool,
        importProgress: (completed: Int, total: Int)?, addedCount: Int?, pickFiles: @escaping () -> Void,
        open: @escaping (ReadingSelection) -> Void,
        openAnnotation: ((ReadingSelection, BookAnnotation) -> Void)? = nil,
        openTextMatch: ((LibraryTextSearchMatch, VaultAuthorization?) async throws -> Void)? = nil
    ) {
        self.library = library
        self.isPickingFiles = isPickingFiles
        self.isImporting = isImporting
        self.importProgress = importProgress
        self.addedCount = addedCount
        self.pickFiles = pickFiles
        self.open = open
        self.openAnnotation = openAnnotation
        self.openTextMatch = openTextMatch
    }

    private var displayMode: LibraryDisplayMode {
        LibraryDisplayMode(rawValue: displayModeRawValue) ?? .list
    }

    private var displayModeBinding: Binding<LibraryDisplayMode> {
        Binding(
            get: { displayMode },
            set: { next in
                if reduceMotion {
                    displayModeRawValue = next.rawValue
                } else {
                    withAnimation(FluidMotion.snappy) {
                        displayModeRawValue = next.rawValue
                    }
                }
            }
        )
    }

    private var sort: LibrarySort {
        LibrarySort(rawValue: sortRawValue) ?? .recent
    }

    private var sortBinding: Binding<LibrarySort> {
        Binding(
            get: { sort },
            set: { sortRawValue = $0.rawValue }
        )
    }

    private var storedFormatFilter: BookFormat? {
        BookFormat(rawValue: formatFilterRawValue)
    }

    private var canPickFiles: Bool {
        library.canWrite && scope == .library && !isPickingFiles && !isImporting &&
            !replacementActivity.isRunning && !replacementPicker.isActive && !isDeletingBulk
    }

    private var canSelectBooks: Bool {
        library.canWrite && !scopedCatalog.isEmpty && !isDeletingBulk
    }

    private struct ScopedCatalogRevision: Equatable {
        let scope: LibraryOrganizer.Scope
        let version: Int
    }

    var body: some View {
        let query = organizationQuery
        let request = PreparedOrder.Request(catalog: scopedGrid, sort: sort, organization: query)
        let filtered = filteredCatalog(query: query, request: request)
        let allVisibleSelected = !filtered.visibleIDs.isEmpty && filtered.visibleIDs.isSubset(of: selectedBookIDs)

        return organizationPresentation(
            libraryBodyWithSheets(filtered: filtered, allVisibleSelected: allVisibleSelected, request: request)
        )
            .bookDeletionConfirmation($pendingDeletion, onConfirm: delete)
            .confirmationDialog(
                Text("\(frozenBulkDeleteIDs.count)권을 서재에서 삭제할까요?"),
                isPresented: $showBulkDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button(role: .destructive) {
                    confirmBulkDelete()
                } label: {
                    Text("\(frozenBulkDeleteIDs.count)권 삭제")
                }
                Button("취소", role: .cancel) {
                    frozenBulkDeleteIDs.removeAll()
                }
            } message: {
                Text("선택한 책의 서재 기록과 서재에 복사한 파일이 삭제돼요. 연결된 원본 파일은 남아요. 이 작업은 되돌릴 수 없어요.")
            }
            .alert("삭제를 취소했어요", isPresented: $bulkDeleteChangedNotice) {
                Button("확인", role: .cancel) {}
            } message: {
                Text("표시된 목록이 바뀌어 선택한 책을 다시 확인해야 해요. 목록을 확인한 뒤 다시 삭제해 주세요.")
            }
            .bookDeletionFeedback(failure: $deleteFailure, cleanupWarning: $deleteCleanupWarning)
            .alert("파일을 복구하지 못했어요", isPresented: Binding(
                get: { recoveryFailure != nil },
                set: { if !$0 { recoveryFailure = nil } }
            )) {
                Button("확인", role: .cancel) {}
            } message: {
                Text(recoveryFailure ?? "")
            }
            .alert("파일을 다시 가져오지 못했어요", isPresented: Binding(
                get: { replacementFailure != nil },
                set: { if !$0 { replacementFailure = nil } }
            )) {
                Button("확인", role: .cancel) {}
            } message: {
                Text(replacementFailure ?? "")
            }
    }

    private func libraryBodyWithSheets(
        filtered: FilteredLibrary, allVisibleSelected: Bool, request: PreparedOrder.Request?
    ) -> some View {
        mainContent(filtered: filtered, request: request)
            .navigationTitle(Text(isSelecting ? "책 선택" : scope == .vaultUnlocked ? "비밀 서재" : "서재"))
            .toolbar {
                leadingToolbarItem(visibleIDs: filtered.visibleIDs, allVisibleSelected: allVisibleSelected)
                trailingToolbarItems
            }
            .sheet(item: $wifiTransfer) { model in
                WiFiTransferView(model: model)
            }
            .sheet(item: $renamingBook) { book in
                RenameBookSheet(book: book, library: library)
            }
            .navigationDestination(isPresented: $showsAnnotations) {
                if let openAnnotation {
                    LibraryAnnotationsDestination(library: library, open: openAnnotation)
                }
            }
            .navigationDestination(isPresented: $showsTextSearch) {
                if let openTextMatch {
                    LibraryTextSearchView(library: library, open: openTextMatch)
                }
            }
            .documentPickerSheet(
                replacementPicker, contentTypes: [.item], allowsMultipleSelection: false,
                onDeliver: finishPickingReplacement, onCancel: cancelReplacement
            )
            .safeAreaInset(edge: .top) {
                topStatusInset
            }
            .safeAreaInset(edge: .bottom) {
                if isSelecting && library.canWrite {
                    bulkSelectionBar(visibleIDs: filtered.visibleIDs)
                }
            }
            .onChange(of: filtered.visibleIDs) { _, visibleIDs in
                handleVisibleIDsChange(visibleIDs)
            }
            .onChange(of: ScopedCatalogRevision(scope: scope, version: scopedGrid.version)) { previous, current in
                if previous.scope == current.scope { handleCatalogVersionChange(filtered: filtered) }
            }
            .onChange(of: library.isVaultUnlocked) { _, unlocked in
                if !unlocked && organization.inVault { resetVaultBrowsing() }
            }
            .onChange(of: privacyLock.isLocked) { _, locked in
                if locked {
                    wifiTransfer?.stop()
                    wifiTransfer = nil
                }
            }
    }

    @ViewBuilder
    private func mainContent(filtered: FilteredLibrary, request: PreparedOrder.Request?) -> some View {
        if library.canWrite {
            LibraryRows(
                displayMode: displayMode,
                recordCount: scopedCatalog.count,
                visible: filtered.visible,
                seriesRows: filtered.seriesRows,
                collapsedSeries: $collapsedSeries,
                formatCounts: filtered.formatCounts,
                activeFormat: filtered.effectiveFormat,
                search: search,
                inventory: scope == .library ? library.inventory : LibraryInventory(),
                allowReimport: canPickFiles,
                busyBooks: fileActivity.bookIDs,
                isSelecting: isSelecting,
                selectedBookIDs: selectedBookIDs,
                onSelectFormat: setFormatFilter,
                onToggleSelect: toggleSelection,
                onOpen: open,
                onRename: beginRename,
                onRemove: requestDelete,
                onReimport: pickReplacement,
                onRecover: recover,
                onPickFiles: pickFiles,
                onClearSearch: { search = "" },
                onClearFormatFilter: { setFormatFilter(nil) },
                canActOnBook: canActOnBook,
                organizationActions: singleBookOrganizationActions,
                organizationHeader: listOrganizationHeader(
                    isSelecting: isSelecting, hidesSubfolders: !search.isEmpty, folderBookCounts: filtered.folderBookCounts
                ),
                gridOrganizationHeader: gridOrganizationHeader(
                    isSelecting: isSelecting, hidesSubfolders: !search.isEmpty, folderBookCounts: filtered.folderBookCounts
                ),
                scope: scope,
                hasOrganizationFilter: filtered.hasOrganizationFilter
            )
            .searchable(text: $search, prompt: "제목, 작가, 시리즈 검색")
            .overlay(alignment: .top) {
                if let request, request != preparedOrder?.request {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .accessibilityLabel("서재 정렬")
                        .allowsHitTesting(false)
                }
            }
            .task(id: request) {
                guard let request else {
                    preparedOrder = nil
                    return
                }
                guard request != preparedOrder?.request,
                      let order = try? await PreparedOrder.prepare(request, catalog: scopedGrid),
                      !Task.isCancelled,
                      PreparedOrder.Request(catalog: scopedGrid, sort: sort, organization: organizationQuery) == request
                else { return }
                preparedOrder = order
            }
        } else if library.status == .opening {
            ProgressView("서재를 여는 중…")
        } else if let failure = library.status.failure {
            ScrollView {
                VStack(spacing: ReadingSpacing.item) {
                    EmptyState(
                        title: "서재 저장소를 열 수 없어요",
                        message: "파일과 읽기 기록을 보호하기 위해 가져오기와 저장을 중지했어요. 다시 열어 보세요.",
                        systemImage: "folder.badge.questionmark",
                        actionTitle: "서재 다시 열기",
                        action: { Task { await library.retryOpen() } }
                    )
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if library.backupRestoreFailed {
                        Text("백업으로 되돌리지 못했어요. 지금 저장소는 그대로 있어요. 여유 공간을 확인한 뒤 다시 시도해 주세요.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if library.restoredLibraryStaysClosed {
                        Text("백업으로 되돌렸지만 이 버전에서는 아직 서재를 열지 못했어요. 앱을 업데이트한 뒤 다시 열어 보세요. 되돌리기 전 저장소도 그대로 보관하고 있어요.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let backupDate = library.restorableBackupDate {
                        LibraryBackupRestoreButton(library: library, backupDate: backupDate)
                    }
                }
                .padding(ReadingSpacing.gutter)
            }
        }
    }

    @ToolbarContentBuilder
    private func leadingToolbarItem(visibleIDs: Set<UUID>, allVisibleSelected: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if isSelecting {
                Button {
                    toggleSelectAll(visibleIDs: visibleIDs, allSelected: allVisibleSelected)
                } label: {
                    Text(allVisibleSelected ? "선택 해제" : "전체 선택")
                }
                .disabled(visibleIDs.isEmpty || isDeletingBulk)
                .accessibilityHint(Text(allVisibleSelected ? "선택한 책을 모두 해제해요." : "현재 표시된 책을 모두 선택해요."))
            } else if canSelectBooks {
                Button("선택") {
                    enterSelectionMode()
                }
                .accessibilityLabel(Text("여러 권 선택"))
                .accessibilityHint(Text("옮기거나 태그를 달거나 삭제할 책을 여러 권 선택해요."))
            }
        }
    }

    @ToolbarContentBuilder
    private var trailingToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if isSelecting {
                Button("완료") {
                    exitSelectionMode()
                }
                .fontWeight(.semibold)
                .disabled(isDeletingBulk)
            } else {
                if openTextMatch != nil {
                    Button {
                        showsTextSearch = true
                    } label: {
                        Label("서재 본문 검색", systemImage: "text.magnifyingglass")
                    }
                    .disabled(!library.canWrite)
                }

                Button {
                    wifiTransfer = WiFiTransferViewModel(library: library)
                } label: {
                    Label("Wi-Fi 전송", systemImage: "wifi")
                }
                .accessibilityLabel("Wi-Fi 전송")
                .accessibilityHint("같은 Wi-Fi에 연결된 기기에서 파일을 받아요.")
                .disabled(!library.canWrite || scope == .vaultUnlocked)

                Button(action: pickFiles) {
                    Label("파일 가져오기", systemImage: "plus")
                }
                .accessibilityLabel("파일 가져오기")
                .accessibilityHint("서재에 추가할 파일을 선택해요.")
                .disabled(!canPickFiles)

                libraryOptionsMenu(
                    displayMode: displayModeBinding,
                    sort: sortBinding,
                    hasAnnotations: openAnnotation != nil
                )
            }
        }
    }

    @ViewBuilder
    private var topStatusInset: some View {
        if isImporting || replacementActivity.isRunning || addedCount != nil || library.catalogRefreshFailed {
            VStack(spacing: ReadingSpacing.tight) {
                if isImporting || replacementActivity.isRunning || addedCount != nil {
                    Group {
                        if let importProgress, importProgress.total > 1 {
                            ProgressView(
                                value: Double(importProgress.completed), total: Double(importProgress.total)
                            ) {
                                Text("파일을 가져오는 중 (\(importProgress.completed) / \(importProgress.total))…")
                                    .font(.subheadline.monospacedDigit())
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 560)
                        } else if isImporting {
                            ProgressView("파일을 가져오는 중…")
                        } else if replacementActivity.isRunning {
                            ProgressView("파일을 복사하는 중…")
                        } else if let addedCount {
                            Label("\(addedCount)권을 서재에 추가했어요.", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.medium))
                                .symbolRenderingMode(.hierarchical)
                        }
                    }
                }
                if library.catalogRefreshFailed {
                    let refreshLayout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight))
                        : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingSpacing.item))
                    refreshLayout {
                        Text("변경 사항은 저장했지만 서재 목록을 새로 고치지 못했어요.")
                            .font(ReadingTypography.label)
                            .foregroundStyle(ReadingColor.text)
                            .fixedSize(horizontal: false, vertical: true)
                        if !dynamicTypeSize.isAccessibilitySize {
                            Spacer(minLength: 0)
                        }
                        Button("다시 불러오기") {
                            Task { await library.refreshCatalogIfNeeded() }
                        }
                        .font(ReadingTypography.label.weight(.semibold))
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                }
            }
            .padding(ReadingSpacing.item)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
    }

    private func handleVisibleIDsChange(_ visibleIDs: Set<UUID>) {
        if isSelecting {
            selectedBookIDs.formIntersection(visibleIDs)
            if showBulkDeleteConfirmation && !frozenBulkDeleteIDs.isSubset(of: visibleIDs) {
                showBulkDeleteConfirmation = false
                frozenBulkDeleteIDs.removeAll()
                bulkDeleteChangedNotice = true
            }
            if scopedCatalog.isEmpty {
                exitSelectionMode()
            }
        }
    }

    private func handleCatalogVersionChange(filtered: FilteredLibrary) {
        guard library.canWrite else { return }
        if let stored = storedFormatFilter,
           filtered.formatCounts.count < 2 || !filtered.formatCounts.contains(where: { $0.format == stored }) {
            formatFilterRawValue = ""
        }
        if isSelecting && scopedCatalog.isEmpty && !organization.isWriting {
            exitSelectionMode()
        }
    }

    private func bulkSelectionBar(visibleIDs: Set<UUID>) -> some View {
        let visibleSelected = selectedBookIDs.intersection(visibleIDs)
        let count = visibleSelected.count
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.item))
            : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingSpacing.item))
        return VStack(spacing: 0) {
            Divider()
            layout {
                Text(count == 0 ? "정리할 책을 선택하세요" : "\(count)권 선택됨")
                    .font(ReadingTypography.label.monospacedDigit())
                    .foregroundStyle(count == 0 ? ReadingColor.muted : ReadingColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)

                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 0)
                }

                Menu {
                    batchOrganizationActions(for: visibleSelected)
                    Button("선택한 책 삭제", role: .destructive) {
                        let targets = selectedBookIDs.intersection(currentVisibleIDs())
                        guard !targets.isEmpty, !isDeletingBulk else { return }
                        selectedBookIDs = targets
                        frozenBulkDeleteIDs = targets
                        showBulkDeleteConfirmation = true
                    }
                } label: {
                    HStack(spacing: ReadingSpacing.tight + 2) {
                        if isDeletingBulk || organization.isWriting {
                            ProgressView()
                                .accessibilityHidden(true)
                            Text("처리하는 중…")
                        } else {
                            Image(systemName: "ellipsis.circle")
                                .accessibilityHidden(true)
                            Text("선택한 책 정리")
                        }
                    }
                    .font(ReadingTypography.body.weight(.semibold))
                    .frame(
                        maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                        minHeight: ReadingSpacing.minTouchTarget
                    )
                    .padding(.horizontal, ReadingSpacing.item)
                }
                .buttonStyle(.borderedProminent)
                .disabled(count == 0 || isDeletingBulk || organization.isWriting)
                .accessibilityLabel(Text("선택한 책 정리"))
            }
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.item)
        }
        .background(.bar)
    }

    private func setFormatFilter(_ format: BookFormat?) {
        let raw = format?.rawValue ?? ""
        guard formatFilterRawValue != raw else { return }
        if reduceMotion {
            formatFilterRawValue = raw
        } else {
            withAnimation(FluidMotion.snappy) {
                formatFilterRawValue = raw
            }
        }
    }

    private func enterSelectionMode() {
        guard canSelectBooks else { return }
        selectedBookIDs.removeAll()
        frozenBulkDeleteIDs.removeAll()
        showBulkDeleteConfirmation = false
        if reduceMotion {
            isSelecting = true
        } else {
            withAnimation(FluidMotion.snappy) {
                isSelecting = true
            }
        }
    }

    private func exitSelectionMode() {
        showBulkDeleteConfirmation = false
        frozenBulkDeleteIDs.removeAll()
        selectedBookIDs.removeAll()
        if reduceMotion {
            isSelecting = false
        } else {
            withAnimation(FluidMotion.snappy) {
                isSelecting = false
            }
        }
    }

    private func toggleSelection(_ id: UUID) {
        guard isSelecting, !isDeletingBulk else { return }
        let update = {
            if selectedBookIDs.contains(id) {
                selectedBookIDs.remove(id)
            } else {
                selectedBookIDs.insert(id)
            }
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(FluidMotion.snappy, update)
        }
    }

    private func toggleSelectAll(visibleIDs: Set<UUID>, allSelected: Bool) {
        guard isSelecting, !isDeletingBulk else { return }
        let update = {
            if allSelected {
                selectedBookIDs.removeAll()
            } else {
                selectedBookIDs = visibleIDs
            }
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(FluidMotion.snappy, update)
        }
    }

    private func beginRename(_ book: Book) {
        guard canActOnBook(book) else { return }
        renamingBook = book
    }

    private func canActOnBook(_ book: Book) -> Bool {
        library.canWrite && !isSelecting && !isDeletingBulk && scope.includes(book)
            && scopedCatalog.contains { $0.id == book.id }
    }

    @ViewBuilder
    private func singleBookOrganizationActions(_ book: Book) -> some View {
        let ids: Set<UUID> = [book.id]
        if book.folderID != nil || !library.folders.isEmpty {
            Menu {
                if book.folderID != nil {
                    Button("폴더에서 빼기", systemImage: "folder") {
                        runSingleBookOrganizationWrite(book) { try await library.moveBooks(ids, toFolder: nil) }
                    }
                }
                let tree = LibraryOrganizer.FolderTree(library.folders)
                let destinations = library.folders.map { folder in
                    (id: folder.id, path: tree.breadcrumb(for: folder.id).map(\.name).joined(separator: " / "))
                }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                ForEach(destinations, id: \.id) { destination in
                    Button {
                        runSingleBookOrganizationWrite(book) { try await library.moveBooks(ids, toFolder: destination.id) }
                    } label: {
                        membershipLabel(destination.path, included: book.folderID == destination.id)
                    }
                    .disabled(book.folderID == destination.id)
                }
            } label: {
                Label("폴더로 옮기기", systemImage: "folder")
            }
        }
        if !library.tags.isEmpty {
            Menu {
                ForEach(library.tags) { tag in
                    let assigned = book.tagIDs.contains(tag.id)
                    Button {
                        runSingleBookOrganizationWrite(book) { try await library.setTag(tag.id, on: ids, assigned: !assigned) }
                    } label: {
                        membershipLabel(tag.name, included: assigned)
                    }
                }
            } label: {
                Label("태그", systemImage: "tag")
            }
        }
        if !library.collections.isEmpty {
            Menu {
                ForEach(library.collections) { collection in
                    let included = collection.bookIDs.contains(book.id)
                    Button {
                        runSingleBookOrganizationWrite(book) {
                            try await library.setCollectionMembership(collection.id, on: ids, included: !included)
                        }
                    } label: {
                        membershipLabel(collection.name, included: included)
                    }
                }
            } label: {
                Label("모음집", systemImage: "square.stack")
            }
        }
        if scope == .vaultUnlocked {
            Button("일반 서재로 옮기기", systemImage: "lock.open") {
                runSingleBookOrganizationWrite(book) { try await library.moveBooksToVault(ids, intoVault: false) }
            }
        } else {
            Button {
                guard canActOnBook(book), !organization.isWriting else { return }
                if book.storageMode == .linked {
                    organization.message = LibraryOrganizationError.linkedCannotEnterVault.localizedDescription
                } else if privacyLock.isEnabled {
                    organization.vaultRequest = VaultRequest(bookIDs: ids)
                } else {
                    showsPrivacyLockSettings = true
                }
            } label: {
                Label("비밀 서재로 옮기기", systemImage: "lock")
            }
        }
    }

    @ViewBuilder
    private func membershipLabel(_ name: String, included: Bool) -> some View {
        if included {
            Label(name, systemImage: "checkmark")
        } else {
            Text(name)
        }
    }

    private func runSingleBookOrganizationWrite(_ book: Book, _ operation: @escaping @MainActor () async throws -> Void) {
        guard canActOnBook(book), !organization.isWriting else { return }
        organization.isWriting = true
        Task {
            defer { organization.isWriting = false }
            guard canActOnBook(book) else { return }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                if !book.isSecretVault || library.isVaultUnlocked { organization.message = error.localizedDescription }
            }
        }
    }

    private struct ReplacementRequest: Equatable {
        let request: UUID
        let bookID: UUID
    }

    private func pickReplacement(_ id: UUID) {
        guard canPickFiles, !isSelecting, pendingReplacement == nil, library.inventory.missing.contains(id),
              fileActivity.begin(id) else { return }
        guard let request = replacementPicker.present() else {
            fileActivity.finish(id)
            return
        }
        pendingReplacement = ReplacementRequest(request: request, bookID: id)
    }

    private func cancelReplacement(_ request: UUID) {
        guard let pending = pendingReplacement, pending.request == request else { return }
        pendingReplacement = nil
        fileActivity.finish(pending.bookID)
    }

    private func finishPickingReplacement(_ request: UUID, _ files: [DeliveredFile]) {
        guard let pending = pendingReplacement, pending.request == request else {
            files.forEach(FileImportService.discardDelivery)
            if !files.isEmpty, !replacementPicker.isActive, pendingReplacement == nil {
                replacementFailure = String(localized: "선택한 파일이 늦게 전달되어 이미 끝난 요청이라 사용하지 않았어요. ‘다시 가져오기’를 눌러 파일을 다시 선택해 주세요.")
            }
            return
        }
        guard let file = files.first else {
            cancelReplacement(request)
            return
        }
        files.dropFirst().forEach(FileImportService.discardDelivery)
        pendingReplacement = nil
        replacementActivity.begin()
        Task {
            defer {
                FileImportService.discardDelivery(file)
                replacementActivity.end()
                fileActivity.finish(pending.bookID)
            }
            do {
                let store = try await library.store()
                _ = try await FileImportService.importDelivered(file, replacing: pending.bookID, into: store)
                library.refreshCatalog()
            } catch is CancellationError {
            } catch {
                replacementFailure = FileImportService.failureReport(for: file, error: error)
            }
            await library.refreshInventory()
        }
    }

    private func currentVisibleIDs() -> Set<UUID> {
        let query = organizationQuery
        let request = PreparedOrder.Request(catalog: scopedGrid, sort: sort, organization: query)
        return filteredCatalog(query: query, request: request).visibleIDs
    }

    private func filteredCatalog(query: OrganizationQuery, request: PreparedOrder.Request?) -> FilteredLibrary {
        let cache = query.scope == .vaultUnlocked ? library.vaultFilterCache : filterCache
        let available = request?.displayOrder(whilePreparing: preparedOrder)
        let order = request == nil ? sort : (available?.request.sort ?? .recent)
        return cache.resolve(
            catalog: scopedGrid, search: search, sort: order, storedFormat: storedFormatFilter,
            organization: query, groupSeries: groupsSeries, prepared: available
        )
    }

    func resetVaultBrowsing() {
        organization.inVault = false
        organization.resetFilters()
        search = ""
        collapsedSeries.removeAll()
        renamingBook = nil
        pendingDeletion = nil
        showBulkDeleteConfirmation = false
        deleteCleanupWarning = nil
        exitSelectionMode()
    }

    func beginVaultBrowsing() {
        resetVaultBrowsing()
        organization.inVault = true
    }

    private func confirmBulkDelete() {
        let frozen = frozenBulkDeleteIDs
        frozenBulkDeleteIDs.removeAll()
        showBulkDeleteConfirmation = false
        guard !frozen.isEmpty, !isDeletingBulk else { return }
        let liveVisibleIDs = currentVisibleIDs()
        guard frozen.isSubset(of: liveVisibleIDs) else {
            selectedBookIDs.formIntersection(liveVisibleIDs)
            bulkDeleteChangedNotice = true
            return
        }
        isDeletingBulk = true
        let wasVault = scope == .vaultUnlocked
        Task {
            defer { isDeletingBulk = false }
            do {
                let summary = try await library.deleteBooks(frozen)
                exitSelectionMode()
                if summary.hasRemainingCleanup && (!wasVault || library.isVaultUnlocked) {
                    deleteCleanupWarning = summary
                }
            } catch {
                deleteFailure = true
                library.refreshCatalog()
            }
            await library.refreshInventory()
        }
    }

    private func requestDelete(_ ids: [UUID]) {
        let unique = Array(Set(ids))
        guard library.canWrite, !unique.isEmpty else { return }
        let title = unique.count == 1
            ? scopedCatalog.first(where: { $0.id == unique[0] })?.book.title
            : nil
        pendingDeletion = PendingBookDeletion(ids: unique, title: title)
    }

    private func delete(_ ids: [UUID]) {
        let targetIDs = Set(ids)
        let wasVault = scope == .vaultUnlocked
        guard !targetIDs.isEmpty else { return }
        Task {
            do {
                let summary = try await library.deleteBooks(targetIDs)
                if summary.hasRemainingCleanup && (!wasVault || library.isVaultUnlocked) {
                    deleteCleanupWarning = summary
                }
            } catch {
                deleteFailure = true
                library.refreshCatalog()
            }
            await library.refreshInventory()
        }
    }

    private func recover(_ book: Book) {
        guard library.canWrite,
              library.inventory.orphans.contains(where: { $0.relativePath == book.relativePath }),
              fileActivity.begin(book.id) else { return }
        Task {
            defer { fileActivity.finish(book.id) }
            do {
                let verified = try await RecoveryContentCheck.verify(book)
                defer { verified.discard() }
                try await library.write { try await $0.recover(book, verified: verified) }
            } catch is CancellationError {
            } catch let error as FileImportError {
                recoveryFailure = error.errorDescription
            } catch {
                recoveryFailure = String(localized: "서재 파일에 접근할 수 있는지 확인한 뒤 다시 시도해 주세요.")
            }
            await library.refreshInventory()
        }
    }
}
