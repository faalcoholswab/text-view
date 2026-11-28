import SwiftUI
import UIKit

@MainActor
struct PrivacyLockOverlayView: View {
    @Environment(PrivacyLockManager.self) private var privacyLock
    @FocusState private var keyboardFocused: Bool
    @AccessibilityFocusState(for: .voiceOver) private var headingFocused: Bool
    @State private var pin = ""
    @State private var message: String?
    @State private var confirmsRecovery = false
    private let columns = Array(repeating: GridItem(.flexible(minimum: 44), spacing: 8), count: 3)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heading
                if privacyLock.storageUnavailable {
                    PrivacyLockStatusText(PrivacyLockError.storage.localizedDescription)
                    Button("보안 저장소 다시 확인") { privacyLock.retryStorage() }
                        .buttonStyle(.bordered)
                        .disabled(privacyLock.isBusy)
                } else {
                    if privacyLock.usesBiometrics { biometricButton }
                    PrivacyLockCountdown { remaining in
                        pinPanel(remaining: remaining)
                    }
                }
                if privacyLock.isBusy { ProgressView("본인을 확인하고 있어요.") }
                if let message { PrivacyLockStatusText(message) }
                recovery
            }
            .frame(maxWidth: 420)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background { Color(uiColor: .systemBackground).ignoresSafeArea() }
        .task {
            await Task.yield()
            keyboardFocused = true
            headingFocused = true
        }
        .onAppear {
            // The system prompt may deactivate the scene and replace this view with the snapshot cover.
            Task { await privacyLock.tryBiometricsAutomatically() }
        }
        .onChange(of: message) { _, message in announce(message) }
        .onChange(of: privacyLock.biometricMessage) { _, message in announce(message) }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.title2)
                .accessibilityHidden(true)
            Text("앱이 잠겼어요")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
                .focusable()
                .focused($keyboardFocused)
                .onKeyPress(phases: .down) { press in
                    guard !privacyLock.isBusy, !privacyLock.storageUnavailable,
                          privacyLock.remainingPINLockout() == 0,
                          press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                    switch press.key {
                    case .delete:
                        deleteDigit()
                    case .return:
                        if PrivacyLockManager.isValidPIN(pin) { submit() }
                    default:
                        guard press.characters.utf8.count == 1, let digit = press.characters.utf8.first,
                              (48...57).contains(digit) else { return .ignored }
                        appendDigit(press.characters)
                    }
                    return .handled
                }
        }
    }

    private var biometricButton: some View {
        let (title, icon): (String, String)
        switch privacyLock.biometry {
        case .faceID: (title, icon) = (String(localized: "Face ID로 잠금 풀기"), "faceid")
        case .touchID: (title, icon) = (String(localized: "Touch ID로 잠금 풀기"), "touchid")
        default: (title, icon) = (String(localized: "생체 인증으로 잠금 풀기"), "lock.shield")
        }
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                pin = ""
                message = nil
                Task { await privacyLock.unlockWithBiometrics() }
            } label: {
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: icon)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(Text(title))
            .accessibilityHint("생체 인증으로 앱 잠금을 풀어요.")
            .disabled(privacyLock.isBusy)
            if let status = privacyLock.biometricMessage { PrivacyLockStatusText(status) }
        }
    }

    private func pinPanel(remaining: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("앱 PIN 4~6자리를 입력해 주세요.")
            Text(pin.isEmpty ? String(localized: "입력한 PIN 없음") : String(repeating: "● ", count: pin.count))
                .font(.title3.monospacedDigit())
                .accessibilityLabel("앱 PIN 입력 상태")
                .accessibilityValue(Text("\(pin.count)자리 입력했어요."))
            if !privacyLock.isBusy && remaining > 0 {
                PrivacyLockStatusText(PrivacyLockRecovery.waitMessage(remaining))
            }
            keypad
                .disabled(privacyLock.isBusy || remaining > 0)
            Button(action: submit) {
                Text("PIN으로 잠금 풀기")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(privacyLock.isBusy || remaining > 0 || !PrivacyLockManager.isValidPIN(pin))
        }
    }

    private var keypad: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(1..<10) { digit in
                digitButton(digit)
            }
            Color.clear.accessibilityHidden(true)
            digitButton(0)
            Button(action: deleteDigit) {
                Image(systemName: "delete.left")
                    .font(.title2)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityLabel("마지막 숫자 지우기")
            .accessibilityHint("방금 입력한 PIN 숫자 한 자리를 지워요.")
            .disabled(pin.isEmpty)
        }
        .buttonStyle(.bordered)
    }

    private func digitButton(_ digit: Int) -> some View {
        Button { appendDigit(String(digit)) } label: {
            Text(digit, format: .number)
                .font(.title2.monospacedDigit())
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityLabel(Text("숫자 \(digit)"))
        .accessibilityHint("앱 PIN에 이 숫자를 입력해요.")
        .disabled(pin.count >= 6)
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            if confirmsRecovery {
                Text(PrivacyLockRecovery.explanation)
                Button("본인 확인 후 앱 잠금 끄기", role: .destructive) {
                    confirmsRecovery = false
                    message = nil
                    Task {
                        do { try await privacyLock.recoverWithDeviceAuthentication() }
                        catch { message = PrivacyLockError.message(for: error) }
                    }
                }
                Button("취소") { confirmsRecovery = false }
            } else {
                Button("PIN을 잊었어요") {
                    pin = ""
                    confirmsRecovery = true
                }
                .accessibilityHint("기기에서 본인을 확인해 앱 잠금을 끄는 방법을 안내해요.")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(privacyLock.isBusy)
    }

    private func appendDigit(_ digit: String) {
        guard pin.count < 6 else { return }
        message = nil
        pin += digit
    }

    private func deleteDigit() {
        if !pin.isEmpty { pin.removeLast() }
    }

    private func submit() {
        let submitted = pin
        pin = ""
        message = nil
        Task {
            do { try await privacyLock.unlock(pin: submitted) }
            catch {
                let remaining = privacyLock.remainingPINLockout()
                message = remaining > 0 ? nil : PrivacyLockError.message(for: error)
                if remaining > 0 { announce(PrivacyLockRecovery.waitMessage(remaining)) }
            }
        }
    }

    private func announce(_ message: String?) {
        if let message { UIAccessibility.post(notification: .announcement, argument: message) }
    }
}
