import Dispatch
import Foundation
import XCTest
@testable import TransferKit

final class TransferLowRegressionTests: XCTestCase {
    func testCompletedParserReturnsHeadAtEOFAndPassesThroughLaterBodyBytes() throws {
        var parser = TransferHTTPRequestParser()
        let request = Data("POST / HTTP/1.0\r\nContent-Length: 3\r\n\r\na".utf8)
        guard case .complete(let head, let prefix) = try parser.append(request) else {
            return XCTFail("Expected a completed request head")
        }
        XCTAssertEqual(prefix, Data("a".utf8))

        let remainingBody = Data("bc".utf8)
        XCTAssertEqual(try parser.append(remainingBody), .complete(head: head, bodyPrefix: remainingBody))
        XCTAssertEqual(try parser.finishAtEOF(), head)
    }

    func testPINNotificationsKeepMutationOrderDuringReentrantShutdown() {
        let observer = ReentrantPINObserver()
        let auth = TransferSessionAuth(pinDidChange: { observer.record($0) })
        observer.attach(to: auth)
        let initialPIN = auth.startSession()

        let completed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = auth.authenticate(pin: initialPIN)
            completed.signal()
        }
        guard completed.wait(timeout: .now() + 5) == .success else {
            return XCTFail("Pairing did not complete during reentrant shutdown")
        }

        let notifications = observer.values()
        guard notifications.count == 3 else {
            return XCTFail("Expected startup, rotation, and shutdown notifications")
        }
        XCTAssertEqual(notifications[0], initialPIN)
        XCTAssertNotNil(notifications[1])
        XCTAssertNil(notifications[2])
        XCTAssertNil(auth.pin)
    }

    func testDefaultAuthClocksUseSystemUptime() {
        let auth = TransferSessionAuth()
        let authWithPINSource = TransferSessionAuth(generatePIN: { "123456" })

        let before = ProcessInfo.processInfo.systemUptime
        let publicClock = auth.now().timeIntervalSinceReferenceDate
        let internalClock = authWithPINSource.now().timeIntervalSinceReferenceDate
        let after = ProcessInfo.processInfo.systemUptime

        XCTAssertTrue((before...after).contains(publicClock))
        XCTAssertTrue((before...after).contains(internalClock))
    }

    func testDisabledTokenIssuanceAndOversizedLockoutLimits() {
        let disabled = TransferSessionAuth(limits: .init(maxActiveTokens: 0))
        let originalPIN = disabled.startSession()
        XCTAssertEqual(disabled.authenticate(pin: originalPIN), .inactive)
        XCTAssertEqual(disabled.pin, originalPIN)

        let auth = TransferSessionAuth(
            limits: .init(maxConsecutiveFailures: 1, baseLockoutSeconds: .greatestFiniteMagnitude),
            now: { Date(timeIntervalSinceReferenceDate: 0) }
        )
        let pin = auth.startSession()
        XCTAssertEqual(auth.authenticate(pin: "invalid", client: "192.0.2.1"), .locked(retryAfterSeconds: Int.max))
        XCTAssertEqual(auth.authenticate(pin: pin, client: "192.0.2.2"), .locked(retryAfterSeconds: Int.max))
    }
}

private final class ReentrantPINObserver: @unchecked Sendable {
    private let lock = NSLock()
    private weak var auth: TransferSessionAuth?
    private var notifications: [String?] = []

    func attach(to auth: TransferSessionAuth) {
        lock.lock()
        self.auth = auth
        lock.unlock()
    }

    func record(_ pin: String?) {
        lock.lock()
        let authToEnd = pin != nil && !notifications.isEmpty ? auth : nil
        lock.unlock()
        authToEnd?.endSession()
        lock.lock()
        notifications.append(pin)
        lock.unlock()
    }

    func values() -> [String?] {
        lock.lock()
        defer { lock.unlock() }
        return notifications
    }
}
