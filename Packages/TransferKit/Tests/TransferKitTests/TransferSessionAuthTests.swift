import Foundation
import XCTest
@testable import TransferKit

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = initial
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class PINSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String]

    init(_ values: [String]) {
        self.values = values
    }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return values.removeFirst()
    }
}

private final class PinRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var history: [String?] = []

    func record(_ pin: String?) {
        lock.lock()
        history.append(pin)
        lock.unlock()
    }

    func values() -> [String?] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }
}

final class TransferSessionAuthTests: XCTestCase {
    func testSessionLifecycleAndPINFormat() {
        let recorder = PinRecorder()
        let auth = TransferSessionAuth(pinDidChange: { recorder.record($0) })

        XCTAssertNil(auth.pin)
        XCTAssertEqual(auth.authenticate(pin: "123456"), .inactive)
        XCTAssertFalse(auth.isValid(token: "anything"))

        let firstPIN = auth.startSession()
        XCTAssertEqual(firstPIN.count, 6)
        XCTAssertTrue(firstPIN.allSatisfy { $0 >= "0" && $0 <= "9" })
        XCTAssertEqual(auth.pin, firstPIN)

        auth.endSession()
        XCTAssertNil(auth.pin)
        XCTAssertEqual(auth.authenticate(pin: firstPIN), .inactive)
        auth.endSession() // Idempotent

        let secondPIN = auth.startSession()
        XCTAssertEqual(secondPIN.count, 6)
        XCTAssertEqual(auth.pin, secondPIN)
        XCTAssertEqual(recorder.values(), [firstPIN, nil, secondPIN])
    }

    func testSuccessfulAuthGrantsTokenAndRotatesPIN() {
        let recorder = PinRecorder()
        let auth = TransferSessionAuth(pinDidChange: { recorder.record($0) })
        let initialPIN = auth.startSession()

        let result = auth.authenticate(pin: initialPIN)
        guard case .granted(let token) = result else {
            return XCTFail("Expected granted token, got \(result)")
        }

        XCTAssertGreaterThanOrEqual(token.utf8.count, 64)
        XCTAssertTrue(auth.isValid(token: token))
        XCTAssertFalse(auth.isValid(token: ""))
        XCTAssertFalse(auth.isValid(token: String(token.dropLast()) + (token.last == "a" ? "b" : "a")))

        let rotatedPIN = auth.pin
        XCTAssertNotNil(rotatedPIN)
        XCTAssertEqual(rotatedPIN?.count, 6)
        XCTAssertEqual(recorder.values(), [initialPIN, rotatedPIN])

        XCTAssertNotEqual(rotatedPIN, initialPIN)
        XCTAssertEqual(auth.authenticate(pin: initialPIN), .rejected(remainingAttempts: 4))
    }

    func testRotationResamplesWhenGeneratorRepeatsConsumedPIN() {
        let source = PINSequence(["123456", "123456", "123456", "654321"])
        let recorder = PinRecorder()
        let auth = TransferSessionAuth(pinDidChange: { recorder.record($0) }, generatePIN: { source.next() })
        let original = auth.startSession()
        guard case .granted = auth.authenticate(pin: original) else {
            return XCTFail("Expected authentication to succeed")
        }
        XCTAssertEqual(auth.pin, "654321")
        XCTAssertEqual(recorder.values(), [original, "654321"])
        XCTAssertEqual(auth.authenticate(pin: original), .rejected(remainingAttempts: 4))
    }

    func testRotationRejectsNonconsecutivePINReuseUntilSessionRestarts() {
        let source = PINSequence(["123456", "654321", "123456", "975310", "123456", "654321", "246810"])
        let auth = TransferSessionAuth(
            limits: TransferAuthLimits(maxActiveTokens: 1),
            generatePIN: { source.next() }
        )
        let firstPIN = auth.startSession()
        guard case .granted(let firstToken) = auth.authenticate(pin: firstPIN),
              case .granted = auth.authenticate(pin: "654321") else {
            return XCTFail("Expected both fresh PINs to grant access")
        }

        XCTAssertFalse(auth.isValid(token: firstToken))
        XCTAssertEqual(auth.pin, "975310")
        XCTAssertEqual(auth.authenticate(pin: firstPIN), .rejected(remainingAttempts: 4))

        let restartedPIN = auth.startSession()
        XCTAssertEqual(restartedPIN, firstPIN)
        guard case .granted = auth.authenticate(pin: restartedPIN) else {
            return XCTFail("Expected the restarted session to grant access")
        }
        XCTAssertEqual(auth.pin, "654321")
    }

    func testPINHistoryLimitRequiresRestartWithoutRevokingIssuedToken() throws {
        let pins = (0..<1025).map { number in
            let digits = String(number)
            return String(repeating: "0", count: 6 - digits.count) + digits
        }
        let source = PINSequence(pins)
        let auth = TransferSessionAuth(generatePIN: { source.next() })
        auth.startSession()
        var lastToken: String?
        for pin in pins.prefix(1024) {
            guard case .granted(let token) = auth.authenticate(pin: pin) else {
                return XCTFail("Expected fresh PIN to grant access")
            }
            lastToken = token
        }

        XCTAssertNil(auth.pin)
        XCTAssertEqual(auth.authenticate(pin: "999999"), .exhausted)
        XCTAssertTrue(auth.isValid(token: try XCTUnwrap(lastToken)))
        XCTAssertEqual(auth.startSession(), pins[1024])
    }

    func testLockoutEscalationAndClockExpiry() {
        let clock = ClockBox()
        let limits = TransferAuthLimits(
            maxConsecutiveFailures: 5,
            baseLockoutSeconds: 30,
            maxLockoutSeconds: 100,
            maxFailuresPerSession: 20,
            tokenLifetimeSeconds: 7200,
            maxActiveTokens: 16
        )
        let auth = TransferSessionAuth(limits: limits, now: { clock.now() })
        let pin = auth.startSession()
        let wrongPIN = pin == "000000" ? "999999" : "000000"

        for attempt in 1...4 {
            let client = "192.0.2.\(attempt)"
            XCTAssertEqual(auth.authenticate(pin: wrongPIN, client: client), .rejected(remainingAttempts: 5 - attempt))
        }

        // 5th wrong attempt locks for 30s
        XCTAssertEqual(auth.authenticate(pin: wrongPIN, client: "192.0.2.5"), .locked(retryAfterSeconds: 30))

        // Even the correct PIN is rejected while locked
        clock.advance(by: 10)
        XCTAssertEqual(auth.authenticate(pin: pin, client: "192.0.2.6"), .locked(retryAfterSeconds: 20))
        XCTAssertEqual(auth.pin, pin)

        // Lockout expires after 30s
        clock.advance(by: 20)
        if case .granted(let token) = auth.authenticate(pin: pin) {
            XCTAssertTrue(auth.isValid(token: token))
        } else {
            XCTFail("Expected auth to succeed after lockout expired")
        }

        // Trigger second lockout (60s)
        let nextWrong = auth.pin == "000000" ? "999999" : "000000"
        for remaining in stride(from: 4, through: 1, by: -1) {
            XCTAssertEqual(auth.authenticate(pin: nextWrong), .rejected(remainingAttempts: remaining))
        }
        XCTAssertEqual(auth.authenticate(pin: nextWrong), .locked(retryAfterSeconds: 60))

        // Trigger third lockout (capped at 100s instead of 120s)
        clock.advance(by: 60)
        for remaining in stride(from: 4, through: 1, by: -1) {
            XCTAssertEqual(auth.authenticate(pin: nextWrong), .rejected(remainingAttempts: remaining))
        }
        XCTAssertEqual(auth.authenticate(pin: nextWrong), .locked(retryAfterSeconds: 100))
    }

    func testSessionExhaustionAfterMaxFailures() {
        let clock = ClockBox()
        let recorder = PinRecorder()
        let auth = TransferSessionAuth(now: { clock.now() }, pinDidChange: { recorder.record($0) })
        let pin = auth.startSession()
        let wrongPIN = pin == "000000" ? "999999" : "000000"

        for attempt in 1...19 {
            let result = auth.authenticate(pin: wrongPIN)
            if attempt % 5 == 0 {
                guard case .locked(let retry) = result else {
                    return XCTFail("Expected lock at attempt \(attempt), got \(result)")
                }
                clock.advance(by: TimeInterval(retry))
            } else {
                guard case .rejected = result else {
                    return XCTFail("Expected rejection at attempt \(attempt), got \(result)")
                }
            }
        }

        // 20th failure burns the PIN
        XCTAssertEqual(auth.authenticate(pin: wrongPIN), .exhausted)
        XCTAssertNil(auth.pin)
        XCTAssertEqual(auth.authenticate(pin: pin), .exhausted)
        XCTAssertEqual(recorder.values().last, .some(nil))

        // Starting a new session resets everything
        let freshPIN = auth.startSession()
        XCTAssertEqual(auth.pin, freshPIN)
        if case .granted = auth.authenticate(pin: freshPIN) {
        } else {
            XCTFail("Expected fresh session to allow authentication")
        }
    }

    func testSuccessfulUsesRefreshIdleDeadline() {
        let clock = ClockBox()
        let auth = TransferSessionAuth(now: { clock.now() })
        guard case .granted(let token) = auth.authenticate(pin: auth.startSession()) else {
            return XCTFail("Expected token")
        }

        clock.advance(by: 599)
        // A token issued without a client can still be used from a known peer.
        XCTAssertTrue(auth.isValid(token: token, client: "192.0.2.1"))
        clock.advance(by: 599)
        XCTAssertTrue(auth.isValid(token: token))
        clock.advance(by: 600)
        XCTAssertFalse(auth.isValid(token: token))
    }

    func testWrongClientCannotRefreshIdleDeadline() {
        let clock = ClockBox()
        let auth = TransferSessionAuth(limits: TransferAuthLimits(tokenIdleSeconds: 10), now: { clock.now() })
        let client = "192.0.2.1"
        guard case .granted(let token) = auth.authenticate(pin: auth.startSession(), client: client) else {
            return XCTFail("Expected token")
        }

        clock.advance(by: 9)
        XCTAssertFalse(auth.isValid(token: token, client: "192.0.2.2"))
        clock.advance(by: 1)
        XCTAssertFalse(auth.isValid(token: token, client: client))
    }

    func testActiveTokenStillExpiresAtAbsoluteDeadline() {
        let clock = ClockBox()
        let auth = TransferSessionAuth(now: { clock.now() })
        guard case .granted(let token) = auth.authenticate(pin: auth.startSession()) else {
            return XCTFail("Expected token")
        }

        for _ in 1...3 {
            clock.advance(by: 450)
            XCTAssertTrue(auth.isValid(token: token))
        }
        clock.advance(by: 449)
        XCTAssertTrue(auth.isValid(token: token))
        clock.advance(by: 1)
        XCTAssertFalse(auth.isValid(token: token))
    }

    func testTokenExpirationEvictionAndEndSessionInvalidation() {
        let clock = ClockBox()
        let limits = TransferAuthLimits(
            tokenLifetimeSeconds: 120,
            maxActiveTokens: 2
        )
        let auth = TransferSessionAuth(limits: limits, now: { clock.now() })
        _ = auth.startSession()

        func issueToken() -> String {
            let currentPin = auth.pin!
            guard case .granted(let token) = auth.authenticate(pin: currentPin) else {
                fatalError("Unexpected auth failure")
            }
            return token
        }

        let token1 = issueToken()
        clock.advance(by: 30)
        let token2 = issueToken()
        XCTAssertTrue(auth.isValid(token: token1))
        XCTAssertTrue(auth.isValid(token: token2))

        // Issuing a 3rd token evicts token1 (maxActiveTokens == 2)
        clock.advance(by: 30)
        let token3 = issueToken()
        XCTAssertFalse(auth.isValid(token: token1))
        XCTAssertTrue(auth.isValid(token: token2))
        XCTAssertTrue(auth.isValid(token: token3))

        // Advance past token2's 120s lifetime (token2 issued at t=30 -> expires at t=150; token3 issued at t=60 -> expires at t=180)
        clock.advance(by: 90)
        XCTAssertFalse(auth.isValid(token: token2))
        XCTAssertTrue(auth.isValid(token: token3))

        // endSession invalidates all remaining tokens
        auth.endSession()
        XCTAssertFalse(auth.isValid(token: token3))
    }
}
