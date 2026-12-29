import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

extension LibraryView {
    @MainActor
    struct LibraryRows<OrganizationHeader: View, GridOrganizationHeader: View, BookOrganizationActions: View>: View {
        let displayMode: LibraryDisplayMode
        let recordCount: Int
        let visible: [LibraryCatalogRow]
        let seriesRows: [SeriesRow]?
        @Binding var collapsedSeries: Set<String>
        let formatCounts: [FormatCount]
        let activeFormat: BookFormat?
        let search: String
        let inventory: LibraryInventory
        let allowReimport: Bool
        let busyBooks: Set<UUID>
        let isSelecting: Bool
        let selectedBookIDs: Set<UUID>
        let onSelectFormat: (BookFormat?) -> Void
        let onToggleSelect: (UUID) -> Void
        let onOpen: (ReadingSelection) -> Void
        let onRename: (Book) -> Void
        let onRemove: ([UUID]) -> Void
        let onReimport: (UUID) -> Void
        let onRecover: (Book) -> Void
        let onPickFiles: () -> Void
        let onClearSearch: () -> Void
        let onClearFormatFilter: () -> Void
        let canActOnBook: (Book) -> Bool
        let organizationActions: (Book) -> BookOrganizationActions
        let organizationHeader: OrganizationHeader
        let gridOrganizationHeader: GridOrganizationHeader
        let scope: LibraryOrganizer.Scope
        let hasOrganizationFilter: Bool

        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
            switch displayMode {
            case .list:
                List {
                    organizationHeader
                    headerRows
                    orphanSection(term: term)
                    if let seriesRows {
                        groupedRows(seriesRows)
                    } else {
                        ForEach(visible, id: \.id) { record in bookRow(for: record) }
                    }
                    emptyRow(term: term)
                }
                .listStyle(.plain)
            case .grid:
                GeometryReader { proxy in
                    let grid = ShelfGrid(
                        in: proxy.size.width - 2 * ReadingSpacing.gutter,
                        accessibility: dynamicTypeSize.isAccessibilitySize
                    )
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: ReadingSpacing.item) {
                            gridOrganizationHeader
                            gridHeaderRows
                            gridOrphanSection(term: term)
                            if let seriesRows {
                                groupedGrid(seriesRows, grid: grid)
                            } else if !visible.isEmpty {
                                LazyVGrid(columns: grid.columns, spacing: 18) {
                                    ForEach(visible, id: \.id) { record in
                                        bookGridItem(for: record, width: grid.coverWidth)
                                    }
                                }
                                .padding(.horizontal, ReadingSpacing.gutter)
                            }
                            if showsEmptyState(term: term) {
                                emptyStateView(term: term)
                                    .padding(.horizontal, ReadingSpacing.gutter)
                                    .padding(.vertical, ReadingSpacing.item)
                            }
                        }
                        .padding(.vertical, ReadingSpacing.compact)
                    }
                }
            }
        }

        private func showsEmptyState(term: String) -> Bool {
            visible.isEmpty
                && (hasOrganizationFilter || inventory.orphans.isEmpty || !term.isEmpty || activeFormat != nil)
                && !inventory.unfinishedImports
                && inventory.recoveryConflicts.isEmpty
        }

        @ViewBuilder
        private var gridHeaderRows: some View {
            if !inventory.recoveryConflicts.isEmpty {
                Label("파일 복구 충돌이 생겼어요. 일치 여부를 확인할 수 없는 파일은 모두 그대로 보관했어요.", systemImage: "exclamationmark.triangle")
                    .font(ReadingTypography.label)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, ReadingSpacing.gutter)
                    .accessibilityElement(children: .combine)
            }
            if inventory.unfinishedImports {
                Text("완료하지 못한 가져오기가 있어요. 여유 공간을 확인한 뒤 앱을 다시 열어 보세요.")
                    .font(ReadingTypography.label)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, ReadingSpacing.gutter)
            }
            if formatCounts.count >= 2 {
                FormatFilterBar(
                    totalCount: recordCount,
                    formatCounts: formatCounts,
                    activeFormat: activeFormat,
                    onSelect: onSelectFormat
                )
            }
        }

        @ViewBuilder
        private func gridOrphanSection(term: String) -> some View {
            if scope == .library && !hasOrganizationFilter &&
                term.isEmpty && activeFormat == nil && !isSelecting && !inventory.orphans.isEmpty {
                VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                    Text("복구할 수 있는 파일")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(inventory.orphans, id: \.relativePath) { book in
                        orphanRow(for: book)
                            .padding(.horizontal, ReadingSpacing.item)
                            .padding(.vertical, ReadingSpacing.compact)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    Text("서재 폴더에 남아 있는 파일을 다시 추가할 수 있어요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, ReadingSpacing.gutter)
            }
        }

        @ViewBuilder
        private func groupedGrid(_ groups: [SeriesRow], grid: ShelfGrid) -> some View {
            let chunks = Self.gridSections(from: groups)
            ForEach(chunks) { chunk in
                VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                    if let title = chunk.title {
                        seriesHeader(id: chunk.id, title: title, volumes: chunk.records)
                            .padding(.horizontal, ReadingSpacing.gutter)
                    }
                    if chunk.title == nil || !collapsedSeries.contains(chunk.id) {
                        LazyVGrid(columns: grid.columns, spacing: 18) {
                            ForEach(chunk.records, id: \.id) { record in
                                bookGridItem(for: record, width: grid.coverWidth)
                            }
                        }
                        .padding(.horizontal, ReadingSpacing.gutter)
                    }
                }
            }
        }

        private struct GridChunk: Identifiable {
            let id: String
            let title: String?
            let records: [LibraryCatalogRow]
        }

        private static func gridSections(from groups: [SeriesRow]) -> [GridChunk] {
            var chunks: [GridChunk] = []
            var standaloneBuffer: [LibraryCatalogRow] = []
            func flushStandalone() {
                guard !standaloneBuffer.isEmpty else { return }
                chunks.append(GridChunk(
                    id: "standalone-\(standaloneBuffer[0].id.uuidString)",
                    title: nil,
                    records: standaloneBuffer
                ))
                standaloneBuffer.removeAll()
            }
            for group in groups {
                switch group {
                case let .standalone(record):
                    standaloneBuffer.append(record)
                case let .series(_, title, volumes):
                    flushStandalone()
                    chunks.append(GridChunk(id: group.id, title: title, records: volumes))
                }
            }
            flushStandalone()
            return chunks
        }

        private func bookGridItem(for record: LibraryCatalogRow, width: CGFloat) -> some View {
            let isSelected = isSelecting && selectedBookIDs.contains(record.id)
            return bookGridCard(for: record, width: width, isSelected: isSelected)
                .contextMenu {
                    if !isSelecting { bookContextActions(record.book) }
                }
        }

        @ViewBuilder
        private func bookContextActions(_ book: Book) -> some View {
            copyTitleButton(book)
            editMetadataButton(book)
            organizationActions(book)
            deleteBookButton(book)
        }

        private func copyTitleButton(_ book: Book) -> some View {
            Button("제목 복사", systemImage: "doc.on.doc") {
                guard canActOnBook(book) else { return }
                ReaderClipboard.copy(book.title, isSensitive: book.isSecretVault)
            }
        }

        private func editMetadataButton(_ book: Book) -> some View {
            Button("정보 편집", systemImage: "pencil") { onRename(book) }
        }

        private func deleteBookButton(_ book: Book, role: ButtonRole? = .destructive) -> some View {
            Button("삭제", systemImage: "trash", role: role) {
                guard canActOnBook(book) else { return }
                onRemove([book.id])
            }
        }

        @ViewBuilder
        private func bookGridCard(for record: LibraryCatalogRow, width: CGFloat, isSelected: Bool) -> some View {
            if inventory.missing.contains(record.id) {
                MissingBookGridCard(
                    width: width,
                    book: record.book,
                    isSelecting: isSelecting,
                    isSelected: isSelected,
                    allowReimport: allowReimport,
                    isBusy: busyBooks.contains(record.id),
                    onToggleSelect: { onToggleSelect(record.id) },
                    onReimport: { onReimport(record.id) },
                    onRename: { onRename(record.book) },
                    onRemove: { onRemove([record.id]) }
                )
            } else if isSelecting {
                BookGridCard(
                    width: width,
                    selection: record.selection,
                    isSelecting: true,
                    isSelected: isSelected,
                    open: { _ in onToggleSelect(record.id) }
                )
            } else {
                BookGridCard(
                    width: width,
                    selection: record.selection,
                    isSelecting: false,
                    isSelected: false,
                    open: onOpen
                )
                .accessibilityAction(named: Text("정보 편집")) {
                    onRename(record.book)
                }
                .accessibilityAction(named: Text("삭제")) {
                    onRemove([record.id])
                }
            }
        }

        @ViewBuilder
        private func groupedRows(_ groups: [SeriesRow]) -> some View {
            ForEach(groups) { group in
                switch group {
                case let .standalone(record):
                    bookRow(for: record)
                case let .series(_, title, volumes):
                    Section {
                        seriesHeader(id: group.id, title: title, volumes: volumes)
                            .listRowSeparator(.hidden)
                        if !collapsedSeries.contains(group.id) {
                            ForEach(volumes, id: \.id) { volume in
                                bookRow(for: volume)
                            }
                        }
                    }
                }
            }
        }

        private func seriesHeader(id: String, title: String, volumes: [LibraryCatalogRow]) -> some View {
            let collapsed = collapsedSeries.contains(id)
            var finished = 0
            var total = 0.0
            for row in volumes {
                let selection = row.selection
                if LibraryOrganizer.readingState(for: selection.book, progress: selection.progress) == .finished {
                    finished += 1
                }
                total += selection.progress?.fraction ?? 0
            }
            let progress = total / Double(volumes.count)
            return Button {
                withAnimation(FluidMotion.motion(FluidMotion.snappy, reduceMotion: reduceMotion)) {
                    if collapsedSeries.remove(id) == nil { collapsedSeries.insert(id) }
                }
            } label: {
                HStack(spacing: ReadingSpacing.item) {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(ReadingColor.text)
                        Text("\(finished)/\(volumes.count)권")
                            .font(ReadingTypography.label.monospacedDigit())
                            .foregroundStyle(ReadingColor.muted)
                        ShelfProgress(fraction: progress)
                            .frame(maxWidth: 160)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ReadingColor.muted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .padding(.vertical, ReadingSpacing.tight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(
                Text(progress, format: .percent.precision(.fractionLength(0))) + Text(verbatim: ", ")
                    + Text(collapsed ? "접힘" : "펼쳐짐")
            )
        }

        @ViewBuilder
        private var headerRows: some View {
            if !inventory.recoveryConflicts.isEmpty {
                Label("파일 복구 충돌이 생겼어요. 일치 여부를 확인할 수 없는 파일은 모두 그대로 보관했어요.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
            }
            if inventory.unfinishedImports {
                Text("완료하지 못한 가져오기가 있어요. 여유 공간을 확인한 뒤 앱을 다시 열어 보세요.")
                    .foregroundStyle(.secondary)
            }
            if formatCounts.count >= 2 {
                FormatFilterBar(
                    totalCount: recordCount,
                    formatCounts: formatCounts,
                    activeFormat: activeFormat,
                    onSelect: onSelectFormat
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
        }

        @ViewBuilder
        private func orphanSection(term: String) -> some View {
            if scope == .library && !hasOrganizationFilter &&
                term.isEmpty && activeFormat == nil && !isSelecting && !inventory.orphans.isEmpty {
                Section {
                    ForEach(inventory.orphans, id: \.relativePath) { book in
                        orphanRow(for: book)
                    }
                } header: {
                    Text("복구할 수 있는 파일")
                } footer: {
                    Text("서재 폴더에 남아 있는 파일을 다시 추가할 수 있어요.")
                }
            }
        }

        private func orphanRow(for book: Book) -> some View {
            let isBusy = busyBooks.contains(book.id)
            return Button {
                onRecover(book)
            } label: {
                HStack(alignment: .top, spacing: ReadingSpacing.item) {
                    if isBusy {
                        ProgressView()
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        Text(book.title)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(isBusy ? "파일을 처리하는 중…" : "파일 복구")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .disabled(isBusy)
            .accessibilityLabel("\(book.title), 파일 복구")
            .accessibilityValue(Text(isBusy ? "파일을 처리하는 중" : ""))
            .accessibilityHint(Text(isBusy ? "" : "파일을 확인한 뒤 서재에 다시 추가해요."))
        }

        private func bookRow(for record: LibraryCatalogRow) -> some View {
            let isSelected = isSelecting && selectedBookIDs.contains(record.id)
            return bookRowContent(for: record, isSelected: isSelected)
                .listRowBackground(isSelected ? ReadingColor.accent.opacity(0.08) : nil)
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    if !isSelecting { copyTitleButton(record.book).tint(.accentColor) }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !isSelecting {
                        deleteBookButton(record.book, role: nil).tint(.red)
                        editMetadataButton(record.book).tint(.accentColor)
                    }
                }
                .contextMenu {
                    if !isSelecting { bookContextActions(record.book) }
                }
        }

        @ViewBuilder
        private func bookRowContent(for record: LibraryCatalogRow, isSelected: Bool) -> some View {
            if inventory.missing.contains(record.id) {
                MissingBookRow(
                    book: record.book,
                    isSelecting: isSelecting,
                    isSelected: isSelected,
                    allowReimport: allowReimport,
                    isBusy: busyBooks.contains(record.id),
                    onToggleSelect: { onToggleSelect(record.id) },
                    onReimport: { onReimport(record.id) },
                    onRename: { onRename(record.book) },
                    onRemove: { onRemove([record.id]) }
                )
            } else if isSelecting {
                LiveBookReadingRow(
                    record: record,
                    isSelecting: true,
                    isSelected: isSelected,
                    open: { _ in onToggleSelect(record.id) }
                )
            } else {
                LiveBookReadingRow(
                    record: record,
                    isSelecting: false,
                    isSelected: false,
                    open: onOpen
                )
                .accessibilityAction(named: Text("정보 편집")) {
                    onRename(record.book)
                }
                .accessibilityAction(named: Text("삭제")) {
                    onRemove([record.id])
                }
            }
        }

        @ViewBuilder
        private func emptyRow(term: String) -> some View {
            if visible.isEmpty && (hasOrganizationFilter || inventory.orphans.isEmpty || !term.isEmpty || activeFormat != nil) &&
                !inventory.unfinishedImports && inventory.recoveryConflicts.isEmpty {
                emptyStateView(term: term)
                    .padding(.vertical, ReadingSpacing.item)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }

        @ViewBuilder
        private func emptyStateView(term: String) -> some View {
            if scope == .vaultUnlocked && recordCount == 0 {
                EmptyState(
                    title: "비밀 서재가 비어 있어요",
                    message: "서재에서 복사한 책을 선택한 뒤 비밀 서재로 옮겨 보세요.",
                    systemImage: "lock"
                )
            } else if hasOrganizationFilter && term.isEmpty {
                EmptyState(
                    title: "표시할 책이 없어요",
                    message: "이곳에 책을 추가하거나 다른 필터를 선택해 보세요.",
                    systemImage: "books.vertical"
                )
            } else if recordCount == 0 {
                if allowReimport {
                    EmptyState(
                        title: "서재가 비어 있어요",
                        message: "EPUB, HTML, 텍스트, 만화 또는 PDF 파일을 가져와 읽기를 시작해 보세요.",
                        systemImage: "books.vertical",
                        actionTitle: "파일 가져오기",
                        action: onPickFiles
                    )
                } else {
                    EmptyState(
                        title: "서재가 비어 있어요",
                        message: "EPUB, HTML, 텍스트, 만화 또는 PDF 파일을 가져와 읽기를 시작해 보세요.",
                        systemImage: "books.vertical"
                    )
                }
            } else if !term.isEmpty, let activeFormat {
                EmptyState(
                    title: "검색 결과가 없어요",
                    message: "선택한 형식(\(activeFormat.badgeTitle))에서 일치하는 책이 없어요.",
                    systemImage: "magnifyingglass",
                    actionTitle: "전체 형식에서 보기",
                    action: onClearFormatFilter
                )
            } else {
                EmptyState(
                    title: "검색 결과가 없어요",
                    message: "다른 제목, 작가 또는 시리즈로 검색해 보세요.",
                    systemImage: "magnifyingglass",
                    actionTitle: "검색어 지우기",
                    action: onClearSearch
                )
            }
        }
    }

    @MainActor
    private struct LiveBookReadingRow: View {
        let record: LibraryCatalogRow
        let isSelecting: Bool
        let isSelected: Bool
        let open: (ReadingSelection) -> Void

        var body: some View {
            BookReadingRow(selection: record.selection, isSelecting: isSelecting, isSelected: isSelected, open: open)
        }
    }

    @MainActor
    private struct FormatFilterBar: View {
        let totalCount: Int
        let formatCounts: [FormatCount]
        let activeFormat: BookFormat?
        let onSelect: (BookFormat?) -> Void

        var body: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip(
                        title: String(localized: "전체"),
                        count: totalCount,
                        accessibilityTitle: String(localized: "전체 형식"),
                        isSelected: activeFormat == nil
                    ) {
                        onSelect(nil)
                    }
                    ForEach(formatCounts) { entry in
                        chip(
                            title: entry.format.badgeTitle,
                            count: entry.count,
                            accessibilityTitle: entry.format.localizedDisplayName,
                            isSelected: activeFormat == entry.format
                        ) {
                            onSelect(entry.format)
                        }
                    }
                }
                .padding(.horizontal, ReadingSpacing.gutter)
            }
        }

        private func chip(
            title: String,
            count: Int,
            accessibilityTitle: String,
            isSelected: Bool,
            action: @escaping () -> Void
        ) -> some View {
            Button(action: action) {
                ShelfFormatLabel(name: title, count: count, selected: isSelected)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("\(accessibilityTitle), \(count)권"))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHint(Text(isSelected ? "현재 선택된 형식 필터예요." : "이 형식의 책만 표시해요."))
        }
    }
}

@MainActor
private struct MissingBookRow: View {
    let book: Book
    let isSelecting: Bool
    let isSelected: Bool
    let allowReimport: Bool
    let isBusy: Bool
    let onToggleSelect: () -> Void
    let onReimport: () -> Void
    let onRename: () -> Void
    let onRemove: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if isSelecting {
            Button(action: onToggleSelect) {
                HStack(alignment: .center, spacing: ReadingSpacing.item) {
                    SelectionCheckmark(isSelected: isSelected)
                    BookCoverRow(book: book, isMissing: true) {
                        missingSummary
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityValue(Text(isSelected ? "선택됨" : "선택 안 됨"))
            .accessibilityHint(Text(isSelected ? "두 번 탭하면 선택을 해제해요." : "두 번 탭하면 삭제할 책으로 선택해요."))
        } else {
            BookCoverRow(book: book, isMissing: true) {
                VStack(alignment: .leading, spacing: ReadingSpacing.tight + 2) {
                    missingSummary
                        .accessibilityElement(children: .combine)
                        .accessibilityAction(named: Text("정보 편집"), onRename)
                        .accessibilityAction(named: Text("삭제"), onRemove)

                    Button(action: onReimport) {
                        HStack(spacing: ReadingSpacing.tight) {
                            if isBusy {
                                ProgressView()
                                    .accessibilityHidden(true)
                            }
                            Text(isBusy ? "파일을 처리하는 중…" : "파일 다시 가져오기")
                                .font(ReadingTypography.label.weight(.medium))
                        }
                        .frame(minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!allowReimport || isBusy)
                    .accessibilityLabel("\(book.title), 파일 다시 가져오기")
                    .accessibilityValue(Text(isBusy ? "파일을 처리하는 중" : ""))
                    .accessibilityHint(Text(isBusy ? "" : "원래 문서와 같은 형식의 파일을 선택해요."))
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var missingSummary: some View {
        let metadataLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight))
            : AnyLayout(HStackLayout(spacing: ReadingSpacing.tight + 4))
        return VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text(book.title)
                .font(ReadingTypography.body.weight(.medium))
                .foregroundStyle(ReadingColor.text)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            metadataLayout {
                FormatBadge(format: book.format)
                Label {
                    Text("파일 없음")
                        .font(ReadingTypography.label)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                        .accessibilityHidden(true)
                }
                .foregroundStyle(ReadingColor.muted)
            }
        }
    }
}

@MainActor
private struct SelectionCheckmark: View {
    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(isSelected ? ReadingColor.accent : ReadingColor.muted)
            .accessibilityHidden(true)
    }
}

@MainActor
struct BookReadingRow: View {
    let selection: ReadingSelection
    var isSelecting: Bool = false
    var isSelected: Bool = false
    var continuing: Bool = false
    let open: (ReadingSelection) -> Void

    var body: some View {
        let book = selection.book
        let displayDate = book.lastOpenedAt ?? book.addedAt
        let progress = ShelfReadingProgress(selection)
        Button {
            open(selection)
        } label: {
            HStack(alignment: .center, spacing: ReadingSpacing.item) {
                if isSelecting {
                    SelectionCheckmark(isSelected: isSelected)
                }
                BookCoverRow(book: book) {
                    ShelfListDetails(
                        title: book.title, author: book.author, format: book.format.badgeTitle,
                        date: Text(displayDate, format: .dateTime.year().month().day()),
                        linked: book.storageMode == .linked, fraction: progress.fraction ?? 0,
                        isSelecting: isSelecting
                    )
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FluidPressButtonStyle(pressedScale: 0.98))
        .accessibilityElement(children: .combine)
        .shelfReadingValue(progress.fraction)
        .accessibilityAddTraits(isSelecting && isSelected ? .isSelected : [])
        .accessibilityHint(
            isSelecting
                ? Text(isSelected ? "두 번 탭하면 선택을 해제해요." : "두 번 탭하면 정리할 책으로 선택해요.")
                : (continuing && progress.state != .finished ? Text("읽던 위치에서 계속 읽어요.") : Text("책을 열어요."))
        )
    }
}

@MainActor
private struct BookGridCard: View {
    let width: CGFloat
    let selection: ReadingSelection
    let isSelecting: Bool
    let isSelected: Bool
    let open: (ReadingSelection) -> Void

    var body: some View {
        let progress = ShelfReadingProgress(selection)
        Button {
            open(selection)
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                BookCoverThumbnail(book: selection.book, isMissing: false, width: width, cornerRadius: 6)
                    .overlay(alignment: .topTrailing) {
                        if isSelecting {
                            SelectionCheckmark(isSelected: isSelected)
                                .background(Color(uiColor: .systemBackground).opacity(0.95), in: Circle())
                                .padding(6)
                        }
                    }
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(ReadingColor.accent, lineWidth: 2.5)
                        }
                    }
                    .shadow(color: .black.opacity(0.14), radius: 4, y: 3)

                ShelfBookCaption(
                    title: selection.book.title, format: selection.book.format.badgeTitle,
                    linked: selection.book.storageMode == .linked, fraction: progress.fraction, unread: progress.state == .unread
                )
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FluidPressButtonStyle())
        .accessibilityElement(children: .combine)
        .shelfReadingValue(progress.fraction)
        .accessibilityAddTraits(isSelecting && isSelected ? .isSelected : [])
        .accessibilityHint(
            isSelecting
                ? Text(isSelected ? "두 번 탭하면 선택을 해제해요." : "두 번 탭하면 정리할 책으로 선택해요.")
                : Text("책을 열어요.")
        )
    }
}

@MainActor
private struct MissingBookGridCard: View {
    let width: CGFloat
    let book: Book
    let isSelecting: Bool
    let isSelected: Bool
    let allowReimport: Bool
    let isBusy: Bool
    let onToggleSelect: () -> Void
    let onReimport: () -> Void
    let onRename: () -> Void
    let onRemove: () -> Void

    var body: some View {
        if isSelecting {
            Button(action: onToggleSelect) {
                VStack(alignment: .leading, spacing: 6) {
                    missingCover
                    Text(book.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ReadingColor.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text("파일 없음")
                        .font(.caption)
                        .foregroundStyle(ReadingColor.muted)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityValue(Text(isSelected ? "선택됨" : "선택 안 됨"))
            .accessibilityHint(Text(isSelected ? "두 번 탭하면 선택을 해제해요." : "두 번 탭하면 삭제할 책으로 선택해요."))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                missingCover
                Text(book.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ReadingColor.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .accessibilityAction(named: Text("정보 편집"), onRename)
                    .accessibilityAction(named: Text("삭제"), onRemove)

                Button(action: onReimport) {
                    Text(isBusy ? "처리 중…" : "다시 가져오기")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!allowReimport || isBusy)
                .accessibilityLabel("\(book.title), 파일 다시 가져오기")
                .accessibilityValue(Text(isBusy ? "파일을 처리하는 중" : ""))
                .accessibilityHint(Text(isBusy ? "" : "원래 문서와 같은 형식의 파일을 선택해요."))
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var missingCover: some View {
        ZStack {
            BookCoverThumbnail(book: book, isMissing: true, width: width, cornerRadius: 6)
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .padding(8)
                .background(.ultraThinMaterial, in: Circle())
                .accessibilityHidden(true)
        }
        .overlay(alignment: .topTrailing) {
            if isSelecting {
                SelectionCheckmark(isSelected: isSelected)
                    .background(Color(uiColor: .systemBackground).opacity(0.9), in: Circle())
                    .padding(6)
            }
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ReadingColor.accent, lineWidth: 2.5)
            }
        }
    }
}
