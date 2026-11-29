import Foundation

public struct TransferAuthLimits: Sendable, Hashable {
    public var maxConsecutiveFailures: Int
    public var baseLockoutSeconds: Double
    public var maxLockoutSeconds: Double
    public var maxFailuresPerSession: Int
    public var tokenLifetimeSeconds: Double
    public var tokenIdleSeconds: Double
    public var maxActiveTokens: Int

    public static let standard = TransferAuthLimits()

    public init(
        maxConsecutiveFailures: Int = 5,
        baseLockoutSeconds: Double = 30,
        maxLockoutSeconds: Double = 300,
        maxFailuresPerSession: Int = 20,
        tokenLifetimeSeconds: Double = 1800,
        tokenIdleSeconds: Double = 600,
        maxActiveTokens: Int = 16
    ) {
        self.maxConsecutiveFailures = maxConsecutiveFailures
        self.baseLockoutSeconds = baseLockoutSeconds
        self.maxLockoutSeconds = maxLockoutSeconds
        self.maxFailuresPerSession = maxFailuresPerSession
        self.tokenLifetimeSeconds = tokenLifetimeSeconds
        self.tokenIdleSeconds = tokenIdleSeconds
        self.maxActiveTokens = maxActiveTokens
    }
}

public enum TransferAuthResult: Sendable, Equatable {
    case granted(token: String)
    case rejected(remainingAttempts: Int)
    case locked(retryAfterSeconds: Int)
    case exhausted
    case inactive
}

public final class TransferSessionAuth: @unchecked Sendable {
    private static let maxConsumedPINs = 1024

    private struct TokenEntry {
        let token: String
        let client: String?
        let expiresAt: Date
        var idleExpiresAt: Date

        func isExpired(at time: Date) -> Bool {
            expiresAt <= time || idleExpiresAt <= time
        }
    }

    private struct ClientFailures {
        var count = 0
        var lockedUntil: Date? = nil
    }

    private let limits: TransferAuthLimits
    let now: @Sendable () -> Date
    private let pinDidChange: (@Sendable (String?) -> Void)?
    private let generatePIN: @Sendable () -> String
    private let lock = NSLock()

    private var isActive = false
    private var isExhausted = false
    private var currentPin: String?
    private var consumedPINs: Set<String> = []
    private var tokens: [TokenEntry] = []
    private var consecutiveFailures = 0
    private var totalFailures = 0
    private var lockoutCount = 0
    private var lockedUntil: Date?
    private var clientFailures: [String: ClientFailures] = [:]
    private var pendingPINNotifications: [String?] = []
    private var isDeliveringPINNotifications = false

    public convenience init(
        limits: TransferAuthLimits = .standard,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) },
        pinDidChange: (@Sendable (String?) -> Void)? = nil
    ) {
        self.init(limits: limits, now: now, pinDidChange: pinDidChange, generatePIN: { Self.generatePIN() })
    }

    init(
        limits: TransferAuthLimits = .standard,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) },
        pinDidChange: (@Sendable (String?) -> Void)? = nil,
        generatePIN: @escaping @Sendable () -> String
    ) {
        var limits = limits
        limits.maxActiveTokens = max(0, limits.maxActiveTokens)
        limits.baseLockoutSeconds = Self.boundedLockoutSeconds(limits.baseLockoutSeconds)
        limits.maxLockoutSeconds = max(limits.baseLockoutSeconds, Self.boundedLockoutSeconds(limits.maxLockoutSeconds))
        self.limits = limits
        self.now = now
        self.pinDidChange = pinDidChange
        self.generatePIN = generatePIN
    }

    @discardableResult
    public func startSession() -> String {
        lock.lock()
        let newPin = generatePIN()
        isActive = true
        isExhausted = false
        currentPin = newPin
        consumedPINs.removeAll()
        tokens.removeAll()
        consecutiveFailures = 0
        totalFailures = 0
        lockoutCount = 0
        lockedUntil = nil
        clientFailures.removeAll()
        unlockAndNotifyPINChange(.some(newPin))
        return newPin
    }

    public func endSession() {
        lock.lock()
        let hadPin = currentPin != nil
        isActive = false
        isExhausted = false
        currentPin = nil
        consumedPINs.removeAll()
        tokens.removeAll()
        consecutiveFailures = 0
        totalFailures = 0
        lockoutCount = 0
        lockedUntil = nil
        clientFailures.removeAll()
        unlockAndNotifyPINChange(hadPin ? .some(nil) : nil)
    }

    public var pin: String? {
        lock.lock()
        defer { lock.unlock() }
        return currentPin
    }

    public var canReissuePIN: Bool {
        lock.lock()
        defer { lock.unlock() }
        return canReissuePINWhileLocked
    }

    /// Call only from the device's local pairing controls.
    @discardableResult
    public func reissuePIN() -> String? {
        lock.lock()
        guard canReissuePINWhileLocked else {
            lock.unlock()
            return nil
        }

        let newPin = unusedPIN()
        isExhausted = false
        currentPin = newPin
        // A fresh PIN renews the failure budget while the shared backoff continues.
        totalFailures = 0
        let currentTime = now()
        clientFailures = clientFailures.filter { ($0.value.lockedUntil ?? currentTime) > currentTime }
        unlockAndNotifyPINChange(.some(newPin))
        return newPin
    }

    private var canReissuePINWhileLocked: Bool {
        isActive && isExhausted && consumedPINs.count < Self.maxConsumedPINs
    }

    public func authenticate(pin candidate: String, client: String? = nil) -> TransferAuthResult {
        var callbackPin: String??
        let result: TransferAuthResult

        lock.lock()
        if !isActive || limits.maxActiveTokens == 0 {
            result = .inactive
        } else if isExhausted || currentPin == nil {
            result = .exhausted
        } else {
            let currentTime = now()
            if let until = lockedUntil, currentTime >= until {
                lockedUntil = nil
                consecutiveFailures = 0
            }
            let clientDeadline = client.flatMap { clientFailures[$0]?.lockedUntil }
            let deadline = max(lockedUntil ?? currentTime, clientDeadline ?? currentTime)
            if currentTime < deadline {
                let retryAfter = Self.retryAfterSeconds(deadline.timeIntervalSince(currentTime))
                result = .locked(retryAfterSeconds: retryAfter)
            } else {
                if let client, clientDeadline != nil { clientFailures.removeValue(forKey: client) }
                result = evaluateAttempt(candidate: candidate, client: client, at: currentTime, callbackPin: &callbackPin)
            }
        }
        unlockAndNotifyPINChange(callbackPin)
        return result
    }

    private func unlockAndNotifyPINChange(_ pin: String??) {
        guard let pin, let pinDidChange else {
            lock.unlock()
            return
        }
        pendingPINNotifications.append(pin)
        guard !isDeliveringPINNotifications else {
            lock.unlock()
            return
        }

        // One caller drains updates in order while callbacks are free to reenter auth.
        isDeliveringPINNotifications = true
        repeat {
            let notifications = pendingPINNotifications
            pendingPINNotifications.removeAll()
            lock.unlock()
            for pin in notifications { pinDidChange(pin) }
            lock.lock()
        } while !pendingPINNotifications.isEmpty
        isDeliveringPINNotifications = false
        lock.unlock()
    }

    public func isValid(token: String, client: String? = nil) -> Bool {
        guard !token.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard isActive else { return false }

        let currentTime = now()
        tokens.removeAll { $0.isExpired(at: currentTime) }

        var matched = false
        for index in tokens.indices where Self.constantTimeEquals(tokens[index].token, token) {
            let boundClient = tokens[index].client
            guard boundClient == nil || boundClient == client else { continue }
            tokens[index].idleExpiresAt = idleDeadline(from: currentTime)
            matched = true
        }
        return matched
    }

    private func idleDeadline(from time: Date) -> Date {
        time.addingTimeInterval(max(0, limits.tokenIdleSeconds))
    }

    private func evaluateAttempt(
        candidate: String,
        client: String?,
        at currentTime: Date,
        callbackPin: inout String??
    ) -> TransferAuthResult {
        guard let expectedPin = currentPin else {
            return .exhausted
        }

        if Self.constantTimeEquals(candidate, expectedPin) {
            consumedPINs.insert(expectedPin)
            consecutiveFailures = 0
            if let client { clientFailures.removeValue(forKey: client) }
            tokens.removeAll { $0.isExpired(at: currentTime) }

            let token = Self.generateToken()
            while tokens.count >= limits.maxActiveTokens {
                tokens.removeFirst()
            }
            let lifetime = max(0, limits.tokenLifetimeSeconds)
            tokens.append(TokenEntry(
                token: token,
                client: client,
                expiresAt: currentTime.addingTimeInterval(lifetime),
                idleExpiresAt: idleDeadline(from: currentTime)
            ))

            if consumedPINs.count == Self.maxConsumedPINs {
                // Evicting consumed PINs would allow reuse. Require a new session instead.
                isExhausted = true
                currentPin = nil
                callbackPin = .some(nil)
            } else {
                let rotatedPin = unusedPIN()
                currentPin = rotatedPin
                callbackPin = .some(rotatedPin)
            }
            return .granted(token: token)
        }

        consecutiveFailures += 1
        totalFailures += 1

        let maxSessionFailures = max(1, limits.maxFailuresPerSession)
        let maxConsecutive = max(1, limits.maxConsecutiveFailures)
        let exhausted = totalFailures >= maxSessionFailures
        var clientCount = 0
        if let client {
            clientCount = (clientFailures[client]?.count ?? 0) + 1
            clientFailures[client] = ClientFailures(count: clientCount)
        }

        let lockClient = client != nil && (clientCount >= maxConsecutive || exhausted)
        // Exhaustion also starts the shared cooldown, so a local PIN reissue cannot skip it.
        let lockSession = consecutiveFailures >= maxConsecutive || exhausted
        if lockClient || lockSession {
            let exponent = Double(min(lockoutCount, 30))
            let duration = min(limits.maxLockoutSeconds, limits.baseLockoutSeconds * pow(2.0, exponent))
            let deadline = currentTime.addingTimeInterval(duration)
            if let client, lockClient { clientFailures[client] = ClientFailures(lockedUntil: deadline) }
            if lockSession {
                lockoutCount += 1
                consecutiveFailures = 0
                lockedUntil = deadline
            }
            if !exhausted {
                return .locked(retryAfterSeconds: Self.retryAfterSeconds(duration))
            }
        }

        if exhausted {
            consumedPINs.insert(expectedPin)
            isExhausted = true
            currentPin = nil
            callbackPin = .some(nil)
            return .exhausted
        }

        let remainingConsecutive = maxConsecutive - max(consecutiveFailures, clientCount)
        let remainingSession = maxSessionFailures - totalFailures
        return .rejected(remainingAttempts: min(remainingConsecutive, remainingSession))
    }

    private static func boundedLockoutSeconds(_ seconds: Double) -> Double {
        seconds > 0 ? min(seconds, Double(Int.max)) : 0
    }

    private static func retryAfterSeconds(_ seconds: Double) -> Int {
        Int(exactly: max(1, ceil(seconds))) ?? Int.max
    }

    private func unusedPIN() -> String {
        var pin = generatePIN()
        while consumedPINs.contains(pin) {
            pin = generatePIN()
        }
        return pin
    }

    private static func generatePIN() -> String {
        var rng = SystemRandomNumberGenerator()
        let bound: UInt32 = 1_000_000
        let threshold = (0 &- bound) % bound
        var value: UInt32
        repeat {
            value = UInt32.random(in: UInt32.min...UInt32.max, using: &rng)
        } while value < threshold
        let pinNumber = value % bound

        var digits = [UInt8](repeating: 0x30, count: 6)
        var remainder = pinNumber
        for index in stride(from: 5, through: 0, by: -1) {
            digits[index] = 0x30 &+ UInt8(remainder % 10)
            remainder /= 10
        }
        return String(decoding: digits, as: UTF8.self)
    }

    private static func generateToken() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...UInt8.max, using: &rng)
        }
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for byte in bytes {
            hex.append(hexDigits[Int(byte >> 4)])
            hex.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff = a.count ^ b.count
        let count = min(a.count, b.count)
        for index in 0..<count {
            diff |= Int(a[index] ^ b[index])
        }
        return diff == 0
    }
}
