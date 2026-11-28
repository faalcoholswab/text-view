import Foundation
import ReaderCore
import XCTest

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000

    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// Returns the queued values in order, then repeats the last one.
private final class TestRandom: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int]

    init(_ values: [Int]) { self.values = values }

    func next(_ upperBound: Int) -> Int {
        lock.withLock {
            let value = values.count > 1 ? values.removeFirst() : values[0]
            return value % upperBound
        }
    }
}

/// Distinct, predictable bytes: each call continues counting where the last one stopped.
/// `failing` makes every call return too few bytes, like a failed secure random source.
final class TestBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt8 = 1
    var failing = false

    func bytes(_ count: Int) -> Data {
        lock.withLock {
            guard !failing else { return Data() }
            defer { next &+= 1 }
            return Data((0..<count).map { next &+ UInt8($0) })
        }
    }
}

let testHostID = String(repeating: "0f", count: 16)
let knownPairingID = String(repeating: "ab", count: 16)
let knownSecret = ReaderRemotePairingSecret(bytes: Data(repeating: 7, count: 32))!
let testPINProof = ReaderRemotePairingSecret(bytes: Data(repeating: 9, count: 32))!
let knownPairing = ReaderRemotePairing(
    id: knownPairingID, name: "Remote", pairedAt: Date(timeIntervalSince1970: 0), secret: knownSecret
)

final class ReaderRemoteProtocolTests: XCTestCase {
    private let readerStatus = ReaderRemoteStatus(hasActiveReader: true, title: "책", progress: 0.5)

    private func makeSession(
        pins: [Int] = [1234, 5678, 9012], maxConnections: Int = 8, bytes: TestBytes = TestBytes()
    ) -> (ReaderRemoteHostSession, TestClock) {
        let clock = TestClock()
        let random = TestRandom(pins)
        let session = ReaderRemoteHostSession(
            maxConnections: maxConnections,
            pairings: ReaderRemoteHostPairings(hostID: testHostID, pairings: [knownPairing]),
            clock: { clock.now }, date: { Date(timeIntervalSince1970: 100) },
            random: { random.next($0) }, randomBytes: { bytes.bytes($0) }
        )
        return (session, clock)
    }

    private func admit(_ session: inout ReaderRemoteHostSession) throws -> Int {
        guard case let .admitted(id) = session.admit() else {
            XCTFail("not admitted")
            throw CancellationError()
        }
        return id
    }

    /// An admitted connection whose TLS handshake and `resume` hello completed with the known pairing.
    private func authenticated(_ session: inout ReaderRemoteHostSession) throws -> Int {
        let id = try admit(&session)
        XCTAssertTrue(session.handshakeSucceeded(id))
        let response = try send(.resume(pairingID: knownPairingID, proof: knownSecret), to: &session, from: id)
        XCTAssertEqual(response, .init(replies: [.status(readerStatus)]))
        return id
    }

    /// A connection whose key TLS rejected (a wrong PIN), then closed. Returns whether the PIN changed.
    @discardableResult
    private func failHandshake(_ session: inout ReaderRemoteHostSession) throws -> Bool {
        let id = try admit(&session)
        let rotated = session.handshakeRejected(id)
        session.closeConnection(id)
        return rotated
    }

    /// A handshake that ended without a verdict on the PIN (network failure, timeout), then closed.
    private func abandonHandshake(_ session: inout ReaderRemoteHostSession) throws {
        let id = try admit(&session)
        session.handshakeAbandoned(id)
        session.closeConnection(id)
    }

    private func enrollment(
        _ name: String, proof: ReaderRemotePairingSecret = testPINProof
    ) -> ReaderRemoteClientMessage {
        .pairV2(name: name, publicKey: PairingV2Fixture.clientKey, proof: proof)
    }

    private func send(
        _ message: ReaderRemoteClientMessage, to session: inout ReaderRemoteHostSession, from id: Int,
        status: ReaderRemoteStatus? = nil, performed: ((ReaderRemoteCommand) -> Void)? = nil
    ) throws -> ReaderRemoteHostSession.Response {
        let data = try ReaderRemoteFraming.frame(message)
        let current = status ?? readerStatus
        let expectedPIN = session.pin
        return session.receive(
            data, from: id, verifyProof: ==,
            verifyPINProof: { pin, proof in pin == expectedPIN && proof == testPINProof },
            derivePairing: { _, _, key in
                key == PairingV2Fixture.clientKey ? PairingV2Fixture.exchange : nil
            },
            persistPairings: { _ in true },
            perform: { command in
                performed?(command)
                return .performed
            },
            status: { current }
        )
    }

    // MARK: Framing

    func testFrameRoundTripsEveryClientMessage() throws {
        let messages: [ReaderRemoteClientMessage] = [
            .pair(name: "iPhone", proof: testPINProof), .resume(pairingID: knownPairingID, proof: knownSecret), .requestStatus,
            enrollment("iPhone"),
            .confirmPairing(proof: PairingV2Fixture.exchange.clientConfirmation),
        ] + ReaderRemoteCommand.allCases.map { .command($0) }
        var decoder = ReaderRemoteFrameDecoder()
        var stream = Data()
        for message in messages { stream.append(try ReaderRemoteFraming.frame(message)) }
        let payloads = try decoder.append(stream)
        XCTAssertEqual(try payloads.map { try ReaderRemoteFraming.decode(ReaderRemoteClientMessage.self, from: $0) }, messages)
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    func testDecoderWaitsForSplitFrames() throws {
        let frame = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        var decoder = ReaderRemoteFrameDecoder()
        XCTAssertEqual(try decoder.append(frame.prefix(2)), [])
        XCTAssertEqual(try decoder.append(frame.dropFirst(2).prefix(5)), [])
        let payloads = try decoder.append(frame.dropFirst(7))
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(try ReaderRemoteFraming.decode(ReaderRemoteClientMessage.self, from: payloads[0]), .command(.nextPage))
    }

    func testOversizedAndEmptyFramesAreRejectedAndPoisonTheStream() throws {
        var decoder = ReaderRemoteFrameDecoder()
        let tooLarge = ReaderRemoteProtocol.maxPayloadLength + 1
        let header = Data([UInt8(tooLarge >> 24 & 0xFF), UInt8(tooLarge >> 16 & 0xFF), UInt8(tooLarge >> 8 & 0xFF), UInt8(tooLarge & 0xFF)])
        XCTAssertThrowsError(try decoder.append(header)) { error in
            XCTAssertEqual(error as? ReaderRemoteFrameError, .tooLarge(tooLarge))
        }
        let valid = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.requestStatus)
        XCTAssertThrowsError(try decoder.append(valid))
        XCTAssertEqual(decoder.bufferedByteCount, 0)

        var empty = ReaderRemoteFrameDecoder()
        XCTAssertThrowsError(try empty.append(Data([0, 0, 0, 0]))) { error in
            XCTAssertEqual(error as? ReaderRemoteFrameError, .empty)
        }
    }

    func testOversizedMessageCannotBeFramed() {
        let name = String(repeating: "가", count: ReaderRemoteProtocol.maxPayloadLength)
        XCTAssertThrowsError(try ReaderRemoteFraming.frame(enrollment(name)))
    }

    func testStatusCapsLongTitlesSoRepliesAlwaysFitInAFrame() throws {
        let title = String(repeating: "가", count: ReaderRemoteProtocol.maxPayloadLength)
        let status = ReaderRemoteStatus(hasActiveReader: true, title: title, progress: 0.5)
        XCTAssertEqual(status.title?.count, ReaderRemoteStatus.maxTitleLength)
        let frame = try ReaderRemoteFraming.frame(ReaderRemoteHostMessage.status(status))
        XCTAssertLessThanOrEqual(frame.count - ReaderRemoteProtocol.headerLength, ReaderRemoteProtocol.maxPayloadLength)
    }

    func testMalformedPayloadsDoNotDecode() {
        // Includes the PIN message of the plaintext draft, which no longer exists.
        let payloads = [
            "{}", "not json", #"{"type":"command","command":"launchMissiles"}"#, #"{"type":"authenticate","pin":"1234"}"#,
            // A pairing key or PIN proof must be exactly 32 bytes.
            #"{"type":"resume","pairing":"\#(knownPairingID)","proof":"AAEC"}"#,
            #"{"type":"pair"}"#, #"{"type":"pair","name":"iPad"}"#, #"{"type":"pair","name":"iPad","proof":"AAEC"}"#,
            #"{"type":"pairV2","name":"iPad"}"#,
            #"{"type":"confirmPairing"}"#,
        ]
        for json in payloads {
            XCTAssertThrowsError(try ReaderRemoteFraming.decode(ReaderRemoteClientMessage.self, from: Data(json.utf8))) { error in
                XCTAssertEqual(error as? ReaderRemoteFrameError, .malformed)
            }
        }
    }

    func testHostMessagesRoundTrip() throws {
        let messages: [ReaderRemoteHostMessage] = [
            .ack(command: .toggleTTS, outcome: .unavailable, status: readerStatus),
            .status(.idle), .error(.malformedMessage), .error(.frameTooLarge),
            .error(.pairingUnavailable), .error(.pairingRejected),
            .paired(PairingV2Fixture.grant(hostID: testHostID, pairingID: knownPairingID)),
            .pairingConfirmed(proof: PairingV2Fixture.exchange.hostConfirmation),
            .error(.unsupportedPairingVersion),
        ]
        for message in messages {
            let frame = try ReaderRemoteFraming.frame(message)
            var decoder = ReaderRemoteFrameDecoder()
            let payload = try XCTUnwrap(try decoder.append(frame).first)
            XCTAssertEqual(try ReaderRemoteFraming.decode(ReaderRemoteHostMessage.self, from: payload), message)
        }
    }

    // MARK: Session

    func testPINIsFourDigitsWithLeadingZeros() {
        var (session, _) = makeSession(pins: [7])
        XCTAssertEqual(session.pin, "")
        session.openPairingWindow()
        XCTAssertEqual(session.pin, "0007")
    }

    func testCommandsNeedACompletedHandshakeAndHello() throws {
        var (session, _) = makeSession()
        let id = try admit(&session)
        XCTAssertEqual(session.state(of: id), .handshaking)
        var performed: [ReaderRemoteCommand] = []
        let early = try send(.command(.nextPage), to: &session, from: id) { performed.append($0) }
        XCTAssertEqual(early, .init(replies: [], closesConnection: true))

        XCTAssertTrue(session.handshakeSucceeded(id))
        XCTAssertEqual(session.state(of: id), .awaitingHello)
        // Without the hello naming its key, a TLS peer gets nothing done.
        let beforeHello = try send(.command(.nextPage), to: &session, from: id) { performed.append($0) }
        XCTAssertEqual(beforeHello, .init(replies: [.error(.malformedMessage)], closesConnection: true))
        XCTAssertEqual(session.state(of: id), .closing)
        XCTAssertEqual(performed, [])
        session.closeConnection(id)

        let paired = try authenticated(&session)
        XCTAssertEqual(session.state(of: paired), .authenticated)
        XCTAssertEqual(session.pairingID(of: paired), knownPairingID)
        let response = try send(.command(.nextPage), to: &session, from: paired) { performed.append($0) }
        XCTAssertEqual(response.replies, [.ack(command: .nextPage, outcome: .performed, status: readerStatus)])
        XCTAssertEqual(performed, [.nextPage])
        // A second hello on an authenticated connection is a protocol error.
        let again = try send(.resume(pairingID: knownPairingID, proof: knownSecret), to: &session, from: paired)
        XCTAssertEqual(again, .init(replies: [.error(.malformedMessage)], closesConnection: true))
    }

    // MARK: Pairing

    func testPINKeyIsAcceptedOnlyWhileThePairingWindowIsOpen() {
        var (session, clock) = makeSession()
        XCTAssertNil(session.acceptedKeys.pin)
        XCTAssertEqual(session.acceptedKeys.pairings, [knownPairing])
        session.openPairingWindow()
        XCTAssertEqual(session.acceptedKeys.pin, "1234")
        XCTAssertEqual(session.pairingWindowRemaining, ReaderRemoteHostSession.pairingWindowDuration)
        clock.advance(ReaderRemoteHostSession.pairingWindowDuration)
        XCTAssertNil(session.pairingWindowRemaining)
        XCTAssertNil(session.acceptedKeys.pin)
        XCTAssertEqual(session.closePairingWindow(), [])
        XCTAssertNil(session.acceptedKeys.pin)
    }

    func testPairingIssuesAFreshKeyAndClosesTheWindow() throws {
        var (session, _) = makeSession()
        session.openPairingWindow()
        let id = try admit(&session)
        XCTAssertTrue(session.handshakeSucceeded(id))
        let keys = PairingV2Fixture.exchange
        XCTAssertEqual(session.pin, "1234")
        let offer = try send(enrollment("  Kim's\u{0007} iPhone\n"), to: &session, from: id)
        guard case let .paired(grant) = try XCTUnwrap(offer.replies.first) else {
            return XCTFail("Expected public grant")
        }
        let issued = grant.pairingID
        XCTAssertTrue(ReaderRemotePairing.isValidID(issued))
        XCTAssertEqual(offer, .init(replies: [
            .paired(PairingV2Fixture.grant(hostID: testHostID, pairingID: issued))
        ]))
        XCTAssertNil(session.pairings.pairing(id: issued))

        let confirm = try ReaderRemoteFraming.frame(
            ReaderRemoteClientMessage.confirmPairing(proof: keys.clientConfirmation)
        )
        let command = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        let response = session.receive(confirm + command, from: id, perform: { _ in
            XCTFail("Command dispatched on PIN channel")
            return .unavailable
        }, status: {
            XCTFail("Status read on PIN channel")
            return .idle
        })
        XCTAssertEqual(response, .init(
            replies: [.pairingConfirmed(proof: keys.hostConfirmation)],
            closesConnection: true, issuedPairingID: issued
        ))
        XCTAssertNotEqual(keys.secret, knownSecret)

        // Provisional until the remote's first verified resume: accepted for TLS, not yet paired.
        XCTAssertNil(session.pairings.pairing(id: issued))
        let pairing = try XCTUnwrap(session.acceptedKeys.pairings.first { $0.id == issued })
        XCTAssertEqual(pairing.name, "Kim's iPhone")
        XCTAssertEqual(pairing.pairedAt, Date(timeIntervalSince1970: 100))
        XCTAssertNil(session.pairingID(of: id))
        XCTAssertEqual(session.state(of: id), .closing)
        let refused = try send(.requestStatus, to: &session, from: id)
        XCTAssertEqual(refused, .init(replies: [], closesConnection: true))
        // One PIN entry pairs one remote, and the new key is accepted from now on.
        XCTAssertNil(session.pairingWindowRemaining)
        XCTAssertNil(session.acceptedKeys.pin)
        XCTAssertEqual(session.acceptedKeys.pairings.map(\.id), [knownPairingID, issued])

        // The remote's next connection resumes with the issued key.
        session.closeConnection(id)
        let next = try admit(&session)
        session.handshakeSucceeded(next)
        let resumed = try send(.resume(pairingID: issued, proof: keys.secret), to: &session, from: next)
        XCTAssertEqual(resumed.replies, [.status(readerStatus)])
        XCTAssertEqual(session.pairingID(of: next), issued)
        XCTAssertEqual(session.pairings.pairing(id: issued), pairing)
    }

    func testPairingIsRefusedOutsideTheWindowOrWhenItCannotIssue() throws {
        let bytes = TestBytes()
        var (session, clock) = makeSession(bytes: bytes)
        var id = try admit(&session)
        session.handshakeSucceeded(id)
        var response = try send(enrollment("x"), to: &session, from: id)
        XCTAssertEqual(response, .init(replies: [.error(.pairingUnavailable)], closesConnection: true))
        XCTAssertEqual(session.consecutiveFailures, 0)
        session.closeConnection(id)

        // An expired window is refused even before the host has closed it.
        session.openPairingWindow()
        clock.advance(ReaderRemoteHostSession.pairingWindowDuration + 1)
        id = try admit(&session)
        session.handshakeSucceeded(id)
        response = try send(enrollment("x"), to: &session, from: id)
        XCTAssertEqual(response.replies, [.error(.pairingUnavailable)])
        session.closeConnection(id)

        // A failed random source issues nothing.
        bytes.failing = true
        session.openPairingWindow()
        id = try admit(&session)
        session.handshakeSucceeded(id)
        response = try send(enrollment("x"), to: &session, from: id)
        XCTAssertEqual(response.replies, [.error(.pairingUnavailable)])
        XCTAssertNil(response.issuedPairingID)
        XCTAssertEqual(session.pairings.pairings, [knownPairing])
    }

    func testPairedDeviceCannotHijackOpenPairingWindowWithoutPINProof() throws {
        var (session, _) = makeSession()
        session.openPairingWindow()
        let attacker = try admit(&session)
        XCTAssertTrue(session.handshakeSucceeded(attacker))
        // Holds a valid pairing secret (so TLS could succeed), not the 4-digit PIN.
        let response = try send(enrollment("Shadow", proof: knownSecret), to: &session, from: attacker)
        XCTAssertEqual(response, .init(replies: [.error(.pairingRejected)], closesConnection: true))
        XCTAssertNil(response.issuedPairingID)
        XCTAssertEqual(session.pairings.pairings, [knownPairing])
        XCTAssertEqual(session.consecutiveFailures, 1)
        XCTAssertNotNil(session.pairingWindowRemaining)
    }

    func testWrongPairingKeyInHelloIsACredentialFailure() throws {
        var (session, clock) = makeSession(pins: [1234, 5678])
        session.openPairingWindow()
        let wrong = try XCTUnwrap(ReaderRemotePairingSecret(bytes: Data(repeating: 8, count: 32)))
        for attempt in 1...5 {
            let id = try admit(&session)
            session.handshakeSucceeded(id)
            let response = try send(.resume(pairingID: knownPairingID, proof: wrong), to: &session, from: id)
            XCTAssertEqual(response, .init(replies: [.error(.pairingRejected)], closesConnection: true), "attempt \(attempt)")
            XCTAssertNil(session.pairingID(of: id))
            session.closeConnection(id)
            XCTAssertEqual(session.consecutiveFailures, attempt)
            clock.advance(try XCTUnwrap(session.lockoutRemaining))
        }
        XCTAssertEqual(session.pin, "5678")
        // An unknown pairing ID fails the same way.
        let id = try admit(&session)
        session.handshakeSucceeded(id)
        let unknown = try send(.resume(pairingID: String(repeating: "cd", count: 16), proof: knownSecret), to: &session, from: id)
        XCTAssertEqual(unknown.replies, [.error(.pairingRejected)])
        XCTAssertEqual(session.consecutiveFailures, 6)
        // The pairings themselves stay.
        XCTAssertEqual(session.pairings.pairings, [knownPairing])
    }

    func testRevokingClosesThatRemoteAndRetiresHandshakes() throws {
        var (session, _) = makeSession()
        session.openPairingWindow()
        let enrollment = try admit(&session)
        session.handshakeSucceeded(enrollment)
        let offer = try send(self.enrollment("Other"), to: &session, from: enrollment)
        XCTAssertNil(offer.issuedPairingID)
        let confirmed = try send(
            .confirmPairing(proof: PairingV2Fixture.exchange.clientConfirmation),
            to: &session, from: enrollment
        )
        let issued = try XCTUnwrap(confirmed.issuedPairingID)
        let newKey = try XCTUnwrap(session.acceptedKeys.pairings.first { $0.id == issued }).secret
        session.closeConnection(enrollment)
        let newcomer = try admit(&session)
        session.handshakeSucceeded(newcomer)
        _ = try send(.resume(pairingID: issued, proof: newKey), to: &session, from: newcomer)
        let known = try authenticated(&session)
        session.openPairingWindow()
        let pending = try admit(&session)

        XCTAssertEqual(session.revokePairing(knownPairingID), [known, pending].sorted())
        XCTAssertEqual(session.pin, "")
        XCTAssertEqual(session.state(of: known), .closing)
        XCTAssertEqual(session.state(of: pending), .closing)
        XCTAssertEqual(session.state(of: newcomer), .authenticated)
        XCTAssertNil(session.pairings.pairing(id: knownPairingID))
        XCTAssertFalse(session.handshakeSucceeded(pending))
        XCTAssertEqual(session.revokePairing(knownPairingID), [])
        // The revoked remote cannot come back with its old key.
        for id in [known, pending] { session.closeConnection(id) }
        let retry = try admit(&session)
        session.handshakeSucceeded(retry)
        let refused = try send(.resume(pairingID: knownPairingID, proof: knownSecret), to: &session, from: retry)
        XCTAssertEqual(refused.replies, [.error(.pairingRejected)])
        session.closeConnection(retry)
        // A new PIN does not unpair anyone.
        session.openPairingWindow()
        XCTAssertNotNil(session.pairings.pairing(id: issued))
        XCTAssertEqual(session.state(of: newcomer), .authenticated)

        XCTAssertEqual(session.revokeAllPairings(), [newcomer])
        XCTAssertTrue(session.pairings.pairings.isEmpty)
        XCTAssertTrue(session.acceptedKeys.isEmpty)
    }

    func testClosingThePairingWindowRetiresARunningPairingHandshake() throws {
        var (session, _) = makeSession()
        session.openPairingWindow()
        let id = try admit(&session)
        XCTAssertEqual(session.closePairingWindow(), [id])
        XCTAssertFalse(session.handshakeSucceeded(id))
        let response = try send(enrollment("late"), to: &session, from: id)
        XCTAssertEqual(response, .init(replies: [], closesConnection: true))
        XCTAssertEqual(session.pairings.pairings, [knownPairing])
    }

    func testHostPairingsLimitAndLookup() throws {
        let bytes = TestBytes()
        var pairings = ReaderRemoteHostPairings(hostID: testHostID)
        for index in 0..<ReaderRemoteHostPairings.maxPairings {
            XCTAssertNotNil(pairings.issue(name: "\(index)", at: Date(), randomBytes: bytes.bytes))
        }
        XCTAssertNil(pairings.issue(name: "one more", at: Date(), randomBytes: bytes.bytes))
        let first = pairings.pairings[0]
        XCTAssertTrue(pairings.verify(id: first.id, secret: first.secret))
        XCTAssertFalse(pairings.verify(id: first.id, secret: knownSecret))
        XCTAssertFalse(pairings.verify(id: knownPairingID, secret: knownSecret))
        XCTAssertEqual(pairings.devices.first?.id, first.id)
        XCTAssertEqual(pairings.devices.first?.name, "0")
        XCTAssertTrue(pairings.revoke(first.id))
        XCTAssertFalse(pairings.revoke(first.id))
        XCTAssertNotNil(pairings.issue(name: "after revoke", at: Date(), randomBytes: bytes.bytes))

        let made = try XCTUnwrap(ReaderRemoteHostPairings.make(randomBytes: bytes.bytes))
        XCTAssertTrue(ReaderRemotePairing.isValidID(made.hostID))
        XCTAssertNil(ReaderRemoteHostPairings.make(randomBytes: { _ in Data() }))
    }

    func testPairingsRoundTripThroughStorage() throws {
        let host = ReaderRemoteHostPairings(hostID: testHostID, pairings: [knownPairing])
        let data = try JSONEncoder().encode(host)
        XCTAssertEqual(try JSONDecoder().decode(ReaderRemoteHostPairings.self, from: data), host)

        var controller = ReaderRemoteControllerPairings()
        controller.accept(
            PairingV2Fixture.grant(hostID: testHostID, pairingID: knownPairingID),
            secret: knownSecret, hostName: "iPad", at: Date(timeIntervalSince1970: 5)
        )
        let stored = try JSONEncoder().encode(controller)
        XCTAssertEqual(try JSONDecoder().decode(ReaderRemoteControllerPairings.self, from: stored), controller)

        let badHost = #"{"hostID":"nope","pairings":[]}"#
        XCTAssertThrowsError(try JSONDecoder().decode(ReaderRemoteHostPairings.self, from: Data(badHost.utf8)))
    }

    func testControllerDropsOnlyTheRejectedPairing() throws {
        var pairings = ReaderRemoteControllerPairings()
        let grant = PairingV2Fixture.grant(hostID: testHostID, pairingID: knownPairingID)
        let stored = try XCTUnwrap(pairings.accept(grant, secret: knownSecret, hostName: "iPad", at: Date(timeIntervalSince1970: 1)))
        XCTAssertEqual(pairings.pairing(forHost: testHostID), stored)
        XCTAssertNil(pairings.accept(
            PairingV2Fixture.grant(hostID: "bad", pairingID: knownPairingID), secret: knownSecret, hostName: "x", at: Date()
        ))

        // Re-pairing replaces the stored key; a late rejection of the old one keeps the new one.
        let newID = String(repeating: "cd", count: 16)
        pairings.accept(
            PairingV2Fixture.grant(hostID: testHostID, pairingID: newID),
            secret: knownSecret, hostName: "iPad", at: Date(timeIntervalSince1970: 2)
        )
        XCTAssertFalse(pairings.discardRejected(pairingID: knownPairingID, host: testHostID))
        XCTAssertEqual(pairings.pairing(forHost: testHostID)?.id, newID)
        XCTAssertTrue(pairings.discardRejected(pairingID: newID, host: testHostID))
        XCTAssertNil(pairings.pairing(forHost: testHostID))
    }

    func testControllerKeepsAtMostItsLimitDroppingTheOldest() throws {
        let bytes = TestBytes()
        var pairings = ReaderRemoteControllerPairings()
        var hosts: [String] = []
        for index in 0...ReaderRemoteControllerPairings.maxPairings {
            let host = try XCTUnwrap(ReaderRemotePairing.makeID(randomBytes: bytes.bytes))
            let pairing = try XCTUnwrap(ReaderRemotePairing.makeID(randomBytes: bytes.bytes))
            hosts.append(host)
            pairings.accept(
                PairingV2Fixture.grant(hostID: host, pairingID: pairing),
                secret: knownSecret, hostName: "\(index)", at: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        XCTAssertEqual(pairings.byHost.count, ReaderRemoteControllerPairings.maxPairings)
        XCTAssertNil(pairings.pairing(forHost: hosts[0]))
        XCTAssertNotNil(pairings.pairing(forHost: hosts[hosts.count - 1]))
    }

    func testSecretsNeverAppearInDescriptionsOrStatus() throws {
        let secret = try XCTUnwrap(ReaderRemotePairingSecret(bytes: Data((0..<32).map { UInt8($0 + 0x41) })))
        let pairing = ReaderRemotePairing(id: knownPairingID, name: "Remote", pairedAt: Date(), secret: secret)
        let grant = PairingV2Fixture.grant(hostID: testHostID, pairingID: knownPairingID)
        let host = ReaderRemoteHostPairings(hostID: testHostID, pairings: [pairing])
        var dumped = ""
        dump(pairing, to: &dumped)
        dump(host, to: &dumped)
        dump(ReaderRemoteHostMessage.paired(grant), to: &dumped)
        let texts = [
            String(describing: secret), String(reflecting: secret), "\(pairing)", String(reflecting: pairing),
            "\(grant)", "\(ReaderRemoteHostMessage.paired(grant))",
            "\(ReaderRemoteClientMessage.resume(pairingID: knownPairingID, proof: secret))",
            "\(host.devices)", dumped,
        ]
        let raw = String(decoding: secret.bytes, as: UTF8.self)
        let base64 = secret.bytes.base64EncodedString()
        for text in texts {
            XCTAssertFalse(text.contains(raw), text)
            XCTAssertFalse(text.contains(base64), text)
            XCTAssertFalse(text.contains("65, 66, 67"), text)
        }

        // A resumed connection's status says nothing about pairings.
        var (session, _) = makeSession()
        let id = try authenticated(&session)
        let response = try send(.requestStatus, to: &session, from: id)
        let frame = try ReaderRemoteFraming.frame(try XCTUnwrap(response.replies.first))
        let json = String(decoding: frame, as: UTF8.self)
        XCTAssertFalse(json.contains(knownSecret.bytes.base64EncodedString()))
        XCTAssertFalse(json.contains(knownPairingID))
    }

    func testConstantTimeCompare() {
        let a = Data([1, 2, 3, 4])
        XCTAssertTrue(ReaderRemotePairing.constantTimeEquals(a, Data([1, 2, 3, 4])))
        XCTAssertFalse(ReaderRemotePairing.constantTimeEquals(a, Data([1, 2, 3, 5])))
        XCTAssertFalse(ReaderRemotePairing.constantTimeEquals(a, Data([9, 2, 3, 4])))
        XCTAssertFalse(ReaderRemotePairing.constantTimeEquals(a, Data([1, 2, 3])))
        XCTAssertTrue(ReaderRemotePairing.constantTimeEquals(Data(), Data()))
        // Slices with non-zero start indices compare by content.
        XCTAssertTrue(ReaderRemotePairing.constantTimeEquals(Data([0, 1, 2, 3, 4]).dropFirst(), a))
    }

    func testPeerSuppliedNamesAreSanitized() {
        // Control and format characters (escape codes, bidi overrides) are dropped.
        XCTAssertEqual(ReaderRemotePairing.sanitizedName("\u{0000}\u{001B}[31m  Pad\u{202E}\t\n "), "[31m  Pad")
        XCTAssertEqual(ReaderRemotePairing.sanitizedName(String(repeating: "가", count: 200)).count, ReaderRemotePairing.maxNameLength)
        XCTAssertEqual(ReaderRemotePairing.pskIdentity(for: knownPairingID), "textview-rc/pair/" + knownPairingID)
        XCTAssertNotEqual(ReaderRemotePairing.pskIdentity(for: knownPairingID), ReaderRemoteProtocol.pinKeyIdentity)
    }

    func testEveryCommandIsDispatched() throws {
        var (session, _) = makeSession()
        let id = try authenticated(&session)
        var performed: [ReaderRemoteCommand] = []
        for command in ReaderRemoteCommand.allCases {
            _ = try send(.command(command), to: &session, from: id) { performed.append($0) }
        }
        XCTAssertEqual(performed, ReaderRemoteCommand.allCases)
    }

    func testOnlyOneHandshakeRunsAtATime() throws {
        var (session, _) = makeSession()
        let first = try admit(&session)
        XCTAssertEqual(session.admit(), .handshakeInProgress)
        // Waiting for the hello still counts as handshaking.
        session.handshakeSucceeded(first)
        XCTAssertEqual(session.admit(), .handshakeInProgress)
        _ = try send(.resume(pairingID: knownPairingID, proof: knownSecret), to: &session, from: first)
        let second = try admit(&session)
        XCTAssertNotEqual(first, second)
    }

    func testBackoffDoublesAndBlocksAdmissionUntilItEnds() throws {
        var (session, clock) = makeSession()
        try failHandshake(&session)
        XCTAssertEqual(session.consecutiveFailures, 1)
        XCTAssertEqual(session.admit(), .lockedOut(retryAfter: 1))
        clock.advance(0.5)
        // A rejected peer is not counted as another attempt.
        XCTAssertEqual(session.admit(), .lockedOut(retryAfter: 0.5))
        XCTAssertEqual(session.consecutiveFailures, 1)

        clock.advance(0.5)
        try failHandshake(&session)
        XCTAssertEqual(session.retryAfter, 2)
        clock.advance(2)
        try failHandshake(&session)
        XCTAssertEqual(session.retryAfter, 4)
        clock.advance(3.5)
        XCTAssertEqual(session.admit(), .lockedOut(retryAfter: 0.5))
        clock.advance(0.5)
        XCTAssertNil(session.retryAfter)
        _ = try authenticated(&session)
        XCTAssertEqual(session.consecutiveFailures, 0)
        XCTAssertNil(session.retryAfter)
    }

    func testBackoffSchedule() {
        XCTAssertEqual(ReaderRemoteHostSession.backoff(afterFailures: 0), 0)
        XCTAssertEqual((1...8).map { ReaderRemoteHostSession.backoff(afterFailures: $0) }, [1, 2, 4, 8, 16, 32, 60, 60])
        XCTAssertEqual(ReaderRemoteHostSession.backoff(afterFailures: 1_000), 60)
    }

    func testFiveConsecutiveFailedHandshakesRotateThePIN() throws {
        var (session, clock) = makeSession(pins: [1234, 5678, 4321, 9012])
        session.openPairingWindow()
        for attempt in 1...4 {
            XCTAssertFalse(try failHandshake(&session), "attempt \(attempt)")
            XCTAssertEqual(session.pin, "1234", "attempt \(attempt)")
            clock.advance(try XCTUnwrap(session.lockoutRemaining))
        }
        XCTAssertTrue(try failHandshake(&session))
        XCTAssertEqual(session.consecutiveFailures, 5)
        XCTAssertEqual(session.pin, "5678")

        // The count keeps going, so the wait stays long and the next rotation comes after five more.
        clock.advance(try XCTUnwrap(session.lockoutRemaining))
        try failHandshake(&session)
        XCTAssertEqual(session.retryAfter, 32)
        for attempt in 7...9 {
            clock.advance(try XCTUnwrap(session.lockoutRemaining))
            if attempt == 8 {
                session.openPairingWindow()
                XCTAssertEqual(session.pin, "4321")
            }
            XCTAssertFalse(try failHandshake(&session))
        }
        clock.advance(try XCTUnwrap(session.lockoutRemaining))
        XCTAssertTrue(try failHandshake(&session))
        XCTAssertEqual(session.pin, "9012")
    }

    func testClosingAuthenticatedConnectionsIsNotAFailure() throws {
        var (session, _) = makeSession()
        let id = try authenticated(&session)
        session.closeConnection(id)
        XCTAssertEqual(session.consecutiveFailures, 0)
        XCTAssertEqual(session.transportFailures, 0)
        XCTAssertNil(session.retryAfter)
        XCTAssertEqual(session.connectionCount, 0)
        // Closing an unknown or already closed connection does nothing.
        session.closeConnection(id)
        XCTAssertEqual(session.transportFailures, 0)
    }

    func testDrainingKeepsSlotsUntilTransportsCloseAndCountsNoFailure() throws {
        var (session, _) = makeSession()
        let ids = try (0..<7).map { _ in try authenticated(&session) }
        let pending = try admit(&session)
        session.drainAll()
        XCTAssertEqual(session.connectionCount, 8)
        XCTAssertEqual(session.admit(), .tooManyConnections)
        XCTAssertTrue((ids + [pending]).allSatisfy { session.state(of: $0) == .closing })
        // A handshake that completes during the shutdown gains nothing.
        XCTAssertFalse(session.handshakeSucceeded(pending))

        for id in ids + [pending] { session.closeConnection(id) }
        XCTAssertEqual(session.connectionCount, 0)
        XCTAssertEqual(session.consecutiveFailures, 0)
        XCTAssertEqual(session.transportFailures, 0)
        XCTAssertNil(session.retryAfter)
        _ = try admit(&session)
    }

    func testNewPINRetiresHandshakesStartedUnderTheOldOne() throws {
        var (session, _) = makeSession(pins: [1234, 5678])
        session.openPairingWindow()
        let remote = try authenticated(&session)
        let pending = try admit(&session)
        XCTAssertEqual(session.rotatePIN(), [pending])
        XCTAssertEqual(session.pin, "5678")
        XCTAssertEqual(session.state(of: pending), .closing)
        XCTAssertEqual(session.state(of: remote), .authenticated)

        // Finishing under the old key grants nothing, and a late rejection is not a wrong PIN.
        XCTAssertFalse(session.handshakeSucceeded(pending))
        XCTAssertFalse(session.handshakeRejected(pending))
        var performed: [ReaderRemoteCommand] = []
        let refused = try send(.command(.nextPage), to: &session, from: pending) { performed.append($0) }
        XCTAssertTrue(refused.closesConnection)
        XCTAssertEqual(performed, [])
        session.closeConnection(pending)
        XCTAssertEqual(session.consecutiveFailures, 0)
        XCTAssertEqual(session.transportFailures, 0)

        // Remotes already connected keep working, and new handshakes run under the new PIN.
        _ = try send(.command(.nextPage), to: &session, from: remote) { performed.append($0) }
        XCTAssertEqual(performed, [.nextPage])
        let next = try admit(&session)
        XCTAssertTrue(session.handshakeSucceeded(next))
    }

    func testHandshakesWithoutAVerdictThrottleBrieflyAndKeepThePIN() throws {
        var (session, clock) = makeSession()
        session.openPairingWindow()
        try abandonHandshake(&session)
        XCTAssertEqual(session.admit(), .throttled(retryAfter: 0.5))
        XCTAssertEqual(session.consecutiveFailures, 0)
        clock.advance(0.5)
        // A connection that closes mid-handshake without any report counts the same way.
        session.closeConnection(try admit(&session))
        XCTAssertEqual(session.transportFailures, 2)
        XCTAssertEqual(session.admit(), .throttled(retryAfter: 1))
        for _ in 3...12 {
            clock.advance(ReaderRemoteHostSession.maxTransportBackoff)
            try abandonHandshake(&session)
        }
        XCTAssertEqual(session.retryAfter, ReaderRemoteHostSession.maxTransportBackoff)
        XCTAssertEqual(session.pin, "1234")
        XCTAssertEqual(session.consecutiveFailures, 0)

        clock.advance(ReaderRemoteHostSession.maxTransportBackoff)
        _ = try authenticated(&session)
        XCTAssertEqual(session.transportFailures, 0)
        XCTAssertNil(session.retryAfter)
    }

    func testTransportBackoffSchedule() {
        XCTAssertEqual(ReaderRemoteHostSession.transportBackoff(afterFailures: 0), 0)
        XCTAssertEqual((1...6).map { ReaderRemoteHostSession.transportBackoff(afterFailures: $0) }, [0.5, 1, 2, 4, 8, 8])
    }

    func testHandshakeStartsAreBoundedPerWindow() throws {
        var (session, clock) = makeSession()
        for _ in 0..<ReaderRemoteHostSession.maxHandshakesPerWindow {
            session.closeConnection(try authenticated(&session))
            clock.advance(1)
        }
        let limit = ReaderRemoteHostSession.maxHandshakesPerWindow
        XCTAssertEqual(session.admit(), .throttled(retryAfter: ReaderRemoteHostSession.handshakeWindow - Double(limit)))
        clock.advance(ReaderRemoteHostSession.handshakeWindow - Double(limit))
        _ = try admit(&session)
    }

    func testResetLockoutLiftsEveryWait() throws {
        var (session, clock) = makeSession()
        for _ in 0..<3 {
            try failHandshake(&session)
            clock.advance(ReaderRemoteHostSession.maxBackoff)
        }
        try abandonHandshake(&session)
        clock.advance(1)
        try failHandshake(&session)
        XCTAssertEqual(session.consecutiveFailures, 4)
        XCTAssertEqual(session.transportFailures, 1)
        XCTAssertNotNil(session.lockoutRemaining)
        session.resetLockout()
        XCTAssertEqual(session.consecutiveFailures, 0)
        XCTAssertEqual(session.transportFailures, 0)
        XCTAssertNil(session.retryAfter)
        _ = try admit(&session)
    }

    func testRotationAlwaysChangesThePIN() {
        var (session, _) = makeSession(pins: [42, 42, 9999, 9999, 42])
        session.openPairingWindow()
        XCTAssertEqual(session.pin, "0042")
        session.rotatePIN()
        XCTAssertEqual(session.pin, "9999")
        session.rotatePIN()
        XCTAssertEqual(session.pin, "0042")
    }

    func testConnectionCapCountsAdmittedConnectionsUntilClosed() throws {
        var (session, _) = makeSession()
        let ids = try (0..<8).map { _ in try authenticated(&session) }
        XCTAssertEqual(Set(ids).count, 8)
        XCTAssertEqual(session.admit(), .tooManyConnections)
        XCTAssertEqual(session.connectionCount, 8)

        // A connection asked to close keeps its slot until its transport reports closing.
        let garbage = Data([0, 0, 0, 3]) + Data("abc".utf8)
        let response = session.receive(garbage, from: ids[3], perform: { _ in .performed }, status: { .idle })
        XCTAssertTrue(response.closesConnection)
        XCTAssertEqual(session.admit(), .tooManyConnections)

        session.closeConnection(ids[3])
        let reopened = try admit(&session)
        XCTAssertFalse(ids.contains(reopened))
        XCTAssertEqual(session.admit(), .tooManyConnections)
    }

    func testMalformedOrOversizedInputClosesTheConnection() throws {
        var (session, _) = makeSession()
        let id = try authenticated(&session)
        let garbage = Data([0, 0, 0, 3]) + Data("abc".utf8)
        var response = session.receive(garbage, from: id, perform: { _ in .performed }, status: { .idle })
        XCTAssertEqual(response, .init(replies: [.error(.malformedMessage)], closesConnection: true))

        let other = try authenticated(&session)
        response = session.receive(Data([0xFF, 0xFF, 0xFF, 0xFF]), from: other, perform: { _ in .performed }, status: { .idle })
        XCTAssertEqual(response, .init(replies: [.error(.frameTooLarge)], closesConnection: true))
        // The connection is closing: bytes arriving before the transport closes are not handled.
        XCTAssertEqual(session.state(of: other), .closing)
        response = try send(.requestStatus, to: &session, from: other)
        XCTAssertEqual(response, .init(replies: [], closesConnection: true))

        response = session.receive(Data([0]), from: 999, perform: { _ in .performed }, status: { .idle })
        XCTAssertTrue(response.closesConnection)
    }

    func testSeveralFramesInOneChunkAreHandledInOrder() throws {
        var (session, _) = makeSession()
        let id = try authenticated(&session)
        var data = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.previousPage))
        data += try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.requestStatus)
        var performed: [ReaderRemoteCommand] = []
        let response = session.receive(data, from: id, perform: { performed.append($0); return .unavailable }, status: { .idle })
        XCTAssertEqual(response.replies, [
            .ack(command: .previousPage, outcome: .unavailable, status: .idle),
            .status(.idle),
        ])
        XCTAssertFalse(response.closesConnection)
        XCTAssertEqual(performed, [.previousPage])
    }

    func testVaultStatusNeverCarriesTitleOrProgress() throws {
        var (session, _) = makeSession()
        let id = try authenticated(&session)
        let vault = ReaderRemoteStatus(
            hasActiveReader: true, isSecretVault: true, title: "비밀", progress: 0.7, isSpeaking: true
        )
        let response = try send(.command(.nextPage), to: &session, from: id, status: vault)
        let frame = try ReaderRemoteFraming.frame(try XCTUnwrap(response.replies.first))
        let json = String(decoding: frame.dropFirst(ReaderRemoteProtocol.headerLength), as: UTF8.self)
        XCTAssertFalse(json.contains("비밀"))
        XCTAssertFalse(json.contains("0.7"))
        guard case let .ack(_, _, status) = try XCTUnwrap(response.replies.first) else { return XCTFail() }
        XCTAssertTrue(status.isRedacted)
        XCTAssertNil(status.title)
        XCTAssertNil(status.progress)
        XCTAssertTrue(status.isSpeaking)

        // A forged peer message cannot carry vault data past the redaction either.
        let forged = #"{"type":"status","status":{"hasActiveReader":true,"isRedacted":true,"title":"비밀","progress":0.7}}"#
        guard case let .status(decoded) = try ReaderRemoteFraming.decode(ReaderRemoteHostMessage.self, from: Data(forged.utf8))
        else { return XCTFail() }
        XCTAssertNil(decoded.title)
        XCTAssertNil(decoded.progress)
    }
}
