import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct RecentView: View {
    let library: LibrarySession
    let readingStats: ReadingStatsStore
    let open: (ReadingSelection) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var search = ""
    @State private var pendingDeletion: PendingBookDeletion?
    @State private var deleteCleanupWarning: BookDeletionSummary?
    @State private var libraryChangeFailed = false

    var body: some View {
        let opened = library.recentRows
        Group {
            if opened.count >= 4 {
                recentList(opened)
                    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "최근에 읽은 책 검색")
            } else {
                recentList(opened)
            }
        }
        .onChange(of: opened.count) { _, count in
            if count < 4 { search = "" }
        }
        .navigationTitle("최근")
        .bookDeletionConfirmation($pendingDeletion, onConfirm: delete)
        .bookDeletionFeedback(failure: $libraryChangeFailed, cleanupWarning: $deleteCleanupWarning)
        .safeAreaInset(edge: .top) {
            if library.catalogRefreshFailed {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingSpacing.item))
                layout {
                    Text("최근 목록을 새로 고치지 못했어요.")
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
                .padding(ReadingSpacing.item)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
            }
        }
    }

    private func recentList(_ opened: [LibraryCatalogRow]) -> some View {
        let query = opened.count >= 4 ? search.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let missing = library.missingBookIDs
        let hero = opened.first { !missing.contains($0.id) }
        let results: [LibraryCatalogRow]
        if query.isEmpty {
            results = opened
        } else {
            let matches = Set(LibraryOrganizer.books(opened.map(\.book), search: query).map(\.id))
            results = opened.filter { matches.contains($0.id) }
        }
        return List {
            if library.canWrite, let hero, results.contains(where: { $0.id == hero.id }) {
                VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                    Text("지금 읽는 책")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    RecentContinueCard(record: hero) {
                        ReaderHaptics.play(.quickAction, enabled: library.readerHapticsEnabled())
                        open(hero.selection)
                    }
                }
                .padding(.vertical, ReadingSpacing.compact)
                .listRowSeparator(.hidden)
                .modifier(RecentBookActions(book: hero.book, copy: copy, remove: removeFromRecent, delete: requestDelete))
            }
            if query.isEmpty {
                NavigationLink {
                    ReadingStatsDetailView(store: readingStats)
                } label: {
                    RecentStatsLabel(store: readingStats, library: library)
                        .foregroundStyle(.primary)
                }
                .listRowSeparator(.hidden)
                .accessibilityHint("읽기 기록과 목표를 열어요.")
            }
            if library.canWrite {
                if opened.isEmpty {
                    EmptyState(
                        title: "최근에 읽은 파일이 없어요",
                        message: "서재에서 문서를 열면 여기에 표시돼요.",
                        systemImage: "clock"
                    )
                    .padding(.vertical, ReadingSpacing.gutter)
                    .listRowSeparator(.hidden)
                } else if results.isEmpty {
                    EmptyState(
                        title: "검색 결과가 없어요",
                        message: "다른 제목, 작가 또는 시리즈로 검색해 보세요.",
                        systemImage: "magnifyingglass"
                    )
                    .padding(.vertical, ReadingSpacing.gutter)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(results.filter { $0.id != hero?.id }, id: \.id) { record in
                        RecentBookRow(record: record, isMissing: missing.contains(record.id), open: open)
                            .modifier(RecentBookActions(book: record.book, copy: copy, remove: removeFromRecent, delete: requestDelete))
                    }
                }
            } else {
                EmptyState(
                    title: "최근 문서를 표시할 수 없어요",
                    message: library.status == .opening ? "서재 저장소를 열고 있어요." : "서재 저장소를 열 수 없어요.",
                    systemImage: "folder.badge.questionmark"
                )
                .padding(.vertical, ReadingSpacing.gutter)
                .listRowSeparator(.hidden)
                if let failure = library.status.failure {
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await library.retryOpen() }
                    } label: {
                        Text("서재 다시 열기")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .listStyle(.plain)
    }

    private func copy(_ book: Book) {
        guard library.recentRows.contains(where: { $0.id == book.id }) else { return }
        ReaderClipboard.copy(book.title, isSensitive: book.isSecretVault)
    }

    private func removeFromRecent(_ book: Book) {
        Task {
            do {
                try await library.clearLastOpened(book.id)
            } catch {
                libraryChangeFailed = true
            }
        }
    }

    private func requestDelete(_ book: Book) {
        pendingDeletion = PendingBookDeletion(ids: [book.id], title: book.title)
    }

    private func delete(_ ids: [UUID]) {
        let targets = Set(ids).intersection(library.recentRows.map(\.id))
        guard !targets.isEmpty else { return }
        Task {
            do {
                let summary = try await library.deleteBooks(targets)
                if summary.hasRemainingCleanup { deleteCleanupWarning = summary }
            } catch {
                libraryChangeFailed = true
                library.refreshCatalog()
            }
            await library.refreshInventory()
        }
    }
}

@MainActor
private struct RecentBookActions: ViewModifier {
    let book: Book
    let copy: (Book) -> Void
    let remove: (Book) -> Void
    let delete: (Book) -> Void

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                copyButton.tint(.accentColor)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                deleteButton(role: nil).tint(.red)
                removeButton.tint(.secondary)
            }
            .contextMenu {
                copyButton
                removeButton
                deleteButton(role: .destructive)
            }
    }

    private var copyButton: some View {
        Button("제목 복사", systemImage: "doc.on.doc") { copy(book) }
    }

    private var removeButton: some View {
        Button("최근 목록에서 제거", systemImage: "minus.circle") { remove(book) }
    }

    private func deleteButton(role: ButtonRole?) -> some View {
        Button("삭제", systemImage: "trash", role: role) { delete(book) }
    }
}

@MainActor
private struct RecentContinueCard: View {
    let record: LibraryCatalogRow
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let fraction = record.selection.progress?.fraction ?? 0
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.item))
            : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingSpacing.item))
        VStack(alignment: .leading, spacing: ReadingSpacing.item) {
            layout {
                BookCoverThumbnail(book: record.book, isMissing: false, width: 84, cornerRadius: 8)
                VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                    Text(record.book.title)
                        .font(ReadingTypography.heading)
                        .foregroundStyle(ReadingColor.text)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let author = record.book.author, !author.isEmpty {
                        Text(author)
                            .font(ReadingTypography.label)
                            .foregroundStyle(ReadingColor.muted)
                    }
                    FormatBadge(format: record.book.format)
                    if let lastOpenedAt = record.book.lastOpenedAt {
                        Text(lastOpenedAt, format: .relative(presentation: .named))
                            .font(ReadingTypography.label)
                            .foregroundStyle(ReadingColor.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ReadingSpacing.compact) {
                    progressTrack(fraction)
                    ReadingProgressLabel(fraction: fraction, color: ReadingColor.text)
                }
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    ReadingProgressLabel(fraction: fraction, color: ReadingColor.text)
                    progressTrack(fraction)
                }
            }
            Button(action: open) {
                Label("이어 읽기", systemImage: "book")
                    .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(ReadingSpacing.item)
        .background(ReadingColor.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func progressTrack(_ fraction: Double) -> some View {
        GeometryReader { geometry in
            Capsule()
                .fill(ReadingColor.muted.opacity(0.22))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(ReadingColor.accent)
                        .frame(width: geometry.size.width * CGFloat(fraction))
                }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

@MainActor
private struct RecentStatsLabel: View {
    let store: ReadingStatsStore
    let library: LibrarySession

    var body: some View { ReadingStatsCard(stats: store.displayStats(in: library)) }
}

@MainActor
private struct RecentBookRow: View {
    let record: LibraryCatalogRow
    let isMissing: Bool
    let open: (ReadingSelection) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if isMissing {
            missingRow(record.book)
        } else {
            readingRow(record.selection)
        }
    }

    private func readingRow(_ record: ReadingSelection) -> some View {
        let fraction = record.progress?.fraction ?? 0
        let metricsLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight))
            : AnyLayout(HStackLayout(spacing: ReadingSpacing.tight + 4))
        return Button {
            open(record)
        } label: {
            BookCoverRow(book: record.book) {
                HStack(alignment: .center, spacing: ReadingSpacing.item) {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight + 2) {
                        Text(record.book.title)
                            .font(ReadingTypography.body.weight(.medium))
                            .foregroundStyle(ReadingColor.text)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                        metricsLayout {
                            FormatBadge(format: record.book.format)
                            ReadingProgressLabel(fraction: fraction)
                            if let lastOpenedAt = record.book.lastOpenedAt {
                                Text(lastOpenedAt, format: .dateTime.year().month().day())
                                    .font(ReadingTypography.label)
                                    .foregroundStyle(ReadingColor.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if record.book.storageMode == .linked {
                            Label("원본 연결", systemImage: "link")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if fraction > 0 {
                            BookProgressTrack(fraction: fraction)
                                .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                    if !dynamicTypeSize.isAccessibilitySize {
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ReadingColor.muted)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FluidPressButtonStyle(pressedScale: 0.98))
        .accessibilityElement(children: .combine)
        .accessibilityHint("읽던 위치에서 계속 읽어요.")
    }

    private func missingRow(_ book: Book) -> some View {
        let metadataLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight))
            : AnyLayout(HStackLayout(spacing: ReadingSpacing.tight + 4))
        return BookCoverRow(book: book, isMissing: true) {
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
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
                Text("서재 탭에서 다시 가져올 수 있어요.")
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
