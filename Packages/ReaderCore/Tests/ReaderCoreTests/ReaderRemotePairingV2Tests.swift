import Foundation
import ReaderCore
import XCTest

private final class PairingWindowClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0

    var now: TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private final class PairingPINDraws: @unchecked Sendable {
    private let lock = NSLock()
    private var draws: [Int]

    init(_ draws: [Int]) { self.draws = draws }

    func next(_ upperBound: Int) -> Int {
        lock.withLock {
            XCTAssertEqual(upperBound, 10_000)
            guard !draws.isEmpty else {
                XCTFail("Unexpected PIN draw")
                return -1
            }
            return draws.removeFirst()
        }
    }
}

// Fixed outputs stand in for the app's CryptoKit adapter in the Foundation-only package.
enum PairingV2Fixture {
    static let clientKey = Data(repeating: 11, count: 32)
    static let exchange = ReaderRemotePairingExchange(
        hostPublicKey: Data(repeating: 12, count: 32),
        secret: ReaderRemotePairingSecret(bytes: Data(repeating: 13, count: 32))!,
        clientConfirmation: Data(repeating: 14, count: 32),
        hostConfirmation: Data(repeating: 15, count: 32)
    )

    static func grant(hostID: String, pairingID: String) -> ReaderRemotePairingGrant {
        ReaderRemotePairingGrant(hostID: hostID, pairingID: pairingID, hostPublicKey: exchange.hostPublicKey)
    }
}

final class ReaderRemotePairingV2Tests: XCTestCase {
    private let hostID = String(repeating: "ab", count: 16)
    private let pinProof = ReaderRemotePairingSecret(bytes: Data(repeating: 16, count: 32))!

    private func admit(_ session: inout ReaderRemoteHostSession) throws -> Int {
        guard case let .admitted(id) = session.admit() else {
            XCTFail("Expected admission")
            throw CancellationError()
        }
        XCTAssertTrue(session.handshakeSucceeded(id))
        return id
    }

    private func send(
        _ message: ReaderRemoteClientMessage, to session: inout ReaderRemoteHostSession, from id: Int
    ) throws -> ReaderRemoteHostSession.Response {
        session.receive(
            try ReaderRemoteFraming.frame(message), from: id,
            verifyPINProof: { _, proof in proof == self.pinProof },
            derivePairing: { _, _, key in key == PairingV2Fixture.clientKey ? PairingV2Fixture.exchange : nil },
            persistPairings: { _ in
                XCTFail("Persisted a pairing on the PIN channel")
                return false
            },
            perform: { _ in
                XCTFail("Command on PIN channel")
                return .unavailable
            },
            status: {
                XCTFail("Status on PIN channel")
                return .idle
            }
        )
    }

    private func enroll(_ session: inout ReaderRemoteHostSession) throws -> String {
        session.openPairingWindow()
        let id = try admit(&session)
        defer { session.closeConnection(id) }
        let request = ReaderRemoteClientMessage.pairV2(name: "Pad", publicKey: PairingV2Fixture.clientKey, proof: pinProof)
        _ = try send(request, to: &session, from: id)
        let response = try send(.confirmPairing(proof: PairingV2Fixture.exchange.clientConfirmation), to: &session, from: id)
        return try XCTUnwrap(response.issuedPairingID)
    }

    func testOnlyClientKeyConfirmationMakesThePublicGrantAvailableForResume() throws {
        var session = ReaderRemoteHostSession(
            pairings: .init(hostID: hostID), clock: { 0 }, randomBytes: { Data(repeating: 17, count: $0) }
        )
        session.openPairingWindow()
        let keys = PairingV2Fixture.exchange
        let request = ReaderRemoteClientMessage.pairV2(name: "Pad", publicKey: PairingV2Fixture.clientKey, proof: pinProof)
        var id = try admit(&session)
        let legacy = try send(.pair(name: "Pad", proof: pinProof), to: &session, from: id)
        XCTAssertEqual(legacy, .init(replies: [.error(.unsupportedPairingVersion)], closesConnection: true))
        session.closeConnection(id)

        id = try admit(&session)
        let offer = try send(request, to: &session, from: id)
        guard case let .paired(grant) = try XCTUnwrap(offer.replies.first) else { return XCTFail("Expected grant") }
        XCTAssertEqual(grant, PairingV2Fixture.grant(hostID: hostID, pairingID: grant.pairingID))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: String])
        XCTAssertEqual(Set(json.keys), ["hostID", "pairingID", "hostPublicKey"])
        XCTAssertEqual(json["hostPublicKey"], keys.hostPublicKey.base64EncodedString())
        XCTAssertNil(offer.issuedPairingID)
        XCTAssertFalse(offer.closesConnection)
        XCTAssertTrue(session.acceptedKeys.pairings.isEmpty)
        XCTAssertEqual(session.admit(), .handshakeInProgress)

        let reflected = try send(.confirmPairing(proof: keys.hostConfirmation), to: &session, from: id)
        XCTAssertEqual(reflected, .init(replies: [.error(.pairingRejected)], closesConnection: true))
        XCTAssertTrue(session.pairings.devices.isEmpty)
        XCTAssertEqual(session.consecutiveFailures, 1)
        session.closeConnection(id)
        session.resetLockout()

        id = try admit(&session)
        let next = try send(request, to: &session, from: id)
        guard case let .paired(current) = try XCTUnwrap(next.replies.first) else { return XCTFail("Expected grant") }
        let confirmation = try send(.confirmPairing(proof: keys.clientConfirmation), to: &session, from: id)
        XCTAssertEqual(confirmation, .init(
            replies: [.pairingConfirmed(proof: keys.hostConfirmation)], closesConnection: true, issuedPairingID: current.pairingID
        ))
        XCTAssertEqual(session.acceptedKeys.pairings.map(\.id), [current.pairingID])
        XCTAssertTrue(session.pairings.devices.isEmpty)
        XCTAssertNil(session.acceptedKeys.pin)
        XCTAssertEqual(session.pin, "")
    }

    func testFirstVerifiedResumePersistsOnceBeforeReaderAccess() throws {
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID), clock: { 0 })
        let issued = try enroll(&session)
        let secret = PairingV2Fixture.exchange.secret
        let encoded = try JSONEncoder().encode(session.pairings)
        let restored = try JSONDecoder().decode(ReaderRemoteHostPairings.self, from: encoded)
        XCTAssertTrue(ReaderRemoteHostSession(pairings: restored, clock: { 0 }).acceptedKeys.isEmpty)
        XCTAssertEqual(session.acceptedKeys.pairings.first?.secret, secret)

        let resume = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.resume(pairingID: issued, proof: secret))
        let command = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        let id = try admit(&session)
        var saved: ReaderRemoteHostPairings?
        let response = session.receive(resume + command, from: id, verifyProof: ==, persistPairings: {
            XCTAssertNil(saved)
            saved = $0
            return true
        }, perform: { _ in
            XCTAssertEqual(saved?.devices.map(\.id), [issued])
            return .performed
        }, status: {
            XCTAssertEqual(saved?.devices.map(\.id), [issued])
            return .idle
        })
        XCTAssertEqual(response.replies, [.status(.idle), .ack(command: .nextPage, outcome: .performed, status: .idle)])
        let device = try XCTUnwrap(response.newlyPairedDevice)
        XCTAssertEqual(device.id, issued)
        XCTAssertEqual(device.name, "Pad")
        XCTAssertEqual(session.pairingID(of: id), issued)
        XCTAssertNil(session.provisionalConnectionID)
        XCTAssertEqual(session.pairings, try XCTUnwrap(saved))
        session.closeConnection(id)

        let next = try admit(&session)
        let again = session.receive(resume, from: next, verifyProof: ==, persistPairings: { _ in
            XCTFail("An existing pairing was persisted again")
            return false
        }, perform: { _ in .unavailable }, status: { .idle })
        XCTAssertEqual(again.replies, [.status(.idle)])
        XCTAssertNil(again.newlyPairedDevice)
    }

    func testRejectedProofAndFailedSaveLeaveResumeWithoutReaderAccess() throws {
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID), clock: { 0 })
        let issued = try enroll(&session)
        let secret = PairingV2Fixture.exchange.secret
        let command = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        for proof in [pinProof, secret] {
            let id = try admit(&session)
            let resume = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.resume(pairingID: issued, proof: proof))
            var attemptedSave = false
            let failed = session.receive(resume + command, from: id, verifyProof: ==, persistPairings: { _ in
                attemptedSave = true
                return false
            }, perform: { _ in
                XCTFail("Command dispatched before commit")
                return .unavailable
            }, status: {
                XCTFail("Status read before commit")
                return .idle
            })
            XCTAssertEqual(attemptedSave, proof == secret)
            let error: ReaderRemoteErrorCode = proof == secret ? .pairingUnavailable : .pairingRejected
            XCTAssertEqual(failed, .init(replies: [.error(error)], closesConnection: true))
            XCTAssertNil(session.pairingID(of: id))
            XCTAssertTrue(session.pairings.pairings.isEmpty)
            session.closeConnection(id)
            session.resetLockout()
        }
    }

    func testProvisionalKeyExpiresDuringResumeHandshake() throws {
        let clock = PairingWindowClock()
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID), clock: { clock.now })
        let issued = try enroll(&session)
        clock.advance(ReaderRemoteHostSession.firstResumeTimeout - 1)
        XCTAssertEqual(session.acceptedKeys.pairings.map(\.id), [issued])
        let id = try admit(&session)
        clock.advance(1)
        XCTAssertTrue(session.acceptedKeys.isEmpty)
        let resume = ReaderRemoteClientMessage.resume(pairingID: issued, proof: PairingV2Fixture.exchange.secret)
        let failed = session.receive(try ReaderRemoteFraming.frame(resume), from: id, verifyProof: ==, perform: { _ in
            XCTFail("Command dispatched after expiry")
            return .unavailable
        }, status: {
            XCTFail("Status read after expiry")
            return .idle
        })
        XCTAssertEqual(failed, .init(replies: [.error(.pairingRejected)], closesConnection: true))
        XCTAssertTrue(session.pairings.devices.isEmpty)
    }

    func testClosingOrReopeningPairingAndStoppingDiscardTheProvisionalKey() throws {
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID), clock: { 0 })
        _ = try enroll(&session)
        let first = try admit(&session)
        XCTAssertEqual(session.closePairingWindow(), [first])
        XCTAssertTrue(session.acceptedKeys.isEmpty)
        session.closeConnection(first)

        _ = try enroll(&session)
        let second = try admit(&session)
        XCTAssertEqual(session.openPairingWindow(), [second])
        XCTAssertTrue(session.acceptedKeys.pairings.isEmpty)
        session.closeConnection(second)

        _ = try enroll(&session)
        session.drainAll()
        XCTAssertTrue(session.acceptedKeys.isEmpty)
        XCTAssertTrue(session.pairings.devices.isEmpty)
    }

    func testWindowPINIsInvalidatedOnCloseExpiryAndRevocation() throws {
        let clock = PairingWindowClock()
        let draws = PairingPINDraws([0, 0, 17, 17, 0, 0, 29, 29, 17])
        let pairing = ReaderRemotePairing(id: hostID, name: "Pad", pairedAt: Date(timeIntervalSince1970: 100), secret: PairingV2Fixture.exchange.secret)
        var session = ReaderRemoteHostSession(
            pairings: .init(hostID: hostID, pairings: [pairing]), clock: { clock.now }, random: { draws.next($0) },
            randomBytes: { Data(repeating: 17, count: $0) }
        )
        XCTAssertEqual(session.pin, "")
        session.openPairingWindow()
        XCTAssertEqual(session.pin, "0000")
        let stale = try admit(&session)
        XCTAssertEqual(session.openPairingWindow(), [stale])
        XCTAssertEqual(session.state(of: stale), .closing)
        XCTAssertEqual(session.pin, "0017")
        session.closeConnection(stale)
        session.closePairingWindow()
        XCTAssertEqual(session.pin, "")
        XCTAssertNil(session.acceptedKeys.pin)
        session.openPairingWindow()
        XCTAssertEqual(session.pin, "0000")
        let enrolling = try admit(&session)
        let request = ReaderRemoteClientMessage.pairV2(name: "Pad", publicKey: PairingV2Fixture.clientKey, proof: pinProof)
        let offer = try send(request, to: &session, from: enrolling)
        XCTAssertFalse(offer.closesConnection)
        clock.advance(ReaderRemoteHostSession.pairingWindowDuration)
        XCTAssertEqual(session.pin, "")
        XCTAssertNil(session.acceptedKeys.pin)
        let late = try send(.confirmPairing(proof: PairingV2Fixture.exchange.clientConfirmation), to: &session, from: enrolling)
        XCTAssertEqual(late, .init(replies: [.error(.pairingUnavailable)], closesConnection: true))
        XCTAssertEqual(session.pairings.pairings, [pairing])
        session.closeConnection(enrolling)
        session.openPairingWindow()
        XCTAssertEqual(session.pin, "0029")
        session.revokePairing(pairing.id)
        XCTAssertEqual(session.pin, "")
        XCTAssertNil(session.acceptedKeys.pin)
        session.openPairingWindow()
        XCTAssertEqual(session.pin, "0017")
        session.revokeAllPairings()
        XCTAssertEqual(session.pin, "")
        XCTAssertNil(session.acceptedKeys.pin)
    }

    func testExhaustedStoredPINHistoryAllowsEnrollmentAfterReload() throws {
        let legacy: [String: Any] = [
            "hostID": hostID, "pairings": [],
            "usedPINs": Data(repeating: 0xff, count: 1_250).base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let stored = try JSONDecoder().decode(ReaderRemoteHostPairings.self, from: data)
        XCTAssertEqual(stored.hostID, hostID)
        let encoded = try JSONEncoder().encode(stored)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(record["usedPINs"])
        var session = ReaderRemoteHostSession(pairings: stored, clock: { 0 }, random: { _ in 0 })
        XCTAssertEqual(session.pin, "")
        session.openPairingWindow()
        XCTAssertEqual(session.acceptedKeys.pin, "0000")
    }

    func testEnrollmentStillSucceedsAfterMoreThanTenThousandRotations() throws {
        var session = ReaderRemoteHostSession(pairings: .init(hostID: hostID), clock: { 0 })
        session.openPairingWindow()
        var previous = try XCTUnwrap(session.acceptedKeys.pin)
        for _ in 0..<10_001 {
            session.rotatePIN()
            let current = try XCTUnwrap(session.acceptedKeys.pin)
            XCTAssertNotEqual(current, previous)
            previous = current
        }
        let id = try admit(&session)
        let request = ReaderRemoteClientMessage.pairV2(name: "Pad", publicKey: PairingV2Fixture.clientKey, proof: pinProof)
        let offer = try send(request, to: &session, from: id)
        guard case let .paired(grant) = try XCTUnwrap(offer.replies.first) else { return XCTFail("Expected grant") }
        let keys = PairingV2Fixture.exchange
        let confirmation = try send(.confirmPairing(proof: keys.clientConfirmation), to: &session, from: id)
        XCTAssertEqual(confirmation.issuedPairingID, grant.pairingID)
        XCTAssertEqual(session.acceptedKeys.pairings.map(\.id), [grant.pairingID])
        XCTAssertEqual(session.pin, "")
    }

    func testStoragePurgeKeepsOnlyExplicitV2RecordsAndPreservesHostID() throws {
        let pairing = ReaderRemotePairing(id: hostID, name: "Pad", pairedAt: Date(timeIntervalSince1970: 100), secret: PairingV2Fixture.exchange.secret)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(pairing)) as? [String: Any])
        XCTAssertEqual(record["version"] as? Int, 2)
        var legacy = record
        legacy.removeValue(forKey: "version")
        var future = record
        future["version"] = 3
        let hostData = try JSONSerialization.data(withJSONObject: ["hostID": hostID, "pairings": [legacy, future, record]])
        var host = try JSONDecoder().decode(ReaderRemoteHostPairings.self, from: hostData)
        XCTAssertTrue(host.discardedLegacyPairings)
        XCTAssertEqual(host.hostID, hostID)
        XCTAssertEqual(host.pairings, [pairing])
        XCTAssertEqual(host.devices.map(\.id), [pairing.id])
        XCTAssertTrue(host.revoke(pairing.id))
        XCTAssertTrue(host.devices.isEmpty)

        let other = String(repeating: "cd", count: 16)
        let controllerData = try JSONSerialization.data(withJSONObject: ["byHost": [other: legacy, hostID: record]])
        let controller = try JSONDecoder().decode(ReaderRemoteControllerPairings.self, from: controllerData)
        XCTAssertTrue(controller.discardedLegacyPairings)
        XCTAssertEqual(controller.byHost, [hostID: pairing])
        let cleaned = try JSONDecoder().decode(ReaderRemoteControllerPairings.self, from: JSONEncoder().encode(controller))
        XCTAssertFalse(cleaned.discardedLegacyPairings)
    }
}
