import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import RemoteKit
import SwiftUI

extension RemoteServer.Kind {
    var displayName: String {
        switch self {
        case .webDAV: return "WebDAV"
        case .opds: return String(localized: "OPDS 카탈로그")
        case .smb: return String(localized: "SMB 공유")
        case .komga: return "Komga"
        case .kavita: return "Kavita"
        }
    }

    var systemImage: String {
        switch self {
        case .webDAV: return "server.rack"
        case .opds: return "books.vertical"
        case .smb: return "externaldrive.connected.to.line.below"
        case .komga, .kavita: return "books.vertical"
        }
    }

    var addressPlaceholder: String {
        switch self {
        case .webDAV: return "https://nas.local:5006/books"
        case .opds: return "https://nas.local:8083/opds"
        case .smb: return "smb://nas.local/share"
        case .komga: return "https://komga.example.com"
        case .kavita: return "https://kavita.example.com"
        }
    }

    var usesCatalogNavigation: Bool {
        switch self {
        case .opds, .komga, .kavita: return true
        case .smb, .webDAV: return false
        }
    }

    /// The pricing family of this kind (the free plan's one server is WebDAV or OPDS).
    var proCategory: RemoteServerCategory {
        switch self {
        case .webDAV: return .webDAV
        case .opds: return .opds
        case .smb: return .smb
        case .komga: return .komga
        case .kavita: return .kavita
        }
    }
}

extension RemoteServer {
    var hostDisplay: String {
        if let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
           let host = components.host, !host.isEmpty {
            if let port = components.port {
                return "\(host):\(port)"
            }
            return host
        }
        return endpoint.host ?? endpoint.absoluteString
    }
}

@MainActor
struct RemoteLibraryView: View {
    let servers: RemoteServerStore
    let library: LibrarySession

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title3) private var scaledIconColumnWidth: CGFloat = 28
    @ScaledMetric(relativeTo: .caption2) private var scaledBadgeHorizontalPadding: CGFloat = 6
    @ScaledMetric(relativeTo: .caption2) private var scaledBadgeVerticalPadding: CGFloat = 2

    @State private var editorPresentation: EditorPresentation?
    @State private var pendingDelete: RemoteServer?
    @State private var actionError: String?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    /// Existing servers stay browsable and editable; only adding past the free plan is Pro.
    private var addServerDecision: GateDecision {
        ProPolicy.canBeginAddingServer(
            existing: servers.servers.map(\.kind.proCategory), isPro: pro.allows(.unlimitedRemoteServers)
        )
    }

    private func beginAddingServer() {
        pro.run(addServerDecision) { editorPresentation = .add }
    }

    private enum EditorPresentation: Identifiable {
        case add
        case edit(RemoteServer)

        var id: String {
            switch self {
            case .add: return "add"
            case let .edit(server): return server.id.uuidString
            }
        }
    }

    var body: some View {
        Group {
            if servers.servers.isEmpty {
                emptyContent
            } else {
                serverList
            }
        }
        .navigationTitle("원격 서재")
        .navigationDestination(for: RemoteBrowseRoute.self) { route in
            RemoteDirectoryView(
                server: route.server,
                servers: servers,
                library: library,
                directory: route.directory,
                title: route.title
            )
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    beginAddingServer()
                } label: {
                    Label("서버 추가", systemImage: addServerDecision.isAllowed ? "plus" : "lock.fill")
                }
                .accessibilityHint(addServerDecision.isAllowed
                    ? "새 원격 서재 서버를 추가해요."
                    : "서버를 더 연결하는 건 Pro 기능이에요. 누르면 자세한 안내를 볼 수 있어요.")
            }
        }
        .task {
            await servers.loadIfNeeded()
        }
        .proUpgradeSheet($upgrade)
        .sheet(item: $editorPresentation) { presentation in
            switch presentation {
            case .add:
                RemoteServerEditorSheet(servers: servers, editing: nil)
            case let .edit(server):
                RemoteServerEditorSheet(servers: servers, editing: server)
            }
        }
        .confirmationDialog(
            "서버를 삭제할까요?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { server in
            Button("서버 삭제", role: .destructive) {
                deleteServer(server)
            }
            Button("취소", role: .cancel) {
                pendingDelete = nil
            }
        } message: { server in
            Text("'\(server.name)' 서버 설정과 이 기기에 저장된 로그인 정보를 삭제해요. 이미 서재에 내려받은 책은 그대로 유지돼요.")
        }
        .alert(
            "원격 서재",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var emptyContent: some View {
        ScrollView {
            VStack(spacing: ReadingSpacing.item) {
                if let loadError = servers.loadError {
                    loadErrorBanner(loadError)
                }

                EmptyState(
                    title: "연결된 원격 서재가 없어요",
                    message: RemoteLibraryCapabilities.supportsSMB
                        ? "WebDAV, OPDS, SMB, Komga, Kavita 서버를 추가해 책을 탐색하고 내려받을 수 있어요."
                        : "WebDAV, OPDS, Komga, Kavita 서버를 추가해 책을 탐색하고 내려받을 수 있어요.",
                    systemImage: "externaldrive.connected.to.line.below"
                )

                Button {
                    beginAddingServer()
                } label: {
                    Label("서버 추가", systemImage: "plus")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .padding(.horizontal, ReadingSpacing.item)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("새 원격 서재 서버를 추가해요.")
            }
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(ReadingSpacing.gutter)
        }
    }

    private var serverList: some View {
        List {
            if let loadError = servers.loadError {
                Section {
                    Label {
                        Text(loadError)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    .font(ReadingTypography.label)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("서버 목록 오류: \(loadError)")
                } header: {
                    Text("서버 목록 오류")
                }
            }

            Section {
                ForEach(servers.servers) { server in
                    NavigationLink(value: RemoteBrowseRoute(
                        server: server,
                        directory: nil,
                        title: server.name
                    )) {
                        serverRow(server)
                    }
                    .accessibilityHint(
                        RemoteLibraryCapabilities.supports(server.kind)
                            ? "눌러서 \(server.name) 서버의 폴더와 책 목록을 열어요."
                            : "눌러서 연결 지원 안내를 확인해요."
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDelete = server
                        } label: {
                            Label("삭제", systemImage: "trash")
                        }

                        Button {
                            editorPresentation = .edit(server)
                        } label: {
                            Label("편집", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button {
                            editorPresentation = .edit(server)
                        } label: {
                            Label("편집", systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            pendingDelete = server
                        } label: {
                            Label("삭제", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                Text("서버를 길게 누르거나 왼쪽으로 밀어 설정을 편집하거나 삭제할 수 있어요.")
            }
        }
    }

    private func serverRow(_ server: RemoteServer) -> some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: ReadingSpacing.item) {
            Image(systemName: server.kind.systemImage)
                .font(.title3)
                .foregroundStyle(ReadingColor.accent)
                .frame(width: min(scaledIconColumnWidth, 40))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                HStack(alignment: .firstTextBaseline, spacing: ReadingSpacing.tight) {
                    Text(server.name)
                        .font(ReadingTypography.body.weight(.medium))
                        .foregroundStyle(ReadingColor.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if server.credentialID != nil {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(ReadingColor.muted)
                            .accessibilityLabel("로그인 설정됨")
                    }
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        serverKindBadge(server.kind, fixedHorizontal: false)
                        Text(verbatim: server.hostDisplay)
                            .font(ReadingTypography.label)
                            .foregroundStyle(ReadingColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: ReadingSpacing.tight * 2) {
                            serverKindBadge(server.kind, fixedHorizontal: true)
                            Text(verbatim: server.hostDisplay)
                                .font(ReadingTypography.label)
                                .foregroundStyle(ReadingColor.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                            serverKindBadge(server.kind, fixedHorizontal: false)
                            Text(verbatim: server.hostDisplay)
                                .font(ReadingTypography.label)
                                .foregroundStyle(ReadingColor.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if server.usesInsecureTransport {
                    Label("암호화되지 않은 외부 HTTP 연결", systemImage: "exclamationmark.triangle")
                        .font(ReadingTypography.label)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !RemoteLibraryCapabilities.supports(server.kind) {
                    Text("아직 SMB 연결을 지원하지 않아요.")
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

    private func serverKindBadge(_ kind: RemoteServer.Kind, fixedHorizontal: Bool) -> some View {
        Text(kind.displayName)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ReadingColor.muted)
            .padding(.horizontal, min(scaledBadgeHorizontalPadding, 12))
            .padding(.vertical, min(scaledBadgeVerticalPadding, 6))
            .background(ReadingColor.panel, in: Capsule())
            .overlay(Capsule().strokeBorder(ReadingColor.muted.opacity(0.4)))
            .fixedSize(horizontal: fixedHorizontal, vertical: true)
    }

    private func loadErrorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Label {
                Text("서버 목록을 불러오지 못했어요")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .accessibilityHidden(true)
            }
            .font(ReadingTypography.body.weight(.semibold))
            .foregroundStyle(.orange)
            Text(message)
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ReadingSpacing.item)
        .background(ReadingColor.panel, in: RoundedRectangle(cornerRadius: ReadingSpacing.item))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("서버 목록을 불러오지 못했어요. \(message)")
    }

    private func deleteServer(_ server: RemoteServer) {
        pendingDelete = nil
        Task {
            do {
                try await servers.delete(server)
            } catch {
                actionError = RemoteErrorText.message(for: error)
            }
        }
    }
}
