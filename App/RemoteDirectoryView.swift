import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import RemoteKit
import SwiftUI
import UIKit

struct RemoteBrowseRoute: Hashable {
    let server: RemoteServer
    let directory: RemoteItem.ID?
    let title: String
}

@MainActor
struct RemoteDirectoryView: View {
    let server: RemoteServer
    let servers: RemoteServerStore
    let library: LibrarySession
    let directory: RemoteItem.ID?
    let title: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openRemoteStream) private var openRemoteStream
    @AppStorage("remote.allowsExternalCovers") private var allowsExternalCovers = false
    @ScaledMetric(relativeTo: .title3) private var scaledIconColumnWidth: CGFloat = 34
    @ScaledMetric(relativeTo: .caption2) private var scaledBadgeHorizontalPadding: CGFloat = 6
    @ScaledMetric(relativeTo: .caption2) private var scaledBadgeVerticalPadding: CGFloat = 2

    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?
    @State private var activeLibrary: (any RemoteLibrary)?
    @State private var baseListing: RemoteListing?
    @State private var baseListingRevision = UUID()
    @State private var searchListing: RemoteListing?
    @State private var searchListingRevision = UUID()
    @State private var isLoading = true
    @State private var isRefreshing = false
    @State private var searchRefreshToken: UUID?
    @State private var loadFailure: LoadFailure?
    @State private var reloadToken = 0
    @State private var loadOperationToken = UUID()

    @State private var searchText = ""
    @State private var activeSearchQuery: String?
    @State private var isSearching = false
    @State private var searchFailure: LoadFailure?
    @State private var searchOperationToken = UUID()
    @State private var searchTask: Task<Void, Never>?

    @State private var isLoadingNextPage = false
    @State private var nextPageError: String?
    @State private var paginationOperationToken = UUID()
    @State private var paginationTask: Task<Void, Never>?

    @State private var thumbnailLoader = RemoteThumbnailLoader()

    @State private var activeDownload: ActiveDownload?
    @State private var activeDownloadToken: UUID?
    @State private var downloadTask: Task<Void, Never>?
    @State private var downloadError: DownloadErrorAlert?
    @State private var addedBookNotice: String?

    private struct LoadTrigger: Equatable {
        let server: RemoteServer
        let directory: RemoteItem.ID?
        let reloadToken: Int
    }

    private struct LoadFailure: Equatable {
        let title: String
        let message: String
        let systemImage: String
        let categoryHint: String?
        let isAuthentication: Bool
        let isConnection: Bool

        static func from(_ error: Error) -> LoadFailure {
            let title = RemoteErrorText.title(for: error)
            let message = RemoteErrorText.message(for: error)
            if let remoteError = error as? RemoteLibraryError {
                if remoteError.isAuthenticationError {
                    return LoadFailure(
                        title: title,
                        message: message,
                        systemImage: "lock.slash.fill",
                        categoryHint: String(localized: "로그인 오류 · 원격 서재 목록에서 서버의 사용자 이름과 비밀번호를 확인해 주세요."),
                        isAuthentication: true,
                        isConnection: false
                    )
                }
                if remoteError.category == .connection {
                    return LoadFailure(
                        title: title,
                        message: message,
                        systemImage: "wifi.exclamationmark",
                        categoryHint: String(localized: "연결 오류 · 네트워크 상태와 서버 주소를 확인해 주세요."),
                        isAuthentication: false,
                        isConnection: true
                    )
                }
            } else if error is URLError {
                return LoadFailure(
                    title: title,
                    message: message,
                    systemImage: "wifi.exclamationmark",
                    categoryHint: String(localized: "연결 오류 · 네트워크 상태와 서버 주소를 확인해 주세요."),
                    isAuthentication: false,
                    isConnection: true
                )
            }
            return LoadFailure(
                title: title,
                message: message,
                systemImage: "exclamationmark.circle.fill",
                categoryHint: nil,
                isAuthentication: false,
                isConnection: false
            )
        }
    }

    fileprivate struct ActiveDownload: Identifiable, Equatable {
        let id: RemoteItem.ID
        let fileName: String
        var receivedBytes: UInt64 = 0
        var expectedBytes: UInt64?
    }

    private struct DownloadErrorAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private var displayedListing: RemoteListing? {
        activeSearchQuery != nil ? searchListing : baseListing
    }

    private var navigationHeading: String {
        if let listingTitle = baseListing?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !listingTitle.isEmpty, directory != nil {
            return listingTitle
        }
        return title
    }

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        content
            .navigationTitle(navigationHeading)
            .navigationBarTitleDisplayMode(.inline)
            .proUpgradeSheet($upgrade)
            .modifier(OptionalSearchable(
                enabled: baseListing?.search != nil,
                text: $searchText,
                onSubmit: submitSearch
            ))
            .onChange(of: searchText) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    clearSearch()
                }
            }
            .task(id: LoadTrigger(server: server, directory: directory, reloadToken: reloadToken)) {
                guard RemoteLibraryCapabilities.supports(server.kind) else { return }
                await loadInitialListing()
            }
            .onDisappear {
                cancelAllWork()
            }
            .safeAreaInset(edge: .top) {
                if let addedBookNotice {
                    addedBanner(addedBookNotice)
                }
            }
            .sheet(item: $activeDownload) { download in
                DownloadProgressSheet(download: download, cancel: cancelDownload)
                    .presentationDetents([.medium, .large])
                    .interactiveDismissDisabled(true)
            }
            .alert(
                downloadError?.title ?? String(localized: "내려받기 오류"),
                isPresented: Binding(
                    get: { downloadError != nil },
                    set: { if !$0 { downloadError = nil } }
                ),
                presenting: downloadError
            ) { _ in
                Button("확인", role: .cancel) {}
            } message: { error in
                Text(error.message)
            }
    }

    @ViewBuilder
    private var content: some View {
        if !RemoteLibraryCapabilities.supports(server.kind) {
            ScrollView {
                EmptyState(
                    title: "아직 SMB 연결을 지원하지 않아요",
                    message: "연결하려면 WebDAV 또는 OPDS를 이용해 주세요. 저장된 설정은 원격 서재 목록에서 편집하거나 삭제할 수 있어요.",
                    systemImage: "info.circle"
                )
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(ReadingSpacing.gutter)
            }
        } else if isLoading && baseListing == nil {
            VStack(spacing: ReadingSpacing.item) {
                ProgressView()
                Text("목록을 불러오는 중…")
                    .font(ReadingTypography.body)
                    .foregroundStyle(ReadingColor.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(ReadingSpacing.gutter)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("목록을 불러오는 중이에요")
        } else if let failure = loadFailure, baseListing == nil {
            errorStateView(failure) {
                reloadToken += 1
            }
        } else if activeSearchQuery != nil && isSearching && searchListing == nil {
            VStack(spacing: ReadingSpacing.item) {
                ProgressView()
                Text("검색하는 중…")
                    .font(ReadingTypography.body)
                    .foregroundStyle(ReadingColor.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(ReadingSpacing.gutter)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("검색하는 중이에요")
        } else if activeSearchQuery != nil, let failure = searchFailure, searchListing == nil {
            errorStateView(failure) {
                submitSearch()
            }
        } else if let listing = displayedListing {
            listingList(listing)
        } else {
            ScrollView {
                EmptyState(
                    title: "항목이 없어요",
                    message: "이 경로에 표시할 폴더나 파일이 없어요.",
                    systemImage: "folder"
                )
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(ReadingSpacing.gutter)
            }
        }
    }

    private func listingList(_ listing: RemoteListing) -> some View {
        List {
            if let query = activeSearchQuery, let failure = searchFailure {
                Section {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        Label {
                            Text(failure.message)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: failure.systemImage)
                                .accessibilityHidden(true)
                        }
                        .font(ReadingTypography.label)
                        .foregroundStyle(ReadingColor.text)

                        Button {
                            guard activeSearchQuery == query, !isSearching,
                                  let searchID = baseListing?.search else { return }
                            startSearchRefresh(query, using: searchID)
                        } label: {
                            Text("다시 시도")
                                .frame(minHeight: ReadingSpacing.minTouchTarget)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            connectionNotices(for: listing)
            if !library.canWrite {
                Section {
                    Label {
                        Text("서재 저장소를 열 수 없어 파일을 내려받을 수 없어요. 서재 탭에서 저장소를 다시 열어 주세요.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    .font(ReadingTypography.label)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("안내: 서재 저장소를 열 수 없어 파일을 내려받을 수 없어요. 서재 탭에서 저장소를 다시 열어 주세요.")
                }
            }

            if let query = activeSearchQuery {
                Section {
                    HStack(spacing: ReadingSpacing.item) {
                        Label {
                            Text("'\(query)' 검색 결과")
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "magnifyingglass")
                                .accessibilityHidden(true)
                        }
                        .font(ReadingTypography.label)
                        .foregroundStyle(ReadingColor.muted)
                        Spacer(minLength: 0)
                        if isSearching {
                            ProgressView()
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 36)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(isSearching ? "'\(query)' 검색 결과를 불러오는 중이에요" : "'\(query)' 검색 결과")
                }
            }

            if !listing.items.isEmpty {
                Section {
                    ForEach(listing.items) { item in
                        if item.isDirectory {
                            NavigationLink(value: RemoteBrowseRoute(
                                server: server,
                                directory: item.id,
                                title: item.name
                            )) {
                                directoryRow(item)
                            }
                            .accessibilityHint(
                                server.kind.usesCatalogNavigation ? "눌러서 카탈로그 항목을 열어요." : "눌러서 폴더를 열어요."
                            )
                        } else {
                            fileRow(item)
                        }
                    }
                }
            }

            if let nextPage = listing.nextPage {
                let listingRevision = activeSearchQuery != nil ? searchListingRevision : baseListingRevision
                Section {
                    if isLoadingNextPage {
                        HStack(spacing: ReadingSpacing.item) {
                            Spacer(minLength: 0)
                            ProgressView()
                                .accessibilityHidden(true)
                            Text("다음 페이지를 불러오는 중…")
                                .font(ReadingTypography.body)
                                .foregroundStyle(ReadingColor.muted)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("다음 페이지를 불러오는 중이에요")
                    } else {
                        Button {
                            loadNextPage(nextPage, forRevision: listingRevision)
                        } label: {
                            HStack {
                                Spacer(minLength: 0)
                                Label("다음 페이지 불러오기", systemImage: "arrow.down.circle")
                                    .font(ReadingTypography.body.weight(.medium))
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                            .contentShape(Rectangle())
                        }
                        .disabled(isRefreshing || isSearching || isLoading)
                        .accessibilityHint("목록의 다음 항목을 추가로 불러와요.")
                    }

                    if let nextPageError {
                        Label {
                            Text(nextPageError)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.circle")
                                .accessibilityHidden(true)
                        }
                        .font(ReadingTypography.label)
                        .foregroundStyle(.red)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("오류: \(nextPageError)")
                    }
                }
            }
        }
        .refreshable {
            await refreshCurrent()
        }
        .overlay {
            if listing.items.isEmpty && listing.nextPage == nil && !server.usesInsecureTransport && searchFailure == nil {
                EmptyState(
                    title: activeSearchQuery != nil ? "검색 결과가 없어요" : "비어 있는 폴더예요",
                    message: activeSearchQuery != nil
                        ? "다른 검색어로 다시 시도해 보세요."
                        : "이 경로에 표시할 폴더나 책이 없어요.",
                    systemImage: activeSearchQuery != nil ? "magnifyingglass" : "folder"
                )
                .padding(ReadingSpacing.gutter)
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func connectionNotices(for listing: RemoteListing) -> some View {
        if server.usesInsecureTransport || listing.isTruncated {
            Section {
                if server.usesInsecureTransport {
                    Label("이 외부 HTTP 연결은 암호화되지 않아요. HTTPS 사용을 권장해요.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    if listing.items.isEmpty && listing.nextPage == nil {
                        Text("이 경로에 표시할 폴더나 책이 없어요.").foregroundStyle(ReadingColor.muted)
                    }
                }
                if listing.isTruncated {
                    Label("항목이 너무 많아 목록의 일부만 표시해요.", systemImage: "info.circle")
                        .foregroundStyle(ReadingColor.muted)
                }
            }
            .font(ReadingTypography.label)
        }
    }

    private func directoryRow(_ item: RemoteItem) -> some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: ReadingSpacing.item) {
            if item.thumbnailURL != nil, let remoteLibrary = activeLibrary {
                RemoteThumbnailView(
                    item: item,
                    server: server,
                    library: remoteLibrary,
                    loader: thumbnailLoader,
                    allowsExternalCovers: allowsExternalCovers
                )
            } else {
                Image(systemName: server.kind.usesCatalogNavigation ? "books.vertical" : "folder")
                    .font(.title3)
                    .foregroundStyle(ReadingColor.accent)
                    .frame(width: min(scaledIconColumnWidth, 44))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Text(item.name)
                    .font(ReadingTypography.body)
                    .foregroundStyle(ReadingColor.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = nonEmpty(item.detail) {
                    Text(detail)
                        .font(ReadingTypography.label)
                        .foregroundStyle(ReadingColor.muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let modifiedAt = item.modifiedAt {
                    Text(modifiedAt, format: .dateTime.year().month().day())
                        .font(ReadingTypography.label)
                        .foregroundStyle(ReadingColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .accessibilityElement(children: .combine)
    }

    private func fileRow(_ item: RemoteItem) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            downloadButton(item)
            if RemoteStreaming.isStreamable(item, on: server) {
                streamButton(item)
            }
        }
    }

    private func streamButton(_ item: RemoteItem) -> some View {
        Button {
            self.pro.run(.remoteZipStreaming) {
                let transport = self.server.kind == .smb ? RemoteLibraryCapabilities.smbTransport : nil
                self.openRemoteStream(RemoteStreamRequest(server: self.server, item: item, smbTransport: transport))
            }
        } label: {
            ProLockedLabel("바로 보기 (스트리밍)", systemImage: "book", locked: pro.isLocked(.remoteZipStreaming))
                .font(ReadingTypography.label)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityHint("서재에 저장하지 않고 만화를 열어요.")
    }

    private func downloadButton(_ item: RemoteItem) -> some View {
        let importable = RemoteImportService.canImport(item)
        let canDownloadNow = importable && library.canWrite && activeDownload == nil

        return Button {
            self.startDownload(item)
        } label: {
            self.downloadRowLabel(item, importable: importable, enabled: canDownloadNow)
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityHint(self.fileRowAccessibilityHint(importable: importable))
        }
        .buttonStyle(.plain)
        .disabled(!canDownloadNow)
    }

    @ViewBuilder
    private func downloadRowLabel(_ item: RemoteItem, importable: Bool, enabled: Bool) -> some View {
        if dynamicTypeSize >= .accessibility3 {
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                thumbnail(item)
                fileRowDetails(item, importable: importable)
            }
        } else {
            HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: ReadingSpacing.item) {
                thumbnail(item)
                fileRowDetails(item, importable: importable)
                Spacer(minLength: 0)
                if importable {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                        .foregroundStyle(enabled ? ReadingColor.accent : ReadingColor.muted)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    @ViewBuilder
    private func thumbnail(_ item: RemoteItem) -> some View {
        if item.thumbnailURL != nil, let remoteLibrary = activeLibrary {
            RemoteThumbnailView(item: item, server: server, library: remoteLibrary, loader: thumbnailLoader,
                                allowsExternalCovers: allowsExternalCovers)
        }
    }

    private func fileRowDetails(_ item: RemoteItem, importable: Bool) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text(item.name)
                .font(ReadingTypography.body)
                .foregroundStyle(importable ? ReadingColor.text : ReadingColor.muted)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if let detail = nonEmpty(item.detail) {
                Text(detail)
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.muted)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            fileMetadataRow(for: item, importable: importable)

            if !importable {
                Text("가져올 수 없는 형식")
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func fileRowAccessibilityHint(importable: Bool) -> String {
        if !importable {
            return String(localized: "지원하지 않는 파일 형식이라 내려받을 수 없어요.")
        }
        if !library.canWrite {
            return String(localized: "서재 저장소를 열 수 없어 지금은 내려받을 수 없어요.")
        }
        if activeDownload != nil {
            return String(localized: "다른 파일을 내려받는 중이에요.")
        }
        return String(localized: "눌러서 이 기기의 서재로 내려받아요.")
    }

    private func fileMetadataRow(for item: RemoteItem, importable: Bool) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    fileMetadataItems(for: item, fixedBadge: false)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: ReadingSpacing.tight * 2) {
                        fileMetadataItems(for: item, fixedBadge: true)
                    }
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        fileMetadataItems(for: item, fixedBadge: false)
                    }
                }
            }
        }
        .opacity(importable ? 1 : 0.75)
    }

    @ViewBuilder
    private func fileMetadataItems(for item: RemoteItem, fixedBadge: Bool) -> some View {
        formatBadge(for: item, fixedHorizontal: fixedBadge)

        if let bytes = item.byteCount {
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))
                .font(ReadingTypography.label.monospacedDigit())
                .foregroundStyle(ReadingColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }

        if nonEmpty(item.detail) == nil, let date = item.modifiedAt {
            Text(date, format: .dateTime.year().month().day())
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func formatBadge(for item: RemoteItem, fixedHorizontal: Bool) -> some View {
        if let ext = item.fileExtension?.lowercased(),
           let format = BookFormat(importableExtension: ext) {
            FormatBadge(format: format)
        } else if let ext = nonEmpty(item.fileExtension) {
            Text(ext.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ReadingColor.muted)
                .padding(.horizontal, min(scaledBadgeHorizontalPadding, 12))
                .padding(.vertical, min(scaledBadgeVerticalPadding, 6))
                .background(ReadingColor.panel, in: Capsule())
                .overlay(Capsule().strokeBorder(ReadingColor.muted.opacity(0.4)))
                .fixedSize(horizontal: fixedHorizontal, vertical: true)
                .accessibilityLabel("\(ext.uppercased()) 형식")
        }
    }

    private func errorStateView(_ failure: LoadFailure, retry: @escaping () -> Void) -> some View {
        ScrollView {
            VStack(spacing: ReadingSpacing.item) {
                VStack(spacing: ReadingSpacing.item) {
                    Image(systemName: failure.systemImage)
                        .font(ReadingTypography.symbol)
                        .foregroundStyle(
                            failure.isAuthentication
                                ? Color.orange
                                : (failure.isConnection ? Color.red : ReadingColor.accent)
                        )
                        .accessibilityHidden(true)

                    Text(failure.title)
                        .font(ReadingTypography.heading)
                        .foregroundStyle(ReadingColor.text)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(failure.message)
                        .font(ReadingTypography.body)
                        .foregroundStyle(ReadingColor.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    if let hint = failure.categoryHint {
                        Text(hint)
                            .font(ReadingTypography.label)
                            .foregroundStyle(ReadingColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(ReadingSpacing.gutter)
                .frame(maxWidth: .infinity)
                .background(ReadingColor.panel, in: RoundedRectangle(cornerRadius: ReadingSpacing.item))
                .accessibilityElement(children: .combine)

                Button("다시 시도", action: retry)
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityHint("목록을 다시 불러와요.")
            }
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(ReadingSpacing.gutter)
        }
    }

    private func addedBanner(_ message: String) -> some View {
        HStack(spacing: ReadingSpacing.item) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("서재에 추가했어요")
                    .font(ReadingTypography.label.weight(.semibold))
                    .foregroundStyle(ReadingColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(message)
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button {
                addedBookNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ReadingColor.muted)
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("알림 닫기")
            .accessibilityHint("이 알림을 숨겨요.")
        }
        .padding(.horizontal, ReadingSpacing.item)
        .padding(.vertical, ReadingSpacing.tight)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func loadInitialListing() async {
        let token = UUID()
        loadOperationToken = token
        clearSearch()
        isLoading = true
        isRefreshing = false
        loadFailure = nil
        do {
            let remoteLibrary = try await servers.makeLibrary(for: server)
            let listing = try await remoteLibrary.list(directory, on: server)
            guard loadOperationToken == token, !Task.isCancelled else { return }
            activeLibrary = remoteLibrary
            baseListing = listing
            baseListingRevision = UUID()
            cancelPagination()
            isLoading = false
        } catch {
            guard loadOperationToken == token,
                  !Task.isCancelled,
                  !(error is CancellationError),
                  !Self.isURLCancelled(error) else {
                return
            }
            loadFailure = LoadFailure.from(error)
            isLoading = false
        }
    }

    private func refreshCurrent() async {
        if let query = activeSearchQuery, let searchID = baseListing?.search {
            let task = startSearchRefresh(query, using: searchID)
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            return
        }

        cancelPagination()
        let token = UUID()
        loadOperationToken = token
        isRefreshing = true
        defer {
            if loadOperationToken == token {
                isRefreshing = false
            }
        }
        do {
            let remoteLibrary = try await servers.makeLibrary(for: server)
            let listing = try await remoteLibrary.list(directory, on: server)
            guard loadOperationToken == token, !Task.isCancelled else { return }
            activeLibrary = remoteLibrary
            baseListing = listing
            baseListingRevision = UUID()
            cancelPagination()
            loadFailure = nil
        } catch {
            guard loadOperationToken == token,
                  !Task.isCancelled,
                  !(error is CancellationError),
                  !Self.isURLCancelled(error) else {
                return
            }
            loadFailure = LoadFailure.from(error)
            if baseListing != nil {
                downloadError = DownloadErrorAlert(
                    title: RemoteErrorText.title(for: error),
                    message: RemoteErrorText.message(for: error)
                )
            }
        }
    }

    @discardableResult
    private func startSearchRefresh(_ query: String, using searchID: RemoteItem.ID) -> Task<Void, Never> {
        cancelPagination(clearError: false)
        searchTask?.cancel()
        let token = UUID()
        searchOperationToken = token
        searchRefreshToken = token
        isRefreshing = true
        isSearching = true
        searchFailure = nil
        let task = Task {
            defer {
                if searchRefreshToken == token { releaseSearchRefresh() }
                if searchOperationToken == token {
                    isSearching = false
                    searchTask = nil
                }
            }
            do {
                let remoteLibrary = try await servers.makeLibrary(for: server)
                let listing = try await remoteLibrary.search(query, using: searchID, on: server)
                guard searchOperationToken == token, !Task.isCancelled else { return }
                activeLibrary = remoteLibrary
                searchListing = listing
                searchListingRevision = UUID()
                cancelPagination()
            } catch {
                guard searchOperationToken == token,
                      !Task.isCancelled,
                      !(error is CancellationError),
                      !Self.isURLCancelled(error) else { return }
                searchFailure = LoadFailure.from(error)
            }
        }
        searchTask = task
        return task
    }

    private func submitSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearSearch()
            return
        }
        guard let searchID = baseListing?.search else { return }

        cancelPagination()
        searchTask?.cancel()
        releaseSearchRefresh()
        let token = UUID()
        searchOperationToken = token

        activeSearchQuery = trimmed
        searchListing = nil
        searchListingRevision = UUID()
        searchFailure = nil
        isSearching = true

        searchTask = Task {
            defer {
                if searchOperationToken == token {
                    isSearching = false
                    searchTask = nil
                }
            }
            do {
                let remoteLibrary: any RemoteLibrary
                if let existing = activeLibrary {
                    remoteLibrary = existing
                } else {
                    let created = try await servers.makeLibrary(for: server)
                    guard searchOperationToken == token, !Task.isCancelled else { return }
                    activeLibrary = created
                    remoteLibrary = created
                }
                let result = try await remoteLibrary.search(trimmed, using: searchID, on: server)
                guard searchOperationToken == token, !Task.isCancelled else { return }
                searchListing = result
                searchListingRevision = UUID()
            } catch {
                guard searchOperationToken == token,
                      !Task.isCancelled,
                      !(error is CancellationError),
                      !Self.isURLCancelled(error) else {
                    return
                }
                searchListing = nil
                searchListingRevision = UUID()
                searchFailure = LoadFailure.from(error)
            }
        }
    }

    private func releaseSearchRefresh() {
        guard searchRefreshToken != nil else { return }
        searchRefreshToken = nil
        isRefreshing = false
    }

    private func clearSearch() {
        searchOperationToken = UUID()
        searchTask?.cancel()
        searchTask = nil
        releaseSearchRefresh()
        cancelPagination()
        activeSearchQuery = nil
        searchListing = nil
        searchListingRevision = UUID()
        searchFailure = nil
        isSearching = false
    }

    private func loadNextPage(_ nextPageID: RemoteItem.ID, forRevision expectedRevision: UUID) {
        guard !isLoadingNextPage, !isRefreshing, !isSearching, !isLoading else { return }
        let isInSearch = activeSearchQuery != nil
        let expectedSearchToken = searchOperationToken
        let expectedLoadToken = loadOperationToken
        let expectedQuery = activeSearchQuery

        paginationTask?.cancel()
        let token = UUID()
        paginationOperationToken = token
        isLoadingNextPage = true
        nextPageError = nil

        paginationTask = Task {
            defer {
                if paginationOperationToken == token {
                    isLoadingNextPage = false
                    paginationTask = nil
                }
            }
            do {
                let remoteLibrary: any RemoteLibrary
                if let existing = activeLibrary {
                    remoteLibrary = existing
                } else {
                    let created = try await servers.makeLibrary(for: server)
                    guard paginationOperationToken == token, !Task.isCancelled else { return }
                    activeLibrary = created
                    remoteLibrary = created
                }
                let page = try await remoteLibrary.list(nextPageID, on: server)
                guard paginationOperationToken == token,
                      !Task.isCancelled,
                      !isRefreshing,
                      !isSearching else { return }

                let nextCursor = page.nextPage == nextPageID ? nil : page.nextPage
                if isInSearch {
                    guard searchListingRevision == expectedRevision,
                          searchOperationToken == expectedSearchToken,
                          activeSearchQuery == expectedQuery,
                          var current = searchListing,
                          current.nextPage == nextPageID else { return }
                    var seen = Set(current.items.map(\.id))
                    let unique = page.items.filter { seen.insert($0.id).inserted }
                    current.items.append(contentsOf: unique)
                    current.nextPage = nextCursor
                    searchListing = current
                } else {
                    guard baseListingRevision == expectedRevision,
                          loadOperationToken == expectedLoadToken,
                          activeSearchQuery == nil,
                          var current = baseListing,
                          current.nextPage == nextPageID else { return }
                    var seen = Set(current.items.map(\.id))
                    let unique = page.items.filter { seen.insert($0.id).inserted }
                    current.items.append(contentsOf: unique)
                    current.nextPage = nextCursor
                    baseListing = current
                }
            } catch {
                guard paginationOperationToken == token,
                      !Task.isCancelled,
                      !(error is CancellationError),
                      !Self.isURLCancelled(error) else {
                    return
                }
                nextPageError = RemoteErrorText.message(for: error)
            }
        }
    }

    private func startDownload(_ item: RemoteItem) {
        guard RemoteImportService.canImport(item) else { return }
        guard library.canWrite else {
            downloadError = DownloadErrorAlert(
                title: String(localized: "서재에 저장할 수 없어요"),
                message: String(localized: "서재 저장소를 열 수 없어 파일을 추가하지 않았어요. 서재 탭에서 다시 열어 보세요.")
            )
            return
        }
        guard activeDownload == nil else { return }

        addedBookNotice = nil
        downloadError = nil
        let token = UUID()
        activeDownloadToken = token
        activeDownload = ActiveDownload(
            id: item.id,
            fileName: item.name,
            receivedBytes: 0,
            expectedBytes: item.byteCount
        )

        let itemID = item.id
        let throttle = ProgressThrottle { progress in
            guard activeDownloadToken == token, var current = activeDownload, current.id == itemID else {
                return
            }
            current.receivedBytes = progress.receivedBytes
            if let expected = progress.expectedBytes {
                current.expectedBytes = expected
            }
            activeDownload = current
        }

        downloadTask = Task {
            defer {
                if activeDownloadToken == token {
                    activeDownload = nil
                    activeDownloadToken = nil
                    downloadTask = nil
                }
            }
            do {
                let remoteLibrary: any RemoteLibrary
                if let existing = activeLibrary {
                    remoteLibrary = existing
                } else {
                    let created = try await servers.makeLibrary(for: server)
                    guard activeDownloadToken == token, !Task.isCancelled else { return }
                    activeLibrary = created
                    remoteLibrary = created
                }
                let store = try await library.store()
                let book = try await RemoteImportService.importItem(
                    item,
                    from: server,
                    using: remoteLibrary,
                    into: store
                ) { progress in
                    throttle.submit(progress)
                }
                await Task { @MainActor in
                    await library.refreshInventory()
                    library.refreshCatalog()
                }.value
                guard activeDownloadToken == token, !Task.isCancelled else { return }
                addedBookNotice = book.title
                UIAccessibility.post(
                    notification: .announcement,
                    argument: String(localized: "서재에 추가했어요. \(book.title)")
                )
            } catch {
                guard activeDownloadToken == token,
                      !Task.isCancelled,
                      !(error is CancellationError),
                      !Self.isURLCancelled(error) else {
                    return
                }
                downloadError = DownloadErrorAlert(
                    title: RemoteErrorText.title(for: error),
                    message: RemoteErrorText.message(for: error)
                )
            }
        }
    }

    private func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloadToken = nil
        activeDownload = nil
    }

    private func cancelPagination(clearError: Bool = true) {
        paginationOperationToken = UUID()
        paginationTask?.cancel()
        paginationTask = nil
        isLoadingNextPage = false
        if clearError { nextPageError = nil }
    }

    private func cancelBrowsingTasks() {
        searchOperationToken = UUID()
        searchTask?.cancel()
        searchTask = nil
        cancelPagination()
        isSearching = false
    }

    private func cancelAllWork() {
        loadOperationToken = UUID()
        searchRefreshToken = nil
        isRefreshing = false
        cancelBrowsingTasks()
        cancelDownload()
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func isURLCancelled(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

@MainActor
private struct OptionalSearchable: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    let onSubmit: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .searchable(text: $text, prompt: "카탈로그 검색")
                .onSubmit(of: .search, onSubmit)
        } else {
            content
        }
    }
}

@MainActor
private struct RemoteThumbnailView: View {
    let item: RemoteItem
    let server: RemoteServer
    let library: any RemoteLibrary
    let loader: RemoteThumbnailLoader
    let allowsExternalCovers: Bool
    @ScaledMetric(relativeTo: .body) private var scaledWidth: CGFloat = 34
    @ScaledMetric(relativeTo: .body) private var scaledHeight: CGFloat = 46
    @State private var image: UIImage?

    private struct RequestID: Equatable {
        let server: RemoteServer
        let item: RemoteItem.ID
        let url: URL?
        let allowsExternalCovers: Bool
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    ReadingColor.panel
                    Image(systemName: "book.closed")
                        .font(.caption)
                        .foregroundStyle(ReadingColor.muted)
                }
            }
        }
        .frame(width: min(scaledWidth, 46), height: min(scaledHeight, 62))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
        .task(id: RequestID(server: server, item: item.id, url: item.thumbnailURL,
                            allowsExternalCovers: allowsExternalCovers)) {
            guard !Task.isCancelled else { return }
            image = nil
            let loaded = await loader.image(
                for: item, server: server, library: library, allowsExternalCovers: allowsExternalCovers
            )
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

@MainActor
private struct DownloadProgressSheet: View {
    let download: RemoteDirectoryView.ActiveDownload
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: ReadingSpacing.gutter) {
                        Image(systemName: "arrow.down.doc")
                            .font(ReadingTypography.symbol)
                            .foregroundStyle(ReadingColor.accent)
                            .accessibilityHidden(true)

                        Text(download.fileName)
                            .font(ReadingTypography.heading)
                            .foregroundStyle(ReadingColor.text)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)

                        progressSection
                    }
                    .frame(maxWidth: .infinity)
                    .padding(ReadingSpacing.gutter)
                }

                Button("취소", role: .cancel, action: cancel)
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityLabel("내려받기 취소")
                    .accessibilityHint("진행 중인 파일 내려받기를 중단해요.")
                    .padding(.horizontal, ReadingSpacing.gutter)
                    .padding(.bottom, ReadingSpacing.gutter)
                    .padding(.top, ReadingSpacing.tight)
            }
            .navigationTitle("파일 내려받는 중")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var progressSection: some View {
        let receivedText = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: download.receivedBytes),
            countStyle: .file
        )
        if let expected = download.expectedBytes, expected > 0 {
            let clamped = min(download.receivedBytes, expected)
            let expectedText = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: expected),
                countStyle: .file
            )
            let percent = Int((Double(clamped) / Double(expected) * 100).rounded())
            VStack(spacing: ReadingSpacing.item) {
                ProgressView(value: Double(clamped), total: Double(expected))
                    .progressViewStyle(.linear)
                Text("\(percent)% · \(receivedText) / \(expectedText)")
                    .font(ReadingTypography.label.monospacedDigit())
                    .foregroundStyle(ReadingColor.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("다운로드 진행률")
            .accessibilityValue("\(percent)퍼센트, \(expectedText) 중 \(receivedText) 받음")
            .accessibilityAddTraits(.updatesFrequently)
        } else {
            VStack(spacing: ReadingSpacing.item) {
                ProgressView()
                Text(download.receivedBytes > 0 ? "\(receivedText) 내려받는 중…" : "서버에 연결하는 중…")
                    .font(ReadingTypography.label.monospacedDigit())
                    .foregroundStyle(ReadingColor.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("다운로드 상태")
            .accessibilityValue(download.receivedBytes > 0 ? "\(receivedText) 내려받는 중" : "서버에 연결하는 중")
            .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastDelivery: TimeInterval = 0
    private var pending: RemoteDownloadProgress?
    private var flushScheduled = false
    private let deliver: @MainActor @Sendable (RemoteDownloadProgress) -> Void

    init(
        minimumInterval: TimeInterval = 0.1,
        deliver: @escaping @MainActor @Sendable (RemoteDownloadProgress) -> Void
    ) {
        self.minimumInterval = minimumInterval
        self.deliver = deliver
    }

    func submit(_ progress: RemoteDownloadProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        var immediate: RemoteDownloadProgress?
        var shouldScheduleFlush = false

        lock.lock()
        let isComplete = progress.expectedBytes.map { progress.receivedBytes >= $0 } ?? false
        if isComplete || now - lastDelivery >= minimumInterval {
            lastDelivery = now
            pending = nil
            immediate = progress
        } else {
            pending = progress
            if !flushScheduled {
                flushScheduled = true
                shouldScheduleFlush = true
            }
        }
        lock.unlock()

        if let immediate {
            let deliver = self.deliver
            Task { @MainActor in deliver(immediate) }
        } else if shouldScheduleFlush {
            let delayNanoseconds = UInt64(minimumInterval * 1_000_000_000)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                self?.flush()
            }
        }
    }

    private func flush() {
        lock.lock()
        flushScheduled = false
        let next = pending
        pending = nil
        if next != nil {
            lastDelivery = ProcessInfo.processInfo.systemUptime
        }
        lock.unlock()

        if let next {
            let deliver = self.deliver
            Task { @MainActor in deliver(next) }
        }
    }
}
