import Dispatch
import Foundation
import XCTest
@testable import TransferKit

final class SessionAuthPropertyTests: XCTestCase {
    func testLocalReissueRetainsSharedCooldownEscalationAndExistingToken() throws {
        for failureBudget in 1...4 {
            for threshold in 1...4 {
                for peers in 1...3 {
                    let state = AuthPropertyState()
                    let limits = TransferAuthLimits(maxConsecutiveFailures: threshold, baseLockoutSeconds: 2,
                                                    maxLockoutSeconds: 8, maxFailuresPerSession: failureBudget)
                    let auth = TransferSessionAuth(limits: limits, now: { state.now() }, generatePIN: { state.nextPIN() })
                    let label = "budget=\(failureBudget) threshold=\(threshold) peers=\(peers)"
                    guard case let .granted(token) = auth.authenticate(pin: auth.startSession(), client: "paired") else {
                        XCTFail("Initial pairing failed: \(label)")
                        continue
                    }
                    var cooldown = 2
                    var pin = try XCTUnwrap(auth.pin, label)
                    var retired = Set<String>()
                    for cycle in 0..<3 {
                        XCTAssertFalse(auth.canReissuePIN, label)
                        XCTAssertNil(auth.reissuePIN(), label)
                        var lastPeer = ""
                        for attempt in 1...failureBudget {
                            let peer = "\(cycle)-\((attempt - 1) / threshold)-\((attempt + cycle) % peers)"
                            lastPeer = peer
                            let result = auth.authenticate(pin: "incorrect", client: peer)
                            if attempt == failureBudget {
                                XCTAssertEqual(result, .exhausted, label)
                                XCTAssertNil(auth.pin, label)
                            } else if attempt.isMultiple(of: threshold) {
                                XCTAssertEqual(result, .locked(retryAfterSeconds: cooldown), label)
                                state.advance(cooldown)
                                cooldown = min(8, cooldown * 2)
                            } else {
                                XCTAssertEqual(result, .rejected(remainingAttempts: min(
                                    threshold - (attempt - 1) % threshold - 1, failureBudget - attempt
                                )), label)
                            }
                        }
                        retired.insert(pin)
                        XCTAssertTrue(auth.canReissuePIN, label)
                        pin = try XCTUnwrap(auth.reissuePIN(), label)
                        XCTAssertFalse(retired.contains(pin), label)
                        XCTAssertTrue(auth.isValid(token: token, client: "paired"), label)
                        XCTAssertFalse(auth.isValid(token: token, client: "different"), label)
                        for peer in [lastPeer, "new-peer"] {
                            XCTAssertEqual(auth.authenticate(pin: pin, client: peer), .locked(retryAfterSeconds: cooldown), label)
                        }
                        state.advance(cooldown - 1)
                        XCTAssertEqual(auth.authenticate(pin: pin, client: "new-peer"), .locked(retryAfterSeconds: 1), label)
                        state.advance(1)
                        cooldown = min(8, cooldown * 2)
                    }
                    guard case let .granted(newToken) = auth.authenticate(pin: pin, client: "new-peer") else {
                        XCTFail("Fresh PIN did not pair at the deadline: \(label)")
                        continue
                    }
                    auth.endSession()
                    XCTAssertFalse(auth.isValid(token: token, client: "paired"), label)
                    XCTAssertFalse(auth.isValid(token: newToken, client: "new-peer"), label)
                }
            }
        }
    }

    func testReentrantPINNotificationsFollowMutationOrderAtEveryRotation() {
        for reenterAt in 0...5 {
            let state = AuthPropertyState(shutdownAt: reenterAt)
            let auth = TransferSessionAuth(pinDidChange: { state.record($0) }, generatePIN: { state.nextPIN() })
            state.auth = auth
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var pin: String? = auth.startSession()
                for _ in 0..<reenterAt {
                    guard let current = pin else { break }
                    _ = auth.authenticate(pin: current)
                    pin = auth.pin
                }
                done.signal()
            }
            guard done.wait(timeout: .now() + 5) == .success else {
                XCTFail("Reentrant shutdown blocked at notification \(reenterAt)")
                return
            }
            let expected = (0...reenterAt).map { Optional("fixture-\($0)") } + [nil]
            XCTAssertEqual(state.values(), expected, "shutdown at notification \(reenterAt)")
            XCTAssertNil(auth.pin)
        }
    }

    func testSuccessfulPairingResetsConsecutiveButNotSessionFailures() throws {
        for beforePair in 1...3 {
            for afterPair in 1...3 {
                let total = beforePair + afterPair
                let threshold = max(beforePair, afterPair) + 1
                let state = AuthPropertyState()
                let auth = TransferSessionAuth(limits: .init(maxConsecutiveFailures: threshold, baseLockoutSeconds: 2,
                                                             maxFailuresPerSession: total),
                                               now: { state.now() }, generatePIN: { state.nextPIN() })
                let pin = auth.startSession()
                let label = "before=\(beforePair) after=\(afterPair)"
                for step in 1...beforePair {
                    XCTAssertEqual(auth.authenticate(pin: "incorrect", client: "first"),
                                   .rejected(remainingAttempts: min(threshold - step, total - step)), label)
                }
                guard case let .granted(token) = auth.authenticate(pin: pin, client: "first") else {
                    XCTFail("Pairing failed: \(label)")
                    continue
                }
                for step in 1...afterPair {
                    let expected: TransferAuthResult = step == afterPair ? .exhausted :
                        .rejected(remainingAttempts: min(threshold - step, afterPair - step))
                    XCTAssertEqual(auth.authenticate(pin: "incorrect", client: "second"), expected, label)
                }
                let fresh = try XCTUnwrap(auth.reissuePIN(), label)
                XCTAssertTrue(auth.isValid(token: token, client: "first"), label)
                XCTAssertEqual(auth.authenticate(pin: fresh, client: "third"), .locked(retryAfterSeconds: 2), label)
                state.advance(2)
                guard case .granted = auth.authenticate(pin: fresh, client: "third") else {
                    XCTFail("Fresh PIN did not pair after cooldown: \(label)")
                    continue
                }
            }
        }
    }

    func testNonpositiveTokenLimitsDisableIssuanceAndLargeCooldownsSaturate() {
        for slots in [Int.min, -1, 0, 1] {
            for (base, expected) in [(0.25, 1), (1.25, 2), (60, 60), (Double(Int.max), Int.max),
                                     (.greatestFiniteMagnitude, Int.max), (.infinity, Int.max)] {
                let state = AuthPropertyState()
                let auth = TransferSessionAuth(
                    limits: .init(maxConsecutiveFailures: 1, baseLockoutSeconds: base, maxActiveTokens: slots),
                    now: { state.now() }, generatePIN: { state.nextPIN() }
                )
                let pin = auth.startSession()
                let label = "slots=\(slots) base=\(base)"
                if slots <= 0 {
                    XCTAssertEqual(auth.authenticate(pin: pin), .inactive, label)
                } else {
                    XCTAssertEqual(auth.authenticate(pin: "incorrect", client: "first"), .locked(retryAfterSeconds: expected), label)
                    XCTAssertEqual(auth.authenticate(pin: pin, client: "second"), .locked(retryAfterSeconds: expected), label)
                }
                XCTAssertEqual(auth.pin, pin, label)
            }
        }
    }

    func testBothDefaultClockInitializersStayOnUptimeAcrossLifecycle() {
        let state = AuthPropertyState()
        for auth in [TransferSessionAuth(), TransferSessionAuth(generatePIN: { state.nextPIN() })] {
            for operation in 0...3 {
                if operation == 1 { auth.startSession() }
                if operation == 2, let pin = auth.pin { _ = auth.authenticate(pin: pin) }
                if operation == 3 { auth.endSession() }
                let lower = ProcessInfo.processInfo.systemUptime
                let timestamp = auth.now().timeIntervalSinceReferenceDate
                let upper = ProcessInfo.processInfo.systemUptime
                XCTAssertTrue((lower...upper).contains(timestamp), "operation=\(operation) time=\(timestamp)")
            }
        }
    }
}

private final class AuthPropertyState: @unchecked Sendable {
    private let lock = NSLock()
    private let shutdownAt: Int?
    private var elapsed = 0
    private var serial = 0
    private var notifications: [String?] = []
    weak var auth: TransferSessionAuth?

    init(shutdownAt: Int? = nil) { self.shutdownAt = shutdownAt }

    func nextPIN() -> String {
        lock.withLock {
            defer { serial += 1 }
            return "fixture-\(serial)"
        }
    }

    func now() -> Date { lock.withLock { Date(timeIntervalSinceReferenceDate: Double(elapsed)) } }

    func advance(_ seconds: Int) { lock.withLock { elapsed += seconds } }

    func record(_ pin: String?) {
        let shouldStop = lock.withLock { pin != nil && notifications.count == shutdownAt }
        if shouldStop { auth?.endSession() }
        lock.withLock { notifications.append(pin) }
    }

    func values() -> [String?] { lock.withLock { notifications } }
}
