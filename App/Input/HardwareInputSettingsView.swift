import CoreMotion
import DesignSystem
import MonetizationKit
import ReaderCore
import SwiftUI

/// Settings for volume keys, game controllers, Back Tap, and the Bonjour remote.
@MainActor
struct HardwareInputSettingsView: View {
    let store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Form {
            VolumeKeySettingsSection(store: store)
            GamepadSettingsSection(store: store)
            BackTapSettingsSection(store: store)
            RemoteHostSettingsSection()
            if ReaderRemoteHostPreference.shared.isEnabled || !ReaderRemoteHost.shared.pairedDevices.isEmpty {
                ReaderRemotePairedDevicesSection()
            }
            Section {
                if pro.allows(.bonjourRemote) {
                    NavigationLink {
                        ReaderRemoteControllerView()
                    } label: {
                        Label("다른 기기 조작하기", systemImage: "appletvremote.gen4")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .accessibilityHint("이 기기를 같은 Wi-Fi에 있는 다른 기기의 페이지 넘김 리모컨으로 써요.")
                } else {
                    Button {
                        pro.present(.bonjourRemote)
                    } label: {
                        ProLockedLabel("다른 기기 조작하기", systemImage: "appletvremote.gen4", locked: true)
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .proUpgradeSheet($upgrade)
                }
            } header: {
                Text("리모컨으로 쓰기")
            }
        }
        .navigationTitle("하드웨어 입력과 리모컨")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// One line for the settings list row.
    static func summary(_ input: ViewerSettings.HardwareInput) -> String {
        let parts = [
            input.volumeKeysTurnPages ? String(localized: "볼륨 버튼") : nil,
            input.gamepadEnabled ? String(localized: "게임 컨트롤러") : nil,
            input.backTapEnabled ? String(localized: "뒷면 탭") : nil,
            ReaderRemoteHostPreference.shared.isEnabled ? String(localized: "리모컨 허용") : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? String(localized: "모두 꺼짐") : parts.joined(separator: " · ")
    }
}

@MainActor
private struct VolumeKeySettingsSection: View {
    @Bindable var store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Section {
            Toggle(isOn: pro.toggle($store.value.hardwareInput.volumeKeysTurnPages, .hardwareInputs)) {
                ProLockedLabel(
                    "볼륨 버튼으로 페이지 넘기기",
                    locked: !store.value.hardwareInput.volumeKeysTurnPages && pro.isLocked(.hardwareInputs)
                )
            }
            .proUpgradeSheet($upgrade)
            Toggle("방향 반대로", isOn: $store.value.hardwareInput.volumeKeysInverted)
                .disabled(!store.value.hardwareInput.volumeKeysTurnPages)
        } header: {
            Text("볼륨 버튼")
        } footer: {
            Text(store.value.hardwareInput.volumeKeysInverted
                ? "책을 읽는 동안 볼륨 높이기 버튼은 다음 페이지, 낮추기 버튼은 이전 페이지로 넘겨요. 읽어 주기 중에는 원래대로 소리를 조절해요."
                : "책을 읽는 동안 볼륨 낮추기 버튼은 다음 페이지, 높이기 버튼은 이전 페이지로 넘겨요. 읽어 주기 중에는 원래대로 소리를 조절해요.")
        }
    }
}

@MainActor
private struct GamepadSettingsSection: View {
    @Bindable var store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }
    private var usesDefaultMapping: Bool {
        store.value.hardwareInput.gamepadMapping == ViewerSettings.HardwareInput.defaultGamepadMapping
    }

    var body: some View {
        Section {
            Toggle(isOn: pro.toggle($store.value.hardwareInput.gamepadEnabled, .hardwareInputs)) {
                ProLockedLabel(
                    "게임 컨트롤러로 조작",
                    locked: !store.value.hardwareInput.gamepadEnabled && pro.isLocked(.hardwareInputs)
                )
            }
            .proUpgradeSheet($upgrade)
            LabeledContent("버튼 프리셋") {
                let label: LocalizedStringKey = usesDefaultMapping ? "기본 배정" : "직접 배정"
                Text(label)
            }
            if !usesDefaultMapping {
                Button("기본 배정으로 되돌리기") {
                    store.value.hardwareInput.gamepadMapping = ViewerSettings.HardwareInput.defaultGamepadMapping
                }
                .disabled(!store.value.hardwareInput.gamepadEnabled)
            }
            NavigationLink {
                GamepadMappingView(store: store)
            } label: {
                Text("고급 버튼 배정")
            }
            .disabled(!store.value.hardwareInput.gamepadEnabled)
        } header: {
            Text("게임 컨트롤러")
        } footer: {
            Text("블루투스 게임 컨트롤러의 방향 버튼, L·R 버튼과 A·B·X·Y 버튼으로 책을 넘겨요. 오른쪽에서 왼쪽으로 넘기는 책에서는 방향 버튼 왼쪽·오른쪽이 바뀌어요.")
        }
    }
}

@MainActor
private struct GamepadMappingView: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Form {
            Section {
                ForEach(ViewerSettings.HardwareInput.GamepadButton.allCases, id: \.self) { button in
                    Picker(button.inputTitle, selection: binding(for: button)) {
                        Text("사용 안 함").tag(ReaderRemoteCommand?.none)
                        ForEach(ReaderRemoteCommand.allCases, id: \.self) { command in
                            Text(command.inputTitle).tag(Optional(command))
                        }
                    }
                }
            }
        }
        .navigationTitle("고급 버튼 배정")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func binding(for button: ViewerSettings.HardwareInput.GamepadButton) -> Binding<ReaderRemoteCommand?> {
        Binding(
            get: { store.value.hardwareInput.gamepadMapping[button] },
            set: { store.value.hardwareInput.gamepadMapping[button] = $0 }
        )
    }
}

@MainActor
private struct BackTapSettingsSection: View {
    @Bindable var store: ViewerSettingsStore
    /// Read once: Core Motion works best with a single manager, which the reader's input owns.
    private static let accelerometerAvailable = CMMotionManager().isAccelerometerAvailable

    private var available: Bool { Self.accelerometerAvailable }
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Section {
            Toggle(isOn: pro.toggle($store.value.hardwareInput.backTapEnabled, .hardwareInputs)) {
                ProLockedLabel(
                    "뒷면 두 번 두드리기",
                    locked: !store.value.hardwareInput.backTapEnabled && pro.isLocked(.hardwareInputs)
                )
            }
            .disabled(!available)
            .proUpgradeSheet($upgrade)
            Picker("감도", selection: $store.value.hardwareInput.backTapSensitivity) {
                ForEach(BackTapSensitivity.allCases, id: \.self) { sensitivity in
                    Text(sensitivity.koreanName).tag(sensitivity)
                }
            }
            .disabled(!available || !store.value.hardwareInput.backTapEnabled)
            Picker("동작", selection: $store.value.hardwareInput.backTapCommand) {
                ForEach(ReaderRemoteCommand.allCases, id: \.self) { command in
                    Text(command.inputTitle).tag(command)
                }
            }
            .disabled(!available || !store.value.hardwareInput.backTapEnabled)
        } header: {
            Text("뒷면 탭")
        } footer: {
            Text(available
                ? "책을 읽는 동안 기기 뒷면을 빠르게 두 번 두드리면 고른 동작을 해요. 저전력 모드이거나 기기가 뜨거울 때는 쉬어요."
                : "이 기기에서는 움직임 센서를 쓸 수 없어요.")
        }
    }
}

@MainActor
private struct RemoteHostSettingsSection: View {
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        let host = ReaderRemoteHost.shared
        let preference = ReaderRemoteHostPreference.shared
        let enabled = preference.isEnabled
        Section {
            Toggle(isOn: pro.toggle(Binding(get: { preference.isEnabled }, set: { preference.setEnabled($0) }), .bonjourRemote)) {
                ProLockedLabel("다른 기기에서 조작 허용", locked: !enabled && pro.isLocked(.bonjourRemote))
            }
            .proUpgradeSheet($upgrade)
            if host.pairingStorageFailed {
                Label("페어링 정보를 읽거나 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            if let unsaved = preference.unsavedChoice {
                Label(
                    unsaved
                        ? "켜기를 저장하지 못해 꺼 두었어요."
                        : "끄기를 저장하지 못했어요. 지금은 꺼져 있지만 앱을 다시 열면 다시 켜질 수 있어요.",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Button("다시 저장") { preference.retrySave() }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            if enabled {
                LabeledContent("상태", value: Self.stateText(host.state, connections: host.connectedRemotes))
                if host.isPairingOpen {
                    LabeledContent("새 기기 PIN") {
                        Text(verbatim: host.pin)
                            .font(.title2.monospacedDigit().weight(.semibold))
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    Button("새 기기 페어링 닫기") { host.closePairing() }
                } else {
                    Button("새 기기 페어링 시작") { host.openPairing() }
                        .disabled(host.state == .off || host.state == .failed ||
                                  host.pairedDevices.count >= ReaderRemoteHostPairings.maxPairings)
                }
                if host.failedAttempts > 0 {
                    LabeledContent("인증 실패", value: "\(host.failedAttempts)회")
                    Button("잠금 풀고 새 PIN 만들기") { host.rotatePIN() }
                        .accessibilityHint("시도 제한을 풀고 PIN을 바꿔요. 저장된 페어링과 이미 연결된 리모컨은 그대로예요.")
                }
            }
        } header: {
            Text("이 기기를 리모컨으로 조작")
        } footer: {
            Text("PIN은 새 기기 한 대를 연결할 때만 최대 3분 동안 쓸 수 있어요. 처음 연결하는 과정이 가로채이면 나중 연결도 안전하지 않을 수 있으니, 믿을 수 있는 Wi-Fi에서만 연결해 주세요. 연결 정보는 이 기기에만 남고 동기화하거나 백업하지 않아요. 비밀 서재 책의 제목과 읽는 위치는 공유하지 않아요.")
        }
    }

    private static func stateText(_ state: ReaderRemoteHost.State, connections: Int) -> String {
        switch state {
        case .off: return "앱을 열면 시작해요"
        case .waitingForPairing: return "새 기기 페어링을 시작해 주세요"
        case .starting: return "준비하는 중…"
        case .advertising: return connections > 0 ? "리모컨 \(connections)대 연결됨" : "연결을 기다리는 중"
        case .waiting: return "로컬 네트워크 접근 권한과 Wi-Fi를 확인해 주세요"
        case .failed: return "시작하지 못했어요. 껐다 켜 보세요"
        }
    }
}

@MainActor
private struct ReaderRemotePairedDevicesSection: View {
    @State private var confirmRevokeAll = false

    var body: some View {
        let host = ReaderRemoteHost.shared
        Section {
            if host.pairedDevices.isEmpty {
                Text("페어링된 기기가 없어요. 위에서 새 기기 페어링을 시작할 수 있어요.")
                    .foregroundStyle(.secondary)
            }
            ForEach(host.pairedDevices) { device in
                let name = device.name.isEmpty ? "이름 없는 리모컨" : device.name
                LabeledContent {
                    Button("해제", role: .destructive) { host.revoke(device.id) }
                        .accessibilityLabel("\(name) 페어링 해제")
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: name)
                        Text(device.pairedAt, format: .dateTime.year().month().day())
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !host.pairedDevices.isEmpty {
                Button("모든 페어링 해제", role: .destructive) { confirmRevokeAll = true }
                    .confirmationDialog("모든 페어링을 해제할까요?", isPresented: $confirmRevokeAll, titleVisibility: .visible) {
                        Button("모든 페어링 해제", role: .destructive) { host.revokeAll() }
                        Button("취소", role: .cancel) {}
                    } message: {
                        Text("연결된 리모컨도 끊겨요. 다시 연결하려면 새로 페어링해야 해요.")
                    }
            }
        } header: {
            Text("페어링된 기기")
        }
    }
}
