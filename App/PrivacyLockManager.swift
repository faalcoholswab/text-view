import Foundation
import LocalAuthentication
import Observation

@MainActor
@Observable
final class PrivacyLockManager {
    private var record: PrivacyLockRecord?
    private(set) var isLocked = true
    private(set) var storageUnavailable = true
    private(set) var checkedInitialStorage = false
    private var readingStorage = false
    @ObservationIgnored private var retryAfterStorageRead = false
    private(set) var biometricMessage: String?
    private var operation: UUID?
    private var didTryBiometrics = false
    @ObservationIgnored private var authenticationContext: LAContext?
    @ObservationIgnored private var hasVaultAuthentication = false

    var isEnabled: Bool { storageUnavailable || record != nil }
    var usesBiometrics: Bool { record?.biometricDomain != nil }
    var isBusy: Bool { operation != nil || readingStorage }

    var biometry: LABiometryType {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType
    }

    var biometryName: String {
        switch biometry {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return String(localized: "생체 인증")
        }
    }

    init() {
        retryStorage()
    }

    func retryStorage() {
        guard storageUnavailable, operation == nil else { return }
        if readingStorage {
            retryAfterStorageRead = true
            return
        }
        readingStorage = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PrivacyLockKeychain.readRearmingCooldown() }
            }.value
            guard let self else { return }
            self.readingStorage = false
            let retry = self.retryAfterStorageRead
            self.retryAfterStorageRead = false
            if case .success(let stored) = result {
                self.record = stored
                self.storageUnavailable = false
                self.isLocked = stored != nil
            } else if retry {
                // Protected data can become available while an earlier read is still failing.
                self.retryStorage()
                return
            }
            self.checkedInitialStorage = true
        }
    }

    func sceneDidEnterBackground() {
        if isEnabled { isLocked = true }
        hasVaultAuthentication = false
        operation = nil
        authenticationContext?.invalidate()
        authenticationContext = nil
        didTryBiometrics = false
        biometricMessage = nil
    }

    func remainingPINLockout(at now: PrivacyLockClockReading? = nil) -> Int {
        record?.attempts.remaining(at: now ?? PrivacyLockClock.now) ?? 0
    }

    func unlock(pin: String) async throws {
        guard isLocked else { throw PrivacyLockError.interrupted }
        let request = try begin()
        defer { finish(request) }
        try await verify(pin: pin, request: request)
        isLocked = false
        biometricMessage = nil
    }

    func authenticateVault(pin: String) async throws {
        guard isEnabled, !isLocked else { throw PrivacyLockError.interrupted }
        let request = try begin()
        defer { finish(request) }
        try await verify(pin: pin, request: request)
        hasVaultAuthentication = true
    }

    func authenticateVaultWithBiometrics() async throws {
        guard !isLocked, let domain = record?.biometricDomain else { throw PrivacyLockError.interrupted }
        let request = try begin()
        defer { finish(request) }
        let context = LAContext()
        context.localizedFallbackTitle = String(localized: "앱 PIN 입력")
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        guard context.canEvaluatePolicy(policy, error: nil), context.evaluatedPolicyDomainState == domain else {
            throw PrivacyLockError.biometryUnavailable
        }
        authenticationContext = context
        do {
            let authenticated = try await context.evaluatePolicy(policy, localizedReason: String(localized: "비밀 서재를 열어요."))
            try check(request)
            guard authenticated, context.evaluatedPolicyDomainState == domain else {
                throw PrivacyLockError.biometryUnavailable
            }
            try clearAttempts()
            hasVaultAuthentication = true
        } catch {
            try check(request)
            if let error = error as? PrivacyLockError { throw error }
            if Self.biometricFailure(error) == nil { throw PrivacyLockError.interrupted }
            throw PrivacyLockError.biometryUnavailable
        }
    }

    func consumeVaultAuthentication() -> Bool {
        defer { hasVaultAuthentication = false }
        return hasVaultAuthentication
    }

    func cancelVaultAuthentication() { hasVaultAuthentication = false }

    func enable(pin: String, confirmation: String) async throws {
        guard !isEnabled, !isLocked else { throw PrivacyLockError.interrupted }
        try Self.validate(pin: pin, confirmation: confirmation)
        let request = try begin()
        defer { finish(request) }
        let credential = try await makeCredential(pin: pin, request: request)
        do { try LibrarySpotlight.shared.requirePurge() }
        catch { throw PrivacyLockError.storage }
        try save(PrivacyLockRecord(credential: credential))
    }

    func changePIN(current: String, new: String, confirmation: String) async throws {
        guard isEnabled, !isLocked else { throw PrivacyLockError.interrupted }
        try Self.validate(pin: new, confirmation: confirmation)
        let request = try begin()
        defer { finish(request) }
        try await verify(pin: current, request: request)
        let credential = try await makeCredential(pin: new, request: request)
        guard var updated = record else { throw PrivacyLockError.storage }
        updated.credential = credential
        try save(updated)
    }

    func disable(pin: String) async throws {
        guard isEnabled, !isLocked else { throw PrivacyLockError.interrupted }
        let request = try begin()
        defer { finish(request) }
        try await verify(pin: pin, request: request)
        try removeLock()
    }

    func enableBiometrics(pin: String) async throws {
        guard isEnabled, !isLocked else { throw PrivacyLockError.interrupted }
        let request = try begin()
        defer { finish(request) }
        try await verify(pin: pin, request: request)
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              let domain = context.evaluatedPolicyDomainState else {
            throw PrivacyLockError.biometryUnavailable
        }
        guard var updated = record else { throw PrivacyLockError.storage }
        updated.biometricDomain = domain
        try save(updated)
    }

    func disableBiometrics() throws {
        guard !isLocked, !isBusy, var updated = record else { throw PrivacyLockError.interrupted }
        updated.biometricDomain = nil
        try save(updated)
    }

    func tryBiometricsAutomatically() async {
        guard !didTryBiometrics else { return }
        await unlockWithBiometrics()
    }

    func unlockWithBiometrics() async {
        guard isLocked, let domain = record?.biometricDomain, let request = try? begin() else { return }
        defer { finish(request) }
        didTryBiometrics = true
        biometricMessage = nil
        let context = LAContext()
        context.localizedFallbackTitle = String(localized: "앱 PIN 입력")
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
            biometricMessage = Self.biometricFailure(error)
            return
        }
        guard context.evaluatedPolicyDomainState == domain else {
            biometricMessage = String(localized: "기기의 생체 인증 정보가 바뀌었어요. PIN으로 잠금을 푼 뒤 앱 잠금 설정에서 생체 인증을 다시 켜 주세요.")
            return
        }
        authenticationContext = context
        do {
            let authenticated = try await context.evaluatePolicy(policy, localizedReason: String(localized: "앱 잠금을 풀어요."))
            try check(request)
            guard authenticated else { throw PrivacyLockError.biometryUnavailable }
            guard context.evaluatedPolicyDomainState == domain else {
                biometricMessage = String(localized: "기기의 생체 인증 정보가 바뀌었어요. 앱 PIN을 사용해 주세요.")
                return
            }
            try clearAttempts()
            isLocked = false
        } catch {
            guard operation == request else { return }
            if let lockError = error as? PrivacyLockError {
                biometricMessage = lockError.errorDescription
            } else {
                biometricMessage = Self.biometricFailure(error)
            }
        }
    }

    func recoverWithDeviceAuthentication() async throws {
        guard isEnabled || storageUnavailable else { throw PrivacyLockError.interrupted }
        let request = try begin()
        defer { finish(request) }
        let context = LAContext()
        let policy = LAPolicy.deviceOwnerAuthentication
        guard context.canEvaluatePolicy(policy, error: nil) else { throw PrivacyLockError.recoveryUnavailable }
        authenticationContext = context
        do {
            let authenticated = try await context.evaluatePolicy(policy, localizedReason: String(localized: "잊어버린 앱 PIN을 삭제하고 앱 잠금을 꺼요."))
            try check(request)
            guard authenticated else { throw PrivacyLockError.recoveryFailed }
        } catch {
            try check(request)
            if let error = error as? LAError, [.userCancel, .systemCancel, .appCancel].contains(error.code) {
                throw PrivacyLockError.interrupted
            }
            throw PrivacyLockError.recoveryFailed
        }
        try removeLock()
    }

    static func isValidPIN(_ pin: String) -> Bool {
        (4...6).contains(pin.utf8.count) && pin.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func validate(pin: String, confirmation: String) throws {
        guard isValidPIN(pin) else { throw PrivacyLockError.invalidPIN }
        guard pin == confirmation else { throw PrivacyLockError.confirmationMismatch }
    }

    private func verify(pin: String, request: UUID) async throws {
        guard Self.isValidPIN(pin) else { throw PrivacyLockError.invalidPIN }
        guard var updated = record, !storageUnavailable else { throw PrivacyLockError.storage }
        let now = PrivacyLockClock.now
        if updated.attempts.rearmIfNeeded(at: now) { try save(updated) }
        guard updated.attempts.remaining(at: now) == 0 else { throw PrivacyLockError.pinCooldown }

        // Reserve each attempt before checking it, so killing the app in flight never refunds a guess.
        updated.attempts.reserve(at: now)
        try save(updated)
        let credential = updated.credential
        let matches = await Task.detached(priority: .userInitiated) {
            credential.matches(pin)
        }.value
        try check(request)
        guard matches else { throw PrivacyLockError.incorrectPIN }
        try clearAttempts()
    }

    private func makeCredential(pin: String, request: UUID) async throws -> PrivacyLockCredential {
        let credential = try await Task.detached(priority: .userInitiated) {
            try PrivacyLockCredential.make(pin: pin)
        }.value
        try check(request)
        return credential
    }

    private func save(_ updated: PrivacyLockRecord) throws {
        try PrivacyLockKeychain.save(updated)
        record = updated
    }

    private func clearAttempts() throws {
        guard var updated = record else { throw PrivacyLockError.storage }
        guard updated.attempts.failures > 0 else { return }
        updated.attempts = PrivacyLockAttempts()
        try save(updated)
    }

    private func removeLock() throws {
        try PrivacyLockKeychain.remove()
        record = nil
        hasVaultAuthentication = false
        storageUnavailable = false
        biometricMessage = nil
        didTryBiometrics = false
        isLocked = false
    }

    private func begin() throws -> UUID {
        guard !isBusy else { throw PrivacyLockError.interrupted }
        let request = UUID()
        operation = request
        return request
    }

    private func check(_ request: UUID) throws {
        guard operation == request, !Task.isCancelled else { throw PrivacyLockError.interrupted }
    }

    private func finish(_ request: UUID) {
        guard operation == request else { return }
        authenticationContext?.invalidate()
        authenticationContext = nil
        operation = nil
    }

    private static func biometricFailure(_ error: Error?) -> String? {
        switch (error as? LAError)?.code {
        case .userCancel, .userFallback, .systemCancel, .appCancel:
            return nil
        case .biometryLockout:
            return String(localized: "생체 인증이 잠겼어요. 앱 PIN으로 잠금을 풀어 주세요.")
        case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
            return String(localized: "이 기기에서 생체 인증을 사용할 수 없어요. 앱 PIN을 입력해 주세요.")
        default:
            return String(localized: "생체 인증을 완료하지 못했어요. 다시 시도하거나 앱 PIN을 입력해 주세요.")
        }
    }
}

enum PrivacyLockError: LocalizedError {
    case invalidPIN, confirmationMismatch, incorrectPIN, pinCooldown, storage
    case biometryUnavailable, recoveryUnavailable, recoveryFailed, interrupted

    var errorDescription: String? {
        switch self {
        case .invalidPIN: return String(localized: "PIN은 숫자 4~6자리로 입력해 주세요.")
        case .confirmationMismatch: return String(localized: "새 PIN과 확인용 PIN이 달라요. 다시 입력해 주세요.")
        case .incorrectPIN: return String(localized: "PIN이 맞지 않아요. 다시 확인해 주세요.")
        case .pinCooldown: return String(localized: "남은 시간이 지난 뒤에 다시 입력해 주세요.")
        case .storage: return String(localized: "이 기기의 보안 저장소를 사용할 수 없어요. 기기 잠금을 푼 뒤 다시 시도해 주세요.")
        case .biometryUnavailable: return String(localized: "생체 인증을 사용할 수 없어요. 기기의 생체 인증 설정을 확인해 주세요.")
        case .recoveryUnavailable: return String(localized: "기기의 본인 확인을 사용할 수 없어요. 기기 암호가 설정되어 있는지 확인해 주세요.")
        case .recoveryFailed: return String(localized: "본인 확인을 완료하지 못했어요. 다시 시도해 주세요.")
        case .interrupted: return nil
        }
    }

    static func message(for error: Error) -> String? {
        if let error = error as? Self { return error.errorDescription }
        return String(localized: "작업을 완료하지 못했어요. 다시 시도해 주세요.")
    }
}
