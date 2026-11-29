import Foundation
import ReaderCore
import XCTest

private final class RemoteAdmissionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0

    var now: TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

final class ReaderRemoteMediumRegressionTests: XCTestCase {
    private let pairing = ReaderRemotePairing(
        id: String(repeating: "ab", count: 16), name: "Pad", pairedAt: Date(timeIntervalSince1970: 0),
        secret: PairingV2Fixture.exchange.secret
    )

    func testPINBackoffStillAdmitsPairedResume() throws {
        let rejectedSource = "192.0.2.1"
        let stalledSource = "192.0.2.2"
        let pairedSource = "192.0.2.3"
        let credentialWait = ReaderRemoteHostSession.baseBackoff
        let transportWait = ReaderRemoteHostSession.baseTransportBackoff
        var session = makeSession()
        session.openPairingWindow()
        XCTAssertNotNil(session.acceptedKeys.pin)

        let rejected = try admit(&session, source: rejectedSource)
        session.handshakeRejected(rejected)
        session.closeConnection(rejected)
        XCTAssertEqual(session.consecutiveFailures, 1)
        XCTAssertEqual(session.lockoutRemaining, credentialWait)
        XCTAssertEqual(session.admit(), .lockedOut(retryAfter: credentialWait))
        XCTAssertEqual(session.admit(acceptsPIN: false, source: rejectedSource), .lockedOut(retryAfter: credentialWait))
        XCTAssertNil(session.acceptedKeys.pin)
        XCTAssertEqual(session.acceptedKeys.pairings, [pairing])

        let stalled = try admit(&session, source: stalledSource)
        session.handshakeAbandoned(stalled)
        session.closeConnection(stalled)
        XCTAssertEqual(session.admit(acceptsPIN: false, source: stalledSource), .throttled(retryAfter: transportWait))

        let resumed = try resume(&session, source: pairedSource)
        XCTAssertEqual(session.pairingID(of: resumed), pairing.id)
        XCTAssertEqual(session.lockoutRemaining, credentialWait)
        XCTAssertEqual(session.transportFailures, 0)
        XCTAssertNil(session.acceptedKeys.pin)
        session.closeConnection(resumed)

        session.closePairingWindow()
        session.resetLockout()
        let perSourceLimit = ReaderRemoteHostSession.maxHandshakesPerWindow / 2
        let window = ReaderRemoteHostSession.handshakeWindow
        for _ in 0..<perSourceLimit {
            let id = try resume(&session, source: rejectedSource)
            session.closeConnection(id)
        }
        XCTAssertEqual(session.admit(acceptsPIN: false, source: rejectedSource), .throttled(retryAfter: window))
        for _ in perSourceLimit..<ReaderRemoteHostSession.maxHandshakesPerWindow {
            let id = try resume(&session, source: pairedSource)
            session.closeConnection(id)
        }
        XCTAssertEqual(session.admit(acceptsPIN: false, source: stalledSource), .throttled(retryAfter: window))
    }

    func testReceiveStopsAtInvalidHelloAndBoundsCommandWork() throws {
        var session = makeSession()
        let command = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        let id = try admit(&session)
        XCTAssertTrue(session.handshakeSucceeded(id))
        let oversizedHeader = Data([0, 0, 0x10, 1])
        let invalid = session.receive(command + oversizedHeader, from: id, perform: { _ in
            XCTFail("Dispatched a command before resume")
            return .unavailable
        }, status: { .idle })
        XCTAssertEqual(invalid, .init(replies: [.error(.malformedMessage)], closesConnection: true))
        session.closeConnection(id)

        let resumed = try resume(&session)
        let frameLimit = 64
        var batch = Data()
        for _ in 0...frameLimit { batch.append(command) }
        XCTAssertLessThan(batch.count, 8 * 1024)
        var dispatched = 0
        let limited = session.receive(batch, from: resumed, perform: { _ in
            dispatched += 1
            return .performed
        }, status: { .idle })
        XCTAssertEqual(dispatched, frameLimit)
        XCTAssertEqual(limited.replies.count, frameLimit + 1)
        XCTAssertEqual(limited.replies.last, .error(.frameTooLarge))
        XCTAssertTrue(limited.closesConnection)
        session.closeConnection(resumed)

        let next = try resume(&session)
        while batch.count <= 8 * 1024 { batch.append(command) }
        let oversized = session.receive(batch, from: next, perform: { _ in
            XCTFail("Dispatched a command from an oversized receive")
            return .unavailable
        }, status: { .idle })
        XCTAssertEqual(oversized, .init(replies: [.error(.frameTooLarge)], closesConnection: true))
    }

    func testPairingOnlyAbortDoesNotExtendPINTransportCooldown() throws {
        let clock = RemoteAdmissionClock()
        var session = makeSession(clock: { clock.now })
        session.openPairingWindow()
        let pin = try XCTUnwrap(session.acceptedKeys.pin)
        let first = try admit(&session, source: "192.0.2.1")
        session.handshakeAbandoned(first)
        session.closeConnection(first)
        XCTAssertEqual(session.retryAfter, 0.5)

        clock.advance(0.25)
        let secondSource = "192.0.2.2"
        let second = try admit(&session, source: secondSource)
        session.handshakeAbandoned(second)
        session.closeConnection(second)
        XCTAssertEqual(session.transportFailures, 1)
        XCTAssertEqual(session.retryAfter, 0.25)
        XCTAssertNil(session.acceptedKeys.pin)
        XCTAssertEqual(session.admit(acceptsPIN: false, source: secondSource), .throttled(retryAfter: 0.5))

        let rejectedSource = "192.0.2.3"
        let rejected = try admit(&session, source: rejectedSource)
        session.handshakeRejected(rejected)
        session.closeConnection(rejected)
        XCTAssertNil(session.lockoutRemaining)
        XCTAssertEqual(session.admit(acceptsPIN: false, source: rejectedSource), .lockedOut(retryAfter: 1))

        clock.advance(0.25)
        XCTAssertNil(session.retryAfter)
        XCTAssertEqual(session.acceptedKeys.pin, pin)
    }

    func testPairingOnlyTransportBackoffEscalatesAndResetsPerAddress() throws {
        let clock = RemoteAdmissionClock()
        var session = makeSession(clock: { clock.now })
        session.openPairingWindow()
        let rejectedSource = "192.0.2.1"
        let stalledSource = "192.0.2.2"

        func rejectCredential() throws {
            let id = try admit(&session, source: rejectedSource)
            session.handshakeRejected(id)
            session.closeConnection(id)
        }

        func abandonExpectingDelay(_ delay: TimeInterval) throws {
            let sharedWait = try XCTUnwrap(session.lockoutRemaining)
            let id = try admit(&session, source: stalledSource)
            session.handshakeAbandoned(id)
            session.closeConnection(id)
            XCTAssertEqual(session.admit(acceptsPIN: false, source: stalledSource), .throttled(retryAfter: delay))
            XCTAssertEqual(session.retryAfter, sharedWait)
            XCTAssertEqual(session.transportFailures, 0)
        }

        for failures in 1...5 {
            try rejectCredential()
            clock.advance(ReaderRemoteHostSession.backoff(afterFailures: failures))
        }
        try rejectCredential()

        try abandonExpectingDelay(0.5)
        let otherResume = try resume(&session, source: "192.0.2.3")
        session.closeConnection(otherResume)
        clock.advance(0.5)
        for delay in [1.0, 2.0, 4.0, 8.0, 8.0] {
            try abandonExpectingDelay(delay)
            clock.advance(delay)
        }

        let sameResume = try resume(&session, source: stalledSource)
        session.closeConnection(sameResume)
        try abandonExpectingDelay(0.5)
        clock.advance(0.5)
        try abandonExpectingDelay(1)

        session.resetLockout()
        try rejectCredential()
        try abandonExpectingDelay(0.5)
    }

    private func makeSession(clock: @escaping @Sendable () -> TimeInterval = { 0 }) -> ReaderRemoteHostSession {
        ReaderRemoteHostSession(
            pairings: .init(hostID: String(repeating: "cd", count: 16), pairings: [pairing]), clock: clock
        )
    }

    private func admit(_ session: inout ReaderRemoteHostSession, source: String? = nil) throws -> Int {
        let acceptsPIN = session.acceptedKeys.pin != nil
        let admission = session.admit(acceptsPIN: acceptsPIN, source: source)
        guard case let .admitted(id) = admission else {
            XCTFail("Expected admission, got \(admission)")
            throw CancellationError()
        }
        return id
    }

    private func resume(_ session: inout ReaderRemoteHostSession, source: String? = nil) throws -> Int {
        let id = try admit(&session, source: source)
        XCTAssertTrue(session.handshakeSucceeded(id))
        let message = ReaderRemoteClientMessage.resume(pairingID: pairing.id, proof: pairing.secret)
        let response = session.receive(
            try ReaderRemoteFraming.frame(message), from: id, verifyProof: ==, perform: { _ in .unavailable }, status: { .idle }
        )
        XCTAssertEqual(response, .init(replies: [.status(.idle)]))
        return id
    }
}
