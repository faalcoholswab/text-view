import SwiftUI

@MainActor
struct PrivacyLockSettingsView: View {
    @Environment(PrivacyLockManager.self) private var privacyLock
    @Environment(\.scenePhase) private var scenePhase
    @State private var action: PrivacyLockPINAction?
    @State private var confirmsRecovery = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if privacyLock.isEnabled {
                    Label("앱 잠금이 켜져 있어요", systemImage: "lock.fill")
                    Button("PIN 변경") { action = .change }
                    Button("앱 잠금 끄기", role: .destructive) { action = .disable }
                } else {
                    Button("앱 잠금 켜기") { action = .enable }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("앱을 화면 밖으로 보내면 다시 잠겨요. 앱 전환 화면에서는 서재와 읽던 책을 가려요. PIN은 이 기기에만 저장해요.")
                    Text("앱 잠금은 Text View 화면만 보호해요. 파일 앱의 ‘Text View’ 폴더에 있는 책 파일과 다른 곳에 있는 원본은 보호하지 않아요. 기기 암호도 함께 사용해 주세요.")
                }
            }

            if privacyLock.isEnabled {
                Section {
                    Toggle(privacyLock.biometryName, isOn: Binding(
                        get: { privacyLock.usesBiometrics },
                        set: { enabled in
                            message = nil
                            if enabled {
                                action = .enableBiometrics
                            } else {
                                do { try privacyLock.disableBiometrics() }
                                catch { message = PrivacyLockError.message(for: error) }
                            }
                        }
                    ))
                } footer: {
                    Text("생체 인증을 켜면 잠금을 풀 때 먼저 시도해요. 사용할 수 없거나 기기의 생체 인증 정보가 바뀌면 앱 PIN으로 풀 수 있어요. 정보가 바뀌었다면 이 옵션을 껐다 다시 켜 주세요.")
                }

                Section {
                    Button("PIN을 잊었어요") { confirmsRecovery = true }
                } footer: {
                    Text(PrivacyLockRecovery.explanation)
                }
            }

            if let message {
                Section { PrivacyLockStatusText(message) }
            }
        }
        .disabled(privacyLock.isBusy)
        .navigationTitle("앱 잠금")
        .sheet(item: $action) { action in
            NavigationStack { PrivacyLockPINForm(action: action) }
        }
        .alert("앱 잠금을 재설정할까요?", isPresented: $confirmsRecovery) {
            Button("본인 확인 후 앱 잠금 끄기", role: .destructive) {
                message = nil
                Task {
                    do { try await privacyLock.recoverWithDeviceAuthentication() }
                    catch { message = PrivacyLockError.message(for: error) }
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text(PrivacyLockRecovery.explanation)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { clearPresentation() }
        }
        .onChange(of: privacyLock.isLocked) { _, locked in
            if locked { clearPresentation() }
        }
    }

    private func clearPresentation() {
        action = nil
        confirmsRecovery = false
        message = nil
    }
}

private enum PrivacyLockPINAction: String, Identifiable {
    case enable, change, disable, enableBiometrics

    var id: Self { self }
    var needsCurrentPIN: Bool { self != .enable }
    var needsNewPIN: Bool { self == .enable || self == .change }

    var title: String {
        switch self {
        case .enable: return String(localized: "앱 잠금 켜기")
        case .change: return String(localized: "PIN 변경")
        case .disable: return String(localized: "앱 잠금 끄기")
        case .enableBiometrics: return String(localized: "생체 인증 켜기")
        }
    }
}

@MainActor
private struct PrivacyLockPINForm: View {
    let action: PrivacyLockPINAction
    @Environment(PrivacyLockManager.self) private var privacyLock
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var new = ""
    @State private var confirmation = ""
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if action.needsCurrentPIN { pinField("현재 PIN", text: $current) }
                if action.needsNewPIN {
                    pinField("새 PIN", text: $new)
                    pinField("새 PIN 확인", text: $confirmation)
                }
            } footer: {
                Text("숫자 4~6자리의 앱 PIN을 입력해 주세요. 기기 암호와는 별개예요.")
                if action == .enable {
                    Text("PIN을 잊었을 때 복구하려면 기기 암호가 설정되어 있어야 해요.")
                }
            }
            PrivacyLockCountdown { countdown in
                let remaining = action.needsCurrentPIN ? countdown : 0
                Section {
                    if let message { PrivacyLockStatusText(message) }
                    if !privacyLock.isBusy && remaining > 0 { PrivacyLockStatusText(PrivacyLockRecovery.waitMessage(remaining)) }
                    if privacyLock.isBusy {
                        ProgressView("PIN을 확인하고 있어요.")
                    }
                    Button(action.title, role: action == .disable ? .destructive : nil, action: submit)
                        .disabled(privacyLock.isBusy || remaining > 0 || !canSubmit)
                }
            }
        }
        .navigationTitle(action.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("취소") { dismiss() }
                    .disabled(privacyLock.isBusy)
            }
        }
        .interactiveDismissDisabled(privacyLock.isBusy)
    }

    private var canSubmit: Bool {
        (!action.needsCurrentPIN || PrivacyLockManager.isValidPIN(current))
            && (!action.needsNewPIN || (PrivacyLockManager.isValidPIN(new) && PrivacyLockManager.isValidPIN(confirmation)))
    }

    private func pinField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .accessibilityHidden(true)
            SecureField(title, text: Binding(
                get: { text.wrappedValue },
                set: { value in
                    text.wrappedValue = String(decoding: value.utf8.filter { (48...57).contains($0) }.prefix(6), as: UTF8.self)
                }
            ))
            .keyboardType(.numberPad)
            .accessibilityLabel(Text(title))
            .accessibilityHint("숫자 4~6자리를 입력해요.")
        }
        .disabled(privacyLock.isBusy)
    }

    private func submit() {
        message = nil
        let currentPIN = current
        let newPIN = new
        let confirmedPIN = confirmation
        current = ""
        Task {
            do {
                switch action {
                case .enable: try await privacyLock.enable(pin: newPIN, confirmation: confirmedPIN)
                case .change: try await privacyLock.changePIN(current: currentPIN, new: newPIN, confirmation: confirmedPIN)
                case .disable: try await privacyLock.disable(pin: currentPIN)
                case .enableBiometrics: try await privacyLock.enableBiometrics(pin: currentPIN)
                }
                new = ""
                confirmation = ""
                dismiss()
            } catch {
                message = PrivacyLockError.message(for: error)
            }
        }
    }
}

enum PrivacyLockRecovery {
    static let explanation = String(localized: "기기 암호 또는 생체 인증으로 본인을 확인하면 앱 잠금이 꺼지고 기존 PIN이 삭제돼요. 서재는 그대로 유지돼요.")

    static func waitMessage(_ seconds: Int) -> String {
        String(localized: "PIN을 다시 입력하려면 \(seconds)초 기다려 주세요.")
    }
}

struct PrivacyLockStatusText: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Text(message)
            .font(.callout)
            .accessibilityLabel(Text(message))
            .fixedSize(horizontal: false, vertical: true)
    }
}
