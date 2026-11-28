import MonetizationKit
import ReaderCore
import SwiftUI

extension CloudSyncAvailability {
    /// These installs cannot use sync; account or network changes won't make the settings useful.
    var isPermanentlyUnavailableForBuild: Bool {
        switch self {
        case .unsignedBuild, .hostedContainer, .missingEntitlement, .missingPushEntitlement:
            return true
        case .checking, .notSignedIn, .restricted, .temporarilyUnavailable, .couldNotDetermine, .available:
            return false
        }
    }
}

@MainActor
struct CloudSyncSettingsView: View {
    let coordinator: CloudSyncCoordinator?

    var body: some View {
        Form {
            if let coordinator, !coordinator.availability.isPermanentlyUnavailableForBuild {
                syncSection(coordinator)
            } else {
                Text("이 설치에서는 iCloud 동기화를 사용할 수 없어요.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("iCloud 동기화")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func summary(_ coordinator: CloudSyncCoordinator?) -> String {
        guard let coordinator else { return String(localized: "사용할 수 없음") }
        guard coordinator.availability.isAvailable else { return coordinator.availability.badgeTitle }
        if coordinator.isSyncing { return String(localized: "동기화 중…") }
        if coordinator.isStateUnreadable { return String(localized: "동기화 일시 중지") }
        guard coordinator.metaSyncEnabled else { return String(localized: "끔") }
        return coordinator.driveSyncEnabled && coordinator.availability.capabilities?.supportsDrive == true
            ? String(localized: "메타데이터 및 책 파일") : String(localized: "메타데이터만")
    }

    private func syncSection(_ coordinator: CloudSyncCoordinator) -> some View {
        Section {
            CloudSyncStatusRow(coordinator: coordinator)
            if coordinator.availability.isAvailable {
                CloudSyncControls(coordinator: coordinator)
            } else if coordinator.availability != .checking {
                Button {
                    coordinator.refreshAvailability()
                } label: {
                    Label("다시 확인", systemImage: "arrow.clockwise")
                }
            }
        } header: {
            Text("iCloud 동기화")
        } footer: {
            Text("책 파일은 내용 기준으로 한 번만 올라가요. 비밀 서재의 책과 그 기록은 동기화하지 않아요.")
        }
    }
}

@MainActor
private struct CloudSyncStatusRow: View {
    let coordinator: CloudSyncCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(verbatim: coordinator.availability.badgeTitle)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.15), in: Capsule())
                Spacer(minLength: 0)
                if coordinator.isSyncing || coordinator.availability == .checking {
                    ProgressView()
                }
            }
            Text(verbatim: coordinator.availability.explanation)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch coordinator.availability {
        case .available: return "checkmark.icloud"
        case .checking: return "icloud"
        default: return "xmark.icloud"
        }
    }

    private var tint: Color {
        switch coordinator.availability {
        case .available: return .green
        case .checking: return .secondary
        default: return .orange
        }
    }
}

@MainActor
private struct CloudSyncControls: View {
    let coordinator: CloudSyncCoordinator
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    /// Turning sync on is Pro; sync turned on earlier keeps running and can always be turned off.
    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Toggle(isOn: pro.toggle(metaBinding, .iCloudSync)) {
            HStack(spacing: 6) {
                CloudSyncToggleLabel(title: "메타 동기화", detail: String(localized: "읽은 위치, 책갈피, 주석, 폴더·태그·모음, 읽기 기록, 보기 설정"))
                if !coordinator.metaSyncEnabled && pro.isLocked(.iCloudSync) { ProBadge() }
            }
        }
        .proUpgradeSheet($upgrade)
        Toggle(isOn: driveBinding) {
            CloudSyncToggleLabel(
                title: "책 파일 iCloud Drive 동기화",
                detail: supportsDrive ? String(localized: "다른 기기에서 책 파일을 내려받을 수 있어요") : String(localized: "이 빌드에서는 iCloud Drive를 쓸 수 없어요")
            )
        }
        .disabled(!coordinator.metaSyncEnabled || !supportsDrive)
        Toggle(isOn: wifiBinding) {
            CloudSyncToggleLabel(title: "Wi-Fi 전용 다운로드", detail: String(localized: "Wi-Fi에 연결되어 있을 때만 책 파일을 받아요"))
        }
        .disabled(!coordinator.driveSyncEnabled || !supportsDrive)
        Button {
            Task { await coordinator.syncNow() }
        } label: {
            Label("지금 동기화", systemImage: "arrow.triangle.2.circlepath")
        }
        .disabled(!coordinator.isServiceRunning || coordinator.isSyncing)
        if coordinator.isStateUnreadable {
            CloudSyncStateRecoveryRow(coordinator: coordinator)
        }
        if coordinator.driveSyncEnabled && supportsDrive && coordinator.isServiceRunning {
            NavigationLink {
                CloudBookAssetsView(coordinator: coordinator)
            } label: {
                Label("iCloud Drive의 책", systemImage: "icloud.and.arrow.down")
            }
        }
        CloudSyncActivityRow(coordinator: coordinator)
    }

    private var supportsDrive: Bool { coordinator.availability.capabilities?.supportsDrive == true }

    private var metaBinding: Binding<Bool> {
        Binding(get: { coordinator.metaSyncEnabled }, set: { coordinator.setMetaSyncEnabled($0) })
    }

    private var driveBinding: Binding<Bool> {
        Binding(get: { coordinator.driveSyncEnabled }, set: { coordinator.setDriveSyncEnabled($0) })
    }

    private var wifiBinding: Binding<Bool> {
        Binding(get: { coordinator.wifiOnlyDownloads }, set: { coordinator.setWifiOnlyDownloads($0) })
    }
}

/// The sync record file could not be read: sync stays paused until the user chooses to start over.
@MainActor
private struct CloudSyncStateRecoveryRow: View {
    let coordinator: CloudSyncCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("이 기기의 동기화 기록을 읽지 못해 동기화를 멈췄어요. 서재 데이터는 그대로예요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("동기화 기록 새로 시작") { coordinator.discardUnreadableState() }
        }
    }
}

@MainActor
private struct CloudSyncToggleLabel: View {
    let title: LocalizedStringKey
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(verbatim: detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

@MainActor
private struct CloudSyncActivityRow: View {
    let coordinator: CloudSyncCoordinator

    var body: some View {
        if let notice = coordinator.notice {
            Text(verbatim: notice)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if let error = coordinator.lastErrorMessage {
            Label {
                Text(verbatim: error)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.footnote)
            .foregroundStyle(.orange)
        } else if coordinator.isServiceRunning {
            Text(verbatim: summary)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var summary: String {
        let last = coordinator.lastSyncedAt.map { String(localized: "마지막 동기화 \($0.formatted(date: .abbreviated, time: .shortened))") }
            ?? String(localized: "아직 동기화하지 않았어요")
        let pending = coordinator.pendingUploadCount
        return pending > 0 ? String(localized: "\(last) · 올릴 항목 \(pending)개") : last
    }
}

/// Book files in iCloud Drive: download into the library, or free a downloaded copy.
@MainActor
struct CloudBookAssetsView: View {
    let coordinator: CloudSyncCoordinator

    var body: some View {
        List {
            if coordinator.cloudBooks.isEmpty {
                Text("iCloud Drive에 올라간 책이 아직 없어요. 다른 기기에서 책 파일 동기화를 켜면 여기에 표시돼요.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(coordinator.cloudBooks) { row in
                    CloudBookAssetRowView(row: row, coordinator: coordinator)
                }
            }
        }
        .navigationTitle("iCloud Drive의 책")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await coordinator.syncNow() }
        .onAppear { coordinator.setCloudBooksVisible(true) }
        .onDisappear { coordinator.setCloudBooksVisible(false) }
    }
}

@MainActor
private struct CloudBookAssetRowView: View {
    let row: CloudBookAssetRow
    let coordinator: CloudSyncCoordinator

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.title)
                    .lineLimit(2)
                Text(verbatim: detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            action
        }
        .swipeActions {
            if row.state == .downloaded && !row.isInLibrary {
                Button("기기에서 지우기") { coordinator.evict(row) }
            }
        }
    }

    @ViewBuilder
    private var action: some View {
        if row.isInLibrary {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
                .accessibilityLabel("서재에 있음")
        } else if row.isImportRequested || row.state == .downloading {
            ProgressView()
        } else {
            Button("받기") { coordinator.download(row) }
                .buttonStyle(.borderless)
        }
    }

    private var detail: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: row.fileSizeBytes), countStyle: .file)
        let status = row.isInLibrary ? String(localized: "서재에 있음") : row.state.koreanName
        return "\(row.format.localizedDisplayName) · \(size) · \(status)"
    }
}
