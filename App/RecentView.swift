import DesignSystem
import Foundation
import ReaderCore
import SwiftUI

@MainActor
struct RecentView: View {
    let library: LibrarySession
    let readingStats: ReadingStatsStore
    let open: (ReadingSelection) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let opened = library.recentRows
        List {
            NavigationLink {
                ReadingStatsDetailView(store: readingStats)
            } label: {
                RecentStatsLabel(store: readingStats, library: library)
                    .foregroundStyle(.primary)
            }
            .listRowSeparator(.hidden)
            .accessibilityHint("읽기 기록과 목표를 열어요.")
            if library.canWrite {
                if opened.isEmpty {
                    EmptyState(
                        title: "최근에 읽은 파일이 없어요",
                        message: "서재에서 문서를 열면 여기에 표시돼요.",
                        systemImage: "clock"
                    )
                    .padding(.vertical, ReadingSpacing.gutter)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(opened, id: \.id) { record in
                        RecentBookRow(record: record, isMissing: library.missingBookIDs.contains(record.id), open: open)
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
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("최근")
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
        .buttonStyle(.plain)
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
