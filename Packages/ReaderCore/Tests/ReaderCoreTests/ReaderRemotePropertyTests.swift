import Foundation
import ReaderCore
import XCTest

private final class RemotePropertyClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    private var pin = 8130
    var now: TimeInterval { lock.withLock { time } }
    func advance(_ interval: TimeInterval) { lock.withLock { time += interval } }
    func draw() -> Int { lock.withLock { pin += 1; return pin } }
}

private final class RemotePropertyPINDraws: @unchecked Sendable {
    private let lock = NSLock()
    private var draws: ArraySlice<Int>

    init(_ draws: [Int]) { self.draws = draws[...] }
    func next() -> Int { lock.withLock { draws.popFirst() ?? -1 } }
}

final class ReaderRemotePropertyTests: XCTestCase {
    private let host = String(repeating: "ab", count: 16)
    private let pairing = ReaderRemotePairing(
        id: String(repeating: "bc", count: 16), name: "Pad", pairedAt: Date(timeIntervalSince1970: 0),
        secret: PairingV2Fixture.exchange.secret
    )

    private func makeSession(_ clock: RemotePropertyClock, paired: Bool = true) -> ReaderRemoteHostSession {
        ReaderRemoteHostSession(
            pairings: .init(hostID: host, pairings: paired ? [pairing] : []),
            clock: { clock.now }, date: { Date(timeIntervalSince1970: 0) }, random: { _ in clock.draw() },
            randomBytes: { Data(repeating: 0xda, count: $0) }
        )
    }

    private func admit(
        _ session: inout ReaderRemoteHostSession, pin: Bool, source: String? = nil, stale: Bool = false
    ) throws -> Int {
        let admission = session.admit(acceptsPIN: pin, source: source, pinWithheldForCooldown: stale)
        guard case let .admitted(id) = admission else {
            throw ReaderPropertyFailure(description: "expected admission, got \(admission)")
        }
        return id
    }

    private func resume(_ id: Int, in session: inout ReaderRemoteHostSession) throws {
        try requireReaderProperty(session.handshakeSucceeded(id), "current TLS handshake")
        let message = ReaderRemoteClientMessage.resume(pairingID: pairing.id, proof: pairing.secret)
        let response = session.receive(try ReaderRemoteFraming.frame(message), from: id,
                                       verifyProof: ==, perform: { _ in .unavailable }, status: { .idle })
        try requireReaderProperty(response == .init(replies: [.status(.idle)]), "verified resume: \(response)")
    }

    func testRetirementSeparatesPendingAndAuthenticatedConnectionsUntilTransportCloses() throws {
        enum Stage: CaseIterable { case tls, hello, authenticated }
        enum Action: CaseIterable { case rotate, closeWindow, revoke, revokeAll, drain }
        for stage in Stage.allCases {
            for action in Action.allCases {
                var session = makeSession(RemotePropertyClock())
                session.openPairingWindow()
                let id = try admit(&session, pin: true)
                switch stage {
                case .tls: break
                case .hello: XCTAssertTrue(session.handshakeSucceeded(id), "hello setup: stage=\(stage) action=\(action)")
                case .authenticated: try resume(id, in: &session)
                }
                switch action {
                case .rotate: session.rotatePIN()
                case .closeWindow: session.closePairingWindow()
                case .revoke: session.revokePairing(pairing.id)
                case .revokeAll: session.revokeAllPairings()
                case .drain: session.drainAll()
                }
                let active = stage == .authenticated && (action == .rotate || action == .closeWindow)
                let label = "\(stage), \(action)"
                try requireReaderProperty(session.state(of: id) == (active ? .authenticated : .closing), label)
                try requireReaderProperty(session.connectionCount == 1 && !session.handshakeSucceeded(id), label)
                let reply = session.receive(try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.requestStatus),
                                            from: id, perform: { _ in .unavailable }, status: { .idle })
                try requireReaderProperty(reply.closesConnection == !active, label)
                session.closeConnection(id)
                try requireReaderProperty(session.connectionCount == 0 && session.retryAfter == nil, label)
            }
        }
    }

    func testPairingAccessRequiresConfirmationTimelyResumeAndSuccessfulStorage() throws {
        let exchange = PairingV2Fixture.exchange
        for confirms in [false, true] {
            for elapsed in [0.0, 119.0, 120.0, 121.0] {
                for proofMatches in [false, true] {
                    for saves in [false, true] {
                        let label = "confirms=\(confirms) elapsed=\(elapsed) proof=\(proofMatches) saves=\(saves)"
                        let clock = RemotePropertyClock()
                        var session = makeSession(clock, paired: false)
                        session.openPairingWindow()
                        let enrollment = try admit(&session, pin: true)
                        XCTAssertTrue(session.handshakeSucceeded(enrollment), label)
                        let hello = ReaderRemoteClientMessage.pairV2(
                            name: "Pad", publicKey: PairingV2Fixture.clientKey, proof: exchange.secret
                        )
                        let offer = session.receive(try ReaderRemoteFraming.frame(hello), from: enrollment,
                                                    verifyPINProof: { _, _ in true }, derivePairing: { _, _, _ in exchange },
                                                    perform: { _ in .unavailable }, status: { .idle })
                        guard case let .paired(grant)? = offer.replies.first else { return XCTFail(label) }
                        XCTAssertTrue(session.acceptedKeys.pairings.isEmpty, label)
                        let confirm = ReaderRemoteClientMessage.confirmPairing(
                            proof: confirms ? exchange.clientConfirmation : exchange.hostConfirmation
                        )
                        let confirmation = session.receive(try ReaderRemoteFraming.frame(confirm), from: enrollment,
                                                           perform: { _ in .unavailable }, status: { .idle })
                        XCTAssertEqual(confirmation.issuedPairingID, confirms ? grant.pairingID : nil, label)
                        XCTAssertTrue(confirmation.closesConnection, label)
                        session.closeConnection(enrollment)
                        session.resetLockout()
                        clock.advance(elapsed)
                        let provisional = confirms && elapsed < 120
                        XCTAssertEqual(session.acceptedKeys.pairings.map(\.id), provisional ? [grant.pairingID] : [], label)
                        let id = try admit(&session, pin: false)
                        XCTAssertTrue(session.handshakeSucceeded(id), label)
                        let message = ReaderRemoteClientMessage.resume(
                            pairingID: grant.pairingID, proof: proofMatches ? exchange.secret : wrongProof
                        )
                        let command = ReaderRemoteClientMessage.command(.nextPage)
                        let frames = try ReaderRemoteFraming.frame(message) + ReaderRemoteFraming.frame(command)
                        var observed: [String] = []
                        let response = session.receive(frames, from: id, verifyProof: ==, persistPairings: { stored in
                            XCTAssertEqual(stored.devices.map(\.id), [grant.pairingID], label)
                            observed.append("save")
                            return saves
                        }, perform: { _ in observed.append("command"); return .performed },
                           status: { observed.append("status"); return .idle })
                        let shouldPersist = provisional && proofMatches
                        let shouldAuthenticate = shouldPersist && saves
                        try requireReaderProperty(observed == (shouldAuthenticate
                            ? ["save", "status", "command", "status"] : shouldPersist ? ["save"] : []), label)
                        XCTAssertEqual(response.newlyPairedDevice?.id, shouldAuthenticate ? grant.pairingID : nil, label)
                        XCTAssertEqual(session.pairings.devices.map(\.id), shouldAuthenticate ? [grant.pairingID] : [], label)
                        XCTAssertEqual(response.closesConnection, !shouldAuthenticate, label)
                    }
                }
            }
        }
    }

    private var wrongProof: ReaderRemotePairingSecret {
        ReaderRemotePairingSecret(bytes: Data(repeating: 0xfe, count: 32))!
    }

    func testPairingOnlyFailuresAreLocalEvenAcrossSharedExpiry() throws {
        for initialHasVerdict in [false, true] {
            for localHasVerdict in [false, true] {
                for elapsedFraction in [0.0, 0.5, 1.0, 2.0] {
                    let clock = RemotePropertyClock()
                    var session = makeSession(clock)
                    session.openPairingWindow()
                    let pin = session.pin
                    let first = try admit(&session, pin: true, source: "first")
                    if initialHasVerdict { session.handshakeRejected(first) } else { session.handshakeAbandoned(first) }
                    session.closeConnection(first)
                    let shared = initialHasVerdict ? 1.0 : 0.5
                    clock.advance(shared * elapsedFraction)
                    let remaining: Double? = elapsedFraction < 1 ? shared * (1 - elapsedFraction) : nil
                    let label = "\(initialHasVerdict)/\(localHasVerdict)/\(elapsedFraction)"
                    let local = try admit(&session, pin: false, source: "local", stale: true)
                    if localHasVerdict { session.handshakeRejected(local) } else { session.handshakeAbandoned(local) }
                    session.closeConnection(local)
                    let retry = session.admit(acceptsPIN: false, source: "local", pinWithheldForCooldown: true)
                    let expected: ReaderRemoteHostSession.Admission = localHasVerdict
                        ? .lockedOut(retryAfter: initialHasVerdict ? 2 : 1) : .throttled(retryAfter: 0.5)
                    try requireReaderProperty(retry == expected && session.retryAfter == remaining, label)
                    XCTAssertEqual(session.acceptedKeys.pin, remaining == nil ? pin : nil, label)
                    let independent = try admit(&session, pin: false, source: "paired", stale: true)
                    try resume(independent, in: &session)
                    XCTAssertEqual(session.retryAfter, remaining, label)
                }
            }
        }
    }

    func testFailureWaitsEscalateCapAndResetIndependently() throws {
        for credential in [false, true] {
            let clock = RemotePropertyClock()
            var session = makeSession(clock)
            for count in 0..<10 {
                let id = try admit(&session, pin: false, source: "closed")
                if credential { session.handshakeRejected(id) } else { session.handshakeAbandoned(id) }
                session.closeConnection(id)
                let delay = min(credential ? 60 : 8, (credential ? 1 : 0.5) * Double(1 << count))
                let blocked: ReaderRemoteHostSession.Admission = credential
                    ? .lockedOut(retryAfter: delay) : .throttled(retryAfter: delay)
                try requireReaderProperty(session.admit(acceptsPIN: false, source: "closed") == blocked, "\(credential) \(count)")
                clock.advance(delay)
            }
        }
        let clock = RemotePropertyClock()
        var session = makeSession(clock)
        session.openPairingWindow()
        for count in 0..<6 {
            let id = try admit(&session, pin: false, source: "local", stale: true)
            session.handshakeAbandoned(id)
            session.closeConnection(id)
            let delay = min(8, 0.5 * Double(1 << count))
            let paired = try admit(&session, pin: false, source: "other", stale: true)
            try resume(paired, in: &session)
            session.closeConnection(paired)
            XCTAssertNil(session.retryAfter, "local failure \(count) extended shared delay")
            XCTAssertEqual(session.admit(acceptsPIN: false, source: "local", pinWithheldForCooldown: true),
                           .throttled(retryAfter: delay), "local failure \(count)")
            clock.advance(delay)
        }
        let reset = try admit(&session, pin: false, source: "local", stale: true)
        try resume(reset, in: &session)
        session.closeConnection(reset)
        let after = try admit(&session, pin: false, source: "local", stale: true)
        session.handshakeAbandoned(after)
        session.closeConnection(after)
        XCTAssertEqual(session.admit(acceptsPIN: false, source: "local", pinWithheldForCooldown: true),
                       .throttled(retryAfter: 0.5), "same-source resume did not reset its streak")
        session.resetLockout()
        _ = try admit(&session, pin: false, source: "local", stale: true)
    }

    func testPairingOnlyPeersWithoutAddressesShareTheirOwnWait() throws {
        for credential in [false, true] {
            for elapsed in [0.0, 0.25, 0.5, 1.0] {
                let clock = RemotePropertyClock()
                var session = makeSession(clock)
                session.openPairingWindow()
                let first = try admit(&session, pin: true, source: "initial")
                session.handshakeAbandoned(first)
                session.closeConnection(first)
                try requireReaderProperty(session.acceptedKeys.pin == nil, "pairing-only listener must be configured during wait")
                clock.advance(0.5)
                let anonymous = try admit(&session, pin: false, stale: true)
                if credential { session.handshakeRejected(anonymous) } else { session.handshakeAbandoned(anonymous) }
                session.closeConnection(anonymous)
                let delay = credential ? 1.0 : 0.5
                clock.advance(elapsed)
                let result = session.admit(acceptsPIN: false, source: nil, pinWithheldForCooldown: true)
                let label = "credential=\(credential), elapsed=\(elapsed), admission=\(result)"
                if elapsed >= delay {
                    guard case .admitted = result else { throw ReaderPropertyFailure(description: label) }
                } else {
                    let remaining = delay - elapsed
                    try requireReaderProperty(result == (credential ? .lockedOut(retryAfter: remaining)
                                                        : .throttled(retryAfter: remaining)), label)
                    let named = try admit(&session, pin: false, source: "distinct", stale: true)
                    try resume(named, in: &session)
                }
                try requireReaderProperty(session.retryAfter == nil, "\(label): anonymous delay leaked into shared wait")
            }
        }
    }

    func testTransportStreakRetentionEvictsOnlyTheOldestSourceWhenFull() throws {
        for count in [28, 29, 30, 31] {
            for oldSource in [true, false] {
                let clock = RemotePropertyClock()
                var session = makeSession(clock)
                session.openPairingWindow()
                func abandon(_ source: String) throws {
                    let id = try admit(&session, pin: false, source: source, stale: true)
                    session.handshakeAbandoned(id)
                    session.closeConnection(id)
                }
                for source in 0...count {
                    try abandon("source-\(source)")
                    clock.advance(3)
                }
                let again = oldSource ? "source-0" : "source-\(count)"
                try abandon(again)
                let result = session.admit(acceptsPIN: false, source: again, pinWithheldForCooldown: true)
                let delay = oldSource && count >= 30 ? 0.5 : 1.0
                try requireReaderProperty(result == .throttled(retryAfter: delay),
                                          "other sources=\(count), oldest=\(oldSource), admission=\(result)")
            }
        }
    }

    func testRotationRejectsRepeatedDrawsDuringTheWindowAndAfterReopening() throws {
        try readerPropertyCases(seed: 0xf137_a02d, count: 20) { random, _ in
            let first = random.int(0...9999)
            let second = (first + random.int(1...9999)) % 10_000
            for repeats in 1...4 {
                let draws = RemotePropertyPINDraws([first] + Array(repeating: first, count: repeats) + [second, second, first])
                var session = ReaderRemoteHostSession(pairings: .init(hostID: host), clock: { 0 }, random: { _ in draws.next() })
                session.openPairingWindow()
                let original = String(format: "%04d", first)
                try requireReaderProperty(session.acceptedKeys.pin == original, "first PIN was not issued")
                session.rotatePIN()
                try requireReaderProperty(session.acceptedKeys.pin == String(format: "%04d", second),
                                          "rotation reused a draw after \(repeats) repeated values")
                session.closePairingWindow()
                session.openPairingWindow()
                try requireReaderProperty(session.acceptedKeys.pin == original, "reopened window reused its last PIN")
            }
        }
    }

    func testCommandDispatchStopsAtTheReceiveBudgetAndRequiresResume() throws {
        let frame = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        for authenticated in [false, true] {
            for count in [1, 2, 63, 64, 65, 66, 8192 / frame.count + 1] {
                var session = makeSession(RemotePropertyClock())
                let id = try admit(&session, pin: false)
                let label = "authenticated=\(authenticated) count=\(count)"
                if authenticated { try resume(id, in: &session) }
                else { try requireReaderProperty(session.handshakeSucceeded(id), "\(label): TLS was not ready") }
                let batch = Array(repeating: frame, count: count).reduce(into: Data()) { $0.append($1) }
                var calls = 0
                let response = session.receive(batch, from: id, perform: { _ in calls += 1; return .performed }, status: { .idle })
                let oversized = batch.count > 8192
                let expected = authenticated && !oversized ? min(count, 64) : 0
                try requireReaderProperty(calls == expected, "\(label): \(calls) commands")
                let error: ReaderRemoteErrorCode? = oversized ? .frameTooLarge
                    : !authenticated ? .malformedMessage : count > 64 ? .frameTooLarge : nil
                try requireReaderProperty(response.closesConnection == (error != nil)
                                          && response.replies.count == expected + (error == nil ? 0 : 1),
                                          "\(label): wrong closure or reply count: \(response)")
                if let error {
                    try requireReaderProperty(response.replies.last == .error(error), "\(label): wrong error: \(response)")
                }
            }
        }
    }

    func testRollingAdmissionLimitsKeepIndependentSourcesSeparateUntilGlobalCapacity() throws {
        for offset in [0.0, 7.0, 59.0] {
            let clock = RemotePropertyClock()
            var session = makeSession(clock)
            for index in 0..<30 {
                if index == 15 { clock.advance(offset) }
                let source = index < 15 ? "first" : "second"
                let id = try admit(&session, pin: false, source: source)
                try resume(id, in: &session)
                session.closeConnection(id)
                if index == 14 {
                    try requireReaderProperty(session.admit(acceptsPIN: false, source: "first") == .throttled(retryAfter: 60),
                                              "source exceeded its own budget")
                }
            }
            try requireReaderProperty(session.admit(acceptsPIN: false, source: "another") == .throttled(retryAfter: 60 - offset),
                                      "different addresses exceeded global budget")
            clock.advance(60 - offset)
            let id = try admit(&session, pin: false, source: "first")
            try resume(id, in: &session)
        }
    }

    func testReceiveDispatchesOnlyCompleteFramesRegardlessOfFragmentation() throws {
        let hello = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.resume(pairingID: pairing.id, proof: pairing.secret))
        let command = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.command(.nextPage))
        let request = try ReaderRemoteFraming.frame(ReaderRemoteClientMessage.requestStatus)
        let stream = hello + command + request
        let replies: [ReaderRemoteHostMessage] = [.status(.idle), .ack(command: .nextPage, outcome: .performed, status: .idle), .status(.idle)]
        let boundaries = [hello.count, hello.count + command.count, stream.count]
        let partitions = (1..<stream.count).map { [$0, stream.count] } + [Array(1...stream.count)]
        for partition in partitions {
            var session = makeSession(RemotePropertyClock())
            let id = try admit(&session, pin: false)
            try requireReaderProperty(session.handshakeSucceeded(id), "partition=\(partition): TLS was not ready")
            var start = 0, calls = 0
            for end in partition {
                let response = session.receive(Data(stream[start..<end]), from: id, verifyProof: ==,
                                               perform: { _ in calls += 1; return .performed }, status: { .idle })
                let expected = zip(boundaries, replies).filter { start < $0.0 && $0.0 <= end }.map(\.1)
                try requireReaderProperty(response == .init(replies: expected) && calls == (end >= boundaries[1] ? 1 : 0),
                                          "partition=\(partition), bytes=\(start)..<\(end): wrong dispatch or response \(response)")
                start = end
            }
        }
    }

    func testGeneratedPINsNeverAppearInSessionDiagnostics() throws {
        try readerPropertyCases(seed: 0xca64_fe52, count: 80) { random, label in
            let value = random.int(0...9999)
            var session = ReaderRemoteHostSession(pairings: .init(hostID: host), clock: { 0 }, random: { _ in value })
            session.openPairingWindow()
            let pin = try XCTUnwrap(session.acceptedKeys.pin)
            for object: Any in [session, session.acceptedKeys] {
                var dumped = ""
                dump(object, to: &dumped)
                for text in [String(describing: object), String(reflecting: object), dumped] {
                    try requireReaderProperty(!text.contains(pin), label)
                }
                try requireReaderProperty(!Mirror(reflecting: object).children.contains {
                    String(reflecting: $0.value).contains(pin)
                }, label)
            }
        }
    }
}
