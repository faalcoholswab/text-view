import Foundation
import ReaderCore
import XCTest

private final class ReaderRemoteLowClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0

    var now: TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

final class ReaderRemoteLowRegressionTests: XCTestCase {
    private let hostID = String(repeating: "ab", count: 16)

    func testHostSessionAndAcceptedKeysRedactPINInDiagnostics() throws {
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID), clock: { 0 }, random: { _ in 5826 })
        session.openPairingWindow()
        let keys = session.acceptedKeys
        let pin = try XCTUnwrap(keys.pin)
        XCTAssertEqual(pin, "5826")
        XCTAssertEqual(session.pin, pin)

        let values: [Any] = [session, keys]
        for value in values {
            XCTAssertFalse(String(describing: value).contains(pin))
            XCTAssertFalse(String(reflecting: value).contains(pin))
            var dumped = ""
            dump(value, to: &dumped)
            XCTAssertFalse(dumped.contains(pin))
            XCTAssertFalse(Mirror(reflecting: value).children.contains { String(reflecting: $0.value).contains(pin) })
        }
    }

    func testPairingOnlyListenerCannotRestartPINBackoffAfterWaitExpires() throws {
        let clock = ReaderRemoteLowClock()
        let pairing = ReaderRemotePairing(
            id: String(repeating: "cd", count: 16), name: "Pad", pairedAt: Date(timeIntervalSince1970: 0),
            secret: PairingV2Fixture.exchange.secret
        )
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID, pairings: [pairing]), clock: { clock.now })
        session.openPairingWindow()
        let pin = try XCTUnwrap(session.acceptedKeys.pin)
        guard case let .admitted(first) = session.admit(acceptsPIN: true, source: "192.0.2.1") else {
            return XCTFail("Expected admission on the PIN listener")
        }
        session.handshakeAbandoned(first)
        session.closeConnection(first)
        let wait = try XCTUnwrap(session.retryAfter)
        let listenerAcceptsPIN = session.acceptedKeys.pin != nil
        XCTAssertFalse(listenerAcceptsPIN)

        clock.advance(wait)
        XCTAssertNil(session.retryAfter)
        XCTAssertEqual(session.acceptedKeys.pin, pin)
        let source = "192.0.2.2"
        guard case let .admitted(second) = session.admit(acceptsPIN: listenerAcceptsPIN, source: source) else {
            return XCTFail("Expected admission on the pairing-only listener")
        }
        session.handshakeAbandoned(second)
        session.closeConnection(second)

        XCTAssertEqual(session.transportFailures, 1)
        XCTAssertNil(session.retryAfter)
        XCTAssertEqual(session.acceptedKeys.pin, pin)
        XCTAssertEqual(session.admit(acceptsPIN: listenerAcceptsPIN, source: source), .throttled(retryAfter: 0.5))
    }

    func testClosedPairingWindowRetainsHandshakeBackoffEscalation() {
        let clock = ReaderRemoteLowClock()
        let pairing = ReaderRemotePairing(
            id: String(repeating: "cd", count: 16), name: "Pad", pairedAt: Date(timeIntervalSince1970: 0),
            secret: PairingV2Fixture.exchange.secret
        )
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID, pairings: [pairing]), clock: { clock.now })
        let source = "192.0.2.1"
        XCTAssertNil(session.pairingWindowRemaining)

        for delay in [1.0, 2.0, 4.0] {
            guard case let .admitted(id) = session.admit(acceptsPIN: false, source: source) else {
                return XCTFail("Expected admission after the credential wait")
            }
            session.handshakeRejected(id)
            session.closeConnection(id)
            XCTAssertEqual(session.lockoutRemaining, delay)
            XCTAssertEqual(session.admit(acceptsPIN: false, source: source), .lockedOut(retryAfter: delay))
            clock.advance(delay)
        }

        for delay in [0.5, 1.0, 2.0] {
            guard case let .admitted(id) = session.admit(acceptsPIN: false, source: source) else {
                return XCTFail("Expected admission after the transport wait")
            }
            session.handshakeAbandoned(id)
            session.closeConnection(id)
            XCTAssertEqual(session.retryAfter, delay)
            XCTAssertEqual(session.admit(acceptsPIN: false, source: source), .throttled(retryAfter: delay))
            clock.advance(delay)
        }
    }
}
