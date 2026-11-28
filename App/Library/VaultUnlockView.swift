import SwiftUI

@MainActor
struct VaultUnlockView: View {
    let onAuthenticated: () -> Void
    let openLockSettings: () -> Void

    @Environment(PrivacyLockManager.self) private var privacyLock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var pin = ""
    @State private var message: String?
    @State private var request: Task<Void, Never>?
    @State private var waitingForActiveScene = false

    var body: some View {
        NavigationStack {
            Form {
                if privacyLock.isEnabled {
                    Section {
                        PrivacyLockCountdown { seconds in
                            SecureField("앱 PIN (숫자 4~6자리)", text: $pin)
                                .keyboardType(.numberPad)
                                .textContentType(.password)
                                .disabled(privacyLock.isBusy || seconds > 0)
                                .frame(minHeight: 44)
                                .onSubmit { submitPIN() }
                            Button("PIN으로 열기", action: submitPIN)
                                .frame(minHeight: 44)
                                .disabled(privacyLock.isBusy || seconds > 0 || !PrivacyLockManager.isValidPIN(pin))
                            if seconds > 0 {
                                PrivacyLockStatusText(PrivacyLockRecovery.waitMessage(seconds))
                            }
                        }
                        if privacyLock.usesBiometrics {
                            Button {
                                authenticate { try await privacyLock.authenticateVaultWithBiometrics() }
                            } label: {
                                Label("\(privacyLock.biometryName)로 열기", systemImage: "lock.shield")
                                    .frame(minHeight: 44)
                            }
                            .disabled(privacyLock.isBusy)
                        }
                    } footer: {
                        Text("앱 잠금에 사용하는 PIN이나 생체 인증으로 비밀 서재를 열어요.")
                    }
                    if let message { PrivacyLockStatusText(message) }
                } else {
                    Section {
                        Text("비밀 서재를 사용하려면 설정에서 앱 잠금을 먼저 켜 주세요.")
                        Button("앱 잠금 설정으로 이동") {
                            dismiss()
                            openLockSettings()
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle("비밀 서재 열기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { dismiss() }
            else if phase == .active && waitingForActiveScene { finishAuthentication() }
        }
        .onDisappear {
            request?.cancel()
            privacyLock.cancelVaultAuthentication()
        }
    }

    private func submitPIN() {
        let entered = pin
        guard PrivacyLockManager.isValidPIN(entered) else { return }
        pin = ""
        authenticate { try await privacyLock.authenticateVault(pin: entered) }
    }

    private func authenticate(_ action: @escaping @MainActor () async throws -> Void) {
        guard request == nil, !privacyLock.isBusy else { return }
        message = nil
        request = Task {
            defer { request = nil }
            do {
                try await action()
                try Task.checkCancellation()
                // The system biometric prompt itself may make the scene inactive.
                if scenePhase == .active { finishAuthentication() }
                else { waitingForActiveScene = true }
            } catch {
                guard !Task.isCancelled else { return }
                message = PrivacyLockError.message(for: error)
            }
        }
    }

    private func finishAuthentication() {
        waitingForActiveScene = false
        guard !privacyLock.isLocked, privacyLock.isEnabled else { return }
        onAuthenticated()
        dismiss()
    }
}
