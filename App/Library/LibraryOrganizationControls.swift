import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI

enum LibraryDisplayMode: String, CaseIterable, Identifiable {
    case list
    case grid

    var id: Self { self }

    var displayTitle: String {
        switch self {
        case .list: return String(localized: "목록 보기")
        case .grid: return String(localized: "그리드 보기")
        }
    }

    var systemImage: String {
        switch self {
        case .list: return "list.bullet"
        case .grid: return "square.grid.2x2"
        }
    }
}

enum LibrarySmartFilter: Hashable, CaseIterable {
    case all, reading, finished, unread, recent

    var query: LibraryOrganizer.SmartCollection {
        switch self {
        case .all: return .all
        case .reading: return .reading
        case .finished: return .finished
        case .unread: return .unread
        case .recent: return .recent
        }
    }

    var displayTitle: String {
        switch self {
        case .all: return String(localized: "전체 책")
        case .reading: return String(localized: "읽는 중")
        case .finished: return String(localized: "다 읽음")
        case .unread: return String(localized: "아직 안 읽음")
        case .recent: return String(localized: "최근 30일")
        }
    }
}

struct OrganizationUIState {
    var inVault = false
    var folderID: UUID?
    var smart: LibrarySmartFilter = .all
    var collectionID: UUID?
    var tagIDs: Set<UUID> = []
    var tagMatch: LibraryOrganizer.TagMatch = .all
    var editor: OrganizationEditorItem?
    var removal: OrganizationItem?
    var vaultRequest: VaultRequest?
    var message: String?
    var isWriting = false

    mutating func resetFilters() {
        folderID = nil
        smart = .all
        collectionID = nil
        tagIDs = []
        editor = nil
        removal = nil
        message = nil
    }
}

struct OrganizationEditorItem: Identifiable {
    let item: OrganizationItem
    let isNew: Bool
    var id: UUID { item.id }
}

enum OrganizationItem: Identifiable {
    case folder(BookFolder), tag(BookTag), collection(BookCollection)

    var id: UUID {
        switch self {
        case let .folder(value): return value.id
        case let .tag(value): return value.id
        case let .collection(value): return value.id
        }
    }

    var name: String {
        switch self {
        case let .folder(value): return value.name
        case let .tag(value): return value.name
        case let .collection(value): return value.name
        }
    }

    var kind: String {
        switch self {
        case .folder: return String(localized: "폴더")
        case .tag: return String(localized: "태그")
        case .collection: return String(localized: "모음집")
        }
    }

    var deleteMessage: String {
        switch self {
        case .folder: return String(localized: "책과 하위 폴더는 상위 폴더로 옮겨져요. 책은 삭제하지 않아요.")
        case .tag: return String(localized: "이 태그를 사용 중인 책에서도 태그를 떼요. 책은 삭제하지 않아요.")
        case .collection: return String(localized: "모음집만 삭제해요. 담아 둔 책은 서재에 남아요.")
        }
    }
}

struct VaultRequest: Identifiable {
    let id = UUID()
    /// Nil opens the vault; otherwise authenticate and move these books without showing the vault.
    var bookIDs: Set<UUID>?
}

extension LibraryView {
    var scope: LibraryOrganizer.Scope {
        organization.inVault && library.isVaultUnlocked ? .vaultUnlocked : .library
    }

    var scopedGrid: LibraryCatalogScope {
        scope == .vaultUnlocked ? library.vaultGrid : library.publicGrid
    }

    var scopedCatalog: [LibraryCatalogRow] { scopedGrid.rows }

    private var folderTree: LibraryOrganizer.FolderTree { .init(library.folders) }
    private var folder: BookFolder? {
        organization.folderID.flatMap { id in library.folders.first { $0.id == id } }
    }
    private var collection: BookCollection? {
        organization.collectionID.flatMap { id in library.collections.first { $0.id == id } }
    }

    var organizationQuery: OrganizationQuery {
        OrganizationQuery(
            scope: scope, folderID: folder?.id, smart: organization.smart.query, collectionBookIDs: collection?.bookIDs,
            tagIDs: organization.tagIDs.intersection(library.tags.map(\.id)), tagMatch: organization.tagMatch
        )
    }

    func organizationPresentation<Content: View>(_ content: Content) -> some View {
        content
            .proUpgradeSheet($upgradeFeature)
            .navigationDestination(isPresented: $showsPrivacyLockSettings) {
                PrivacyLockSettingsView()
            }
            .sheet(item: $organization.vaultRequest) { request in
                VaultUnlockView(onAuthenticated: {
                    library.unlockVault(using: privacyLock)
                    guard library.isVaultUnlocked else { return }
                    if let ids = request.bookIDs {
                        moveToVault(ids)
                    } else {
                        beginVaultBrowsing()
                    }
                }, openLockSettings: { showsPrivacyLockSettings = true })
                .safeAreaInset(edge: .bottom) {
                    if request.bookIDs != nil {
                        Text("비밀 서재로 옮기면 이 책의 AI 번역 용어집과 번역·패널·선명화 캐시가 삭제돼요.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                    }
                }
            }
            .sheet(item: $organization.editor) { entry in
                OrganizationNameEditor(entry: entry) { name in try await save(entry, name: name) }
            }
            .confirmationDialog(
                "삭제할까요?", isPresented: Binding(
                    get: { organization.removal != nil },
                    set: { if !$0 { organization.removal = nil } }
                ),
                titleVisibility: .visible, presenting: organization.removal
            ) { item in
                Button("삭제", role: .destructive) { remove(item) }
                Button("취소", role: .cancel) {}
            } message: { item in
                Text("‘\(item.name)’ \(item.kind)을(를) 삭제해요.\n\(item.deleteMessage)")
            }
            .alert("서재 정리", isPresented: Binding(
                get: { organization.message != nil },
                set: { if !$0 { organization.message = nil } }
            )) {
                Button("확인", role: .cancel) {}
            } message: {
                Text(organization.message ?? "")
            }
    }

    private var hasActiveOrganizationFilter: Bool {
        organization.smart != .all || collection != nil || !organizationQuery.tagIDs.isEmpty
    }

    func libraryOptionsMenu(
        displayMode: Binding<LibraryDisplayMode>,
        sort: Binding<LibrarySort>,
        hasAnnotations: Bool
    ) -> some View {
        Menu {
            Section {
                Picker("보기 방식", selection: displayMode) {
                    ForEach(LibraryDisplayMode.allCases) { mode in
                        Label(mode.displayTitle, systemImage: mode.systemImage).tag(mode)
                    }
                }
                .pickerStyle(.inline)
            }
            Section {
                Menu {
                    Picker("모아 보기", selection: Binding(
                        get: { organization.smart },
                        set: {
                            organization.smart = $0
                            organization.folderID = nil
                            organization.collectionID = nil
                        }
                    )) {
                        ForEach(LibrarySmartFilter.allCases, id: \.self) { filter in
                            Text(filter.displayTitle).tag(filter)
                        }
                    }
                } label: {
                    Label(
                        organization.smart == .all
                            ? String(localized: "모아 보기")
                            : String(localized: "모아 보기 · \(organization.smart.displayTitle)"),
                        systemImage: "line.3.horizontal.decrease.circle"
                    )
                }
                if !library.collections.isEmpty {
                    Menu {
                        Picker("내 모음집", selection: Binding(
                            get: { collection?.id },
                            set: {
                                organization.collectionID = $0
                                organization.smart = .all
                                organization.folderID = nil
                            }
                        )) {
                            Text("선택 안 함").tag(nil as UUID?)
                            ForEach(library.collections) { item in Text(item.name).tag(Optional(item.id)) }
                        }
                    } label: {
                        Label(
                            collection.map { String(localized: "모음집 · \($0.name)") } ?? String(localized: "내 모음집"),
                            systemImage: "rectangle.stack"
                        )
                    }
                }
                if !library.tags.isEmpty {
                    Menu {
                        ForEach(library.tags) { tag in
                            let active = organization.tagIDs.contains(tag.id)
                            Button {
                                if active { organization.tagIDs.remove(tag.id) }
                                else { organization.tagIDs.insert(tag.id) }
                            } label: {
                                if active {
                                    Label(tag.name, systemImage: "checkmark")
                                } else {
                                    Text(tag.name)
                                }
                            }
                        }
                        Divider()
                        Picker("태그 조건", selection: $organization.tagMatch) {
                            Text("모두 포함 (AND)").tag(LibraryOrganizer.TagMatch.all)
                            Text("하나라도 포함 (OR)").tag(LibraryOrganizer.TagMatch.any)
                        }
                        if !organization.tagIDs.isEmpty {
                            Button("선택한 태그 지우기", role: .destructive) {
                                organization.tagIDs.removeAll()
                            }
                        }
                    } label: {
                        Label(
                            organizationQuery.tagIDs.isEmpty
                                ? String(localized: "태그 필터")
                                : String(localized: "태그 필터 · \(organizationQuery.tagIDs.count)개"),
                            systemImage: "tag"
                        )
                    }
                }
                if hasActiveOrganizationFilter {
                    Button("필터 초기화", systemImage: "arrow.counterclockwise") {
                        organization.smart = .all
                        organization.collectionID = nil
                        organization.tagIDs.removeAll()
                    }
                }
            }
            Section {
                Menu {
                    Picker("정렬", selection: sort) {
                        ForEach(LibrarySort.allCases, id: \.self) { order in
                            Text(order.displayTitle).tag(order)
                        }
                    }
                } label: {
                    Label(String(localized: "정렬 · \(sort.wrappedValue.displayTitle)"), systemImage: "arrow.up.arrow.down")
                }
                Toggle(isOn: pro.toggle($groupsSeries, .autoSeries)) {
                    ProMenuLabel("시리즈로 묶기", locked: !groupsSeries && pro.isLocked(.autoSeries))
                }
            }
            Section {
                Menu {
                    organizationManagementItems
                } label: {
                    Label("서재 관리", systemImage: "folder.badge.gearshape")
                }
                if hasAnnotations {
                    Button {
                        showsAnnotations = true
                    } label: {
                        Label("형광펜·메모", systemImage: "highlighter")
                    }
                    .disabled(!library.canWrite)
                }
                // Opening the vault stays free: books already in it must stay readable without Pro.
                if scope == .vaultUnlocked {
                    Button("비밀 서재 잠그기", systemImage: "lock") {
                        library.lockVault()
                        resetVaultBrowsing()
                    }
                } else {
                    Button("비밀 서재 열기", systemImage: "lock") {
                        requestVaultAccess()
                    }
                }
            }
        } label: {
            Label("서재 설정", systemImage: hasActiveOrganizationFilter ? "ellipsis.circle.fill" : "ellipsis.circle")
        }
        .disabled(!library.canWrite || organization.isWriting)
        .accessibilityLabel("서재 설정")
        .accessibilityHint("보기 방식, 모아 보기, 정렬과 서재 관리를 열어요.")
    }

    @ViewBuilder
    func listOrganizationHeader(isSelecting: Bool, hidesSubfolders: Bool, folderBookCounts: [UUID: Int]) -> some View {
        if !isSelecting {
            if hasActiveOrganizationFilter {
                Section {
                    activeFilterBar
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }
            if organization.smart == .all && collection == nil {
                folderSection(hidesSubfolders: hidesSubfolders, folderBookCounts: folderBookCounts)
            }
        }
    }

    @ViewBuilder
    func gridOrganizationHeader(isSelecting: Bool, hidesSubfolders: Bool, folderBookCounts: [UUID: Int]) -> some View {
        if !isSelecting {
            if hasActiveOrganizationFilter {
                activeFilterBar
            }
            if organization.smart == .all && collection == nil {
                gridFolderStrip(hidesSubfolders: hidesSubfolders, folderBookCounts: folderBookCounts)
            }
        }
    }

    private var activeFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if organization.smart != .all {
                    activeFilterChip(title: organization.smart.displayTitle) {
                        organization.smart = .all
                    }
                }
                if let activeCollection = collection {
                    activeFilterChip(title: activeCollection.name, icon: "rectangle.stack") {
                        organization.collectionID = nil
                    }
                }
                let selectedTags = library.tags.filter { organizationQuery.tagIDs.contains($0.id) }
                ForEach(selectedTags) { tag in
                    activeFilterChip(title: tag.name, icon: "tag") {
                        organization.tagIDs.remove(tag.id)
                    }
                }
            }
            .padding(.horizontal, ReadingSpacing.gutter)
        }
    }

    private func activeFilterChip(title: String, icon: String? = nil, onClear: @escaping () -> Void) -> some View {
        Button(action: onClear) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .font(ReadingTypography.label.weight(.semibold))
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .opacity(0.8)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Color(uiColor: .systemBackground))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule(style: .continuous).fill(Color.primary))
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("\(title) 필터 해제"))
    }

    @ViewBuilder
    private func gridFolderStrip(hidesSubfolders: Bool, folderBookCounts: [UUID: Int]) -> some View {
        let tree = folderTree
        let currentFolder = folder
        let path = currentFolder.map { tree.breadcrumb(for: $0.id) } ?? []
        let children = hidesSubfolders ? [] : tree.children(of: currentFolder?.id)
        if !path.isEmpty || !children.isEmpty {
            VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                if let current = path.last {
                    HStack(spacing: ReadingSpacing.compact) {
                        Button {
                            organization.folderID = current.parentID
                        } label: {
                            Label("상위 폴더", systemImage: "arrow.up.left")
                                .font(ReadingTypography.label.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        Menu {
                            Button("서재 홈") { organization.folderID = nil }
                            ForEach(path.dropLast()) { ancestor in
                                Button(ancestor.name) { organization.folderID = ancestor.id }
                            }
                        } label: {
                            Label(current.name, systemImage: "folder.fill")
                                .font(ReadingTypography.label.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, ReadingSpacing.gutter)
                }
                if !children.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: ReadingSpacing.compact) {
                            ForEach(children) { child in
                                let count = tree.descendants(of: child.id).reduce(folderBookCounts[child.id, default: 0]) {
                                    $0 + folderBookCounts[$1.id, default: 0]
                                }
                                Button {
                                    organization.folderID = child.id
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder.fill")
                                            .foregroundStyle(Color.accentColor)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(child.name)
                                                .font(ReadingTypography.label.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("\(count)권")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                                .accessibilityHint("폴더 열기")
                            }
                        }
                        .padding(.horizontal, ReadingSpacing.gutter)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func folderSection(hidesSubfolders: Bool, folderBookCounts: [UUID: Int]) -> some View {
        let tree = folderTree
        let currentFolder = folder
        let path = currentFolder.map { tree.breadcrumb(for: $0.id) } ?? []
        let children = hidesSubfolders ? [] : tree.children(of: currentFolder?.id)
        if !path.isEmpty || !children.isEmpty {
            Section {
                if let current = path.last {
                    Menu {
                        Button("서재 홈") { organization.folderID = nil }
                        ForEach(path.dropLast()) { ancestor in
                            Button(ancestor.name) { organization.folderID = ancestor.id }
                        }
                    } label: {
                        Label(current.name, systemImage: "folder")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                            .accessibilityLabel("현재 폴더: \(current.name)")
                    }
                    Button {
                        organization.folderID = current.parentID
                    } label: {
                        Label("상위 폴더", systemImage: "arrow.up.left")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                }
                ForEach(children) { child in
                    Button {
                        organization.folderID = child.id
                    } label: {
                        let count = tree.descendants(of: child.id).reduce(folderBookCounts[child.id, default: 0]) {
                            $0 + folderBookCounts[$1.id, default: 0]
                        }
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(child.name).foregroundStyle(.primary)
                                Text("\(count)권").font(.subheadline).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "folder").accessibilityHidden(true)
                        }
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("폴더 열기")
                }
            } header: {
                Text("폴더")
            }
        }
    }

    /// Creating past the free allowance needs Pro; existing items stay usable either way.
    private func creation(_ kind: OrganizationItemKind) -> GateDecision {
        let count: Int
        switch kind {
        case .folder: count = library.folders.count
        case .collection: count = library.collections.count
        case .tag: count = library.tags.count
        }
        return ProPolicy.creationDecision(kind, existingCount: count, isPro: pro.allows(.unlimitedOrganization))
    }

    @ViewBuilder
    private var organizationManagementItems: some View {
        Button {
            pro.run(creation(.folder)) {
                organization.editor = OrganizationEditorItem(
                    item: .folder(BookFolder(name: "", parentID: folder?.id)), isNew: true
                )
            }
        } label: {
            ProMenuLabel("새 폴더", locked: !creation(.folder).isAllowed)
        }
        .disabled(folder.map { folderTree.breadcrumb(for: $0.id).count >= LibraryOrganizer.FolderTree.maxDepth } ?? false)
        if let folder {
            Menu("현재 폴더 관리") {
                itemActions(.folder(folder))
                Menu("폴더 옮기기") {
                    let tree = folderTree
                    folderDestinations(where: { folder.parentID != $0 && tree.canMoveFolder(folder.id, to: $0) }) { parent in
                        var value = folder
                        value.parentID = parent
                        let moved = value
                        runOrganizationWrite { try await library.saveFolder(moved) }
                    }
                }
            }
        }
        Menu("태그 관리") {
            Button {
                pro.run(creation(.tag)) {
                    organization.editor = OrganizationEditorItem(item: .tag(BookTag(name: "")), isNew: true)
                }
            } label: {
                ProMenuLabel("새 태그", locked: !creation(.tag).isAllowed)
            }
            ForEach(library.tags) { tag in
                Menu(tag.name) { itemActions(.tag(tag)) }
            }
        }
        Menu("모음집 관리") {
            Button {
                pro.run(creation(.collection)) {
                    organization.editor = OrganizationEditorItem(item: .collection(BookCollection(name: "")), isNew: true)
                }
            } label: {
                ProMenuLabel("새 모음집", locked: !creation(.collection).isAllowed)
            }
            ForEach(library.collections) { collection in
                Menu(collection.name) { itemActions(.collection(collection)) }
            }
        }
        Button {
            pro.run(.autoSeries) {
                let currentScope = scope
                runOrganizationWrite {
                    let count = try await library.fillMissingSeries(scope: currentScope)
                    if currentScope == .library || library.isVaultUnlocked {
                        organization.message = count == 0
                            ? String(localized: "새로 정리할 시리즈 정보가 없어요.")
                            : String(localized: "\(count)권의 제목에서 시리즈 정보를 채웠어요.")
                    }
                }
            }
        } label: {
            ProMenuLabel("시리즈 정보 정리", locked: pro.isLocked(.autoSeries))
        }
    }

    @ViewBuilder
    private func itemActions(_ item: OrganizationItem) -> some View {
        Button("이름 바꾸기") { organization.editor = OrganizationEditorItem(item: item, isNew: false) }
        Button("삭제", role: .destructive) { organization.removal = item }
    }

    @ViewBuilder
    private func folderDestinations(
        where allowed: (UUID?) -> Bool, pick: @escaping (UUID?) -> Void
    ) -> some View {
        if allowed(nil) { Button("서재 홈") { pick(nil) } }
        ForEach(library.folders
            .filter { allowed($0.id) }
            .map { FolderDestination(id: $0.id, path: folderTree.breadcrumb(for: $0.id).map(\.name).joined(separator: " / ")) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) { destination in
            Button(destination.path) { pick(destination.id) }
        }
    }

    @ViewBuilder
    func batchOrganizationActions(for ids: Set<UUID>) -> some View {
        Menu("폴더로 옮기기") {
            folderDestinations(where: { _ in true }) { id in
                runOrganizationWrite { try await library.moveBooks(ids, toFolder: id) }
            }
        }
        if !library.tags.isEmpty {
            Menu("태그 달기") {
                ForEach(library.tags) { tag in
                    Button(tag.name) { runOrganizationWrite { try await library.setTag(tag.id, on: ids, assigned: true) } }
                }
            }
            Menu("태그 떼기") {
                ForEach(library.tags) { tag in
                    Button(tag.name) { runOrganizationWrite { try await library.setTag(tag.id, on: ids, assigned: false) } }
                }
            }
        }
        if !library.collections.isEmpty {
            Menu("모음집에 담기") {
                ForEach(library.collections) { collection in
                    Button(collection.name) {
                        runOrganizationWrite { try await library.setCollectionMembership(collection.id, on: ids, included: true) }
                    }
                }
            }
            if let collection {
                Button("이 모음집에서 빼기") {
                    runOrganizationWrite { try await library.setCollectionMembership(collection.id, on: ids, included: false) }
                }
            }
        }
        if scope == .vaultUnlocked {
            Button("일반 서재로 옮기기", systemImage: "lock.open") {
                runOrganizationWrite { try await library.moveBooksToVault(ids, intoVault: false) }
            }
        } else {
            Button {
                pro.run(.secretVault) {
                    if scopedCatalog.contains(where: { ids.contains($0.id) && $0.book.storageMode == .linked }) {
                        organization.message = LibraryOrganizationError.linkedCannotEnterVault.localizedDescription
                    } else {
                        requestVaultAccess(moving: ids)
                    }
                }
            } label: {
                ProMenuLabel("비밀 서재로 옮기기", systemImage: "lock", locked: pro.isLocked(.secretVault))
            }
        }
    }

    private func requestVaultAccess(moving ids: Set<UUID>? = nil) {
        if privacyLock.isEnabled {
            organization.vaultRequest = VaultRequest(bookIDs: ids)
        } else {
            showsPrivacyLockSettings = true
        }
    }

    private func moveToVault(_ ids: Set<UUID>) {
        runOrganizationWrite {
            defer { library.lockVault() }
            try await library.moveBooksToVault(ids, intoVault: true)
        }
    }

    private func runOrganizationWrite(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !organization.isWriting else { return }
        let startedInVault = scope == .vaultUnlocked
        organization.isWriting = true
        Task {
            defer { organization.isWriting = false }
            do {
                if startedInVault && !library.isVaultUnlocked { return }
                try await operation()
            } catch is CancellationError {
            } catch {
                if !startedInVault || library.isVaultUnlocked {
                    organization.message = error.localizedDescription
                }
            }
        }
    }

    private func save(_ entry: OrganizationEditorItem, name: String) async throws {
        switch entry.item {
        case .folder(var value) where entry.isNew:
            value.name = name
            try await library.saveFolder(value)
        case .folder(let value):
            try await library.renameFolder(value.id, name: name)
        case .tag(var value) where entry.isNew:
            value.name = name
            try await library.saveTag(value)
        case .tag(let value):
            try await library.renameTag(value.id, name: name)
        case .collection(var value) where entry.isNew:
            value.name = name
            try await library.saveCollection(value)
        case .collection(let value):
            try await library.renameCollection(value.id, name: name)
        }
    }

    private func remove(_ item: OrganizationItem) {
        runOrganizationWrite {
            switch item {
            case .folder(let value):
                try await library.deleteFolder(value.id)
                if organization.folderID == value.id { organization.folderID = value.parentID }
            case .tag(let value):
                try await library.deleteTag(value.id)
                organization.tagIDs.remove(value.id)
            case .collection(let value):
                try await library.deleteCollection(value.id)
                if organization.collectionID == value.id { organization.collectionID = nil }
            }
        }
    }
}

private struct FolderDestination: Identifiable {
    let id: UUID
    let path: String
}

@MainActor
private struct OrganizationNameEditor: View {
    let entry: OrganizationEditorItem
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(entry: OrganizationEditorItem, save: @escaping (String) async throws -> Void) {
        self.entry = entry
        self.save = save
        _name = State(initialValue: entry.isNew ? "" : entry.item.name)
    }

    var body: some View {
        let item = entry.item
        NavigationStack {
            Form {
                TextField("이름", text: $name)
                    .frame(minHeight: 44)
                    .onSubmit(submit)
                if saving { ProgressView("저장 중…") }
                if let errorMessage { Text(errorMessage).foregroundStyle(.primary) }
            }
            .navigationTitle(entry.isNew ? "새 \(item.kind)" : "\(item.kind) 이름 바꾸기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) { Button("저장", action: submit).disabled(!canSave) }
            }
        }
    }

    private var canSave: Bool { !saving && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard canSave else { return }
        saving = true
        errorMessage = nil
        let entered = name
        Task {
            defer { saving = false }
            do {
                try await save(entered)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
