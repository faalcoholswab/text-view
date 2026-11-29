import Foundation
import XCTest
@testable import TransferKit

final class TransferMediumRegressionTests: XCTestCase {
    func testLocalPINReissuePreservesTokensAndClientCooldownAfterSharedExhaustion() throws {
        let clock = RecoveryClock()
        let source = RecoveryPINSequence(["123456", "234567", "123456", "234567", "345678", "456789"])
        let auth = TransferSessionAuth(
            limits: TransferAuthLimits(maxConsecutiveFailures: 3, maxFailuresPerSession: 2),
            now: { clock.now() },
            generatePIN: { source.next() }
        )
        let pairedClient = "192.0.2.1"
        guard case .granted(let existingToken) = auth.authenticate(pin: auth.startSession(), client: pairedClient) else {
            return XCTFail("Expected an existing pairing")
        }
        let retiredPIN = try XCTUnwrap(auth.pin)
        XCTAssertFalse(auth.canReissuePIN)
        XCTAssertNil(auth.reissuePIN())

        let throttledClient = "192.0.2.3"
        let newClient = "192.0.2.4"
        XCTAssertEqual(auth.authenticate(pin: "999999", client: "192.0.2.2"), .rejected(remainingAttempts: 1))
        XCTAssertEqual(auth.authenticate(pin: "999999", client: throttledClient), .exhausted)
        XCTAssertEqual(auth.authenticate(pin: retiredPIN, client: newClient), .exhausted)
        XCTAssertNil(auth.pin)
        XCTAssertTrue(auth.canReissuePIN)

        let freshPIN = try XCTUnwrap(auth.reissuePIN())
        XCTAssertEqual(freshPIN, "345678")
        XCTAssertEqual(auth.pin, freshPIN)
        XCTAssertFalse(auth.canReissuePIN)
        XCTAssertEqual(auth.authenticate(pin: freshPIN, client: throttledClient), .locked(retryAfterSeconds: 30))
        XCTAssertEqual(auth.authenticate(pin: retiredPIN, client: newClient), .locked(retryAfterSeconds: 30))
        clock.advance(by: 30)
        guard case .granted(let newToken) = auth.authenticate(pin: freshPIN, client: newClient) else {
            return XCTFail("Expected the fresh PIN to allow pairing")
        }
        XCTAssertTrue(auth.isValid(token: existingToken, client: pairedClient))
        XCTAssertTrue(auth.isValid(token: newToken, client: newClient))
    }

    func testLocalPINReissueKeepsSharedCooldownAndEscalation() throws {
        let clock = RecoveryClock()
        let source = RecoveryPINSequence(["123456", "234567", "345678"])
        let auth = TransferSessionAuth(now: { clock.now() }, generatePIN: { source.next() })
        auth.startSession()

        let wrongPIN = "999999"
        let firstClient = "192.0.2.1"
        let cooldowns = [5: 30, 10: 60, 15: 120]
        for attempt in 1..<20 {
            let result = auth.authenticate(pin: wrongPIN, client: firstClient)
            if let cooldown = cooldowns[attempt] {
                XCTAssertEqual(result, .locked(retryAfterSeconds: cooldown))
                clock.advance(by: TimeInterval(cooldown))
            } else {
                XCTAssertEqual(result, .rejected(remainingAttempts: 5 - attempt % 5))
            }
        }
        XCTAssertEqual(auth.authenticate(pin: wrongPIN, client: firstClient), .exhausted)

        let freshPIN = try XCTUnwrap(auth.reissuePIN())
        XCTAssertEqual(freshPIN, "234567")
        XCTAssertEqual(auth.pin, freshPIN)
        let newClient = "192.0.2.2"
        XCTAssertEqual(auth.authenticate(pin: wrongPIN, client: newClient), .locked(retryAfterSeconds: 240))
        clock.advance(by: 239)
        XCTAssertEqual(auth.authenticate(pin: freshPIN, client: "192.0.2.3"), .locked(retryAfterSeconds: 1))
        clock.advance(by: 1)

        for remaining in stride(from: 4, through: 1, by: -1) {
            XCTAssertEqual(auth.authenticate(pin: wrongPIN, client: newClient), .rejected(remainingAttempts: remaining))
        }
        XCTAssertEqual(auth.authenticate(pin: wrongPIN, client: newClient), .locked(retryAfterSeconds: 300))
    }

    func testExhaustionBelowConsecutiveThresholdStillDelaysGuessesAfterReissue() throws {
        let clock = RecoveryClock()
        let source = RecoveryPINSequence(["123456", "234567", "345678", "456789"])
        let auth = TransferSessionAuth(
            limits: TransferAuthLimits(maxConsecutiveFailures: 3, maxFailuresPerSession: 3),
            now: { clock.now() },
            generatePIN: { source.next() }
        )
        let firstPIN = auth.startSession()
        XCTAssertEqual(auth.authenticate(pin: "999999", client: "192.0.2.1"), .rejected(remainingAttempts: 2))
        guard case .granted = auth.authenticate(pin: firstPIN, client: "192.0.2.2") else {
            return XCTFail("Expected a pairing that resets the consecutive count")
        }
        XCTAssertEqual(auth.authenticate(pin: "999999", client: "192.0.2.1"), .rejected(remainingAttempts: 1))
        XCTAssertEqual(auth.authenticate(pin: "999999", client: "192.0.2.3"), .exhausted)

        let freshPIN = try XCTUnwrap(auth.reissuePIN())
        XCTAssertEqual(auth.authenticate(pin: freshPIN, client: "192.0.2.4"), .locked(retryAfterSeconds: 30))
        clock.advance(by: 30)
        guard case .granted = auth.authenticate(pin: freshPIN, client: "192.0.2.4") else {
            return XCTFail("Expected the fresh PIN to work after the shared cooldown")
        }
    }

    func testFragmentedRequestHeadScansEachByteOnce() throws {
        let path = "/" + String(repeating: "a", count: 2_048)
        let value = String(repeating: "b", count: 2_048)
        let head = Data("POST \(path) HTTP/1.1\r\nHost: localhost\r\nX-Pad: \(value)\r\nContent-Length: 3\r\n\r\n".utf8)
        var parser = TransferHTTPRequestParser(limits: .init(maxHeaderBytes: head.count))
        for byte in head.dropLast() {
            XCTAssertEqual(try parser.append(Data([byte])), .needMoreData)
        }

        let body = Data([0x0D, 0x0A, 0x00])
        var finalChunk = Data(head.suffix(1))
        finalChunk.append(body)
        guard case .complete(let parsedHead, let prefix) = try parser.append(finalChunk) else {
            return XCTFail("Expected a complete request head")
        }
        XCTAssertEqual(parsedHead.path, path)
        XCTAssertEqual(parsedHead.firstHeaderValue(for: "X-Pad"), value)
        XCTAssertEqual(prefix, body)
        XCTAssertEqual(parser.lineScanByteCount, head.count)
    }
}

private final class RecoveryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_700_000_000)

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        time = time.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class RecoveryPINSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var pins: [String]

    init(_ pins: [String]) {
        self.pins = pins
    }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return pins.removeFirst()
    }
}
