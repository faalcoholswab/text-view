import Foundation

// The transport configures TLS from `acceptedKeys` and reports verdicts and final closure to this session.
public struct ReaderRemoteHostSession: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public enum ConnectionState: Equatable, Sendable {
        case handshaking
        case awaitingHello
        case authenticated
        case closing
    }

    public struct AcceptedKeys: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        public let pin: String?
        public let pairings: [ReaderRemotePairing]

        public var isEmpty: Bool { pin == nil && pairings.isEmpty }

        public var description: String { "ReaderRemoteHostSession.AcceptedKeys(redacted)" }
        public var debugDescription: String { description }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public enum Admission: Equatable, Sendable {
        case admitted(Int)
        case tooManyConnections
        case handshakeInProgress
        case lockedOut(retryAfter: TimeInterval)
        case throttled(retryAfter: TimeInterval)
    }

    public struct Response: Equatable, Sendable {
        public var replies: [ReaderRemoteHostMessage]
        public var closesConnection: Bool
        public var issuedPairingID: String?
        public fileprivate(set) var newlyPairedDevice: ReaderRemotePairedDevice? = nil

        public init(replies: [ReaderRemoteHostMessage], closesConnection: Bool = false, issuedPairingID: String? = nil) {
            self.replies = replies
            self.closesConnection = closesConnection
            self.issuedPairingID = issuedPairingID
        }
    }

    public static let baseBackoff: TimeInterval = 1
    public static let maxBackoff: TimeInterval = 60
    public static let baseTransportBackoff: TimeInterval = 0.5
    public static let maxTransportBackoff: TimeInterval = 8
    public static let handshakeWindow: TimeInterval = 60
    public static let maxHandshakesPerWindow = 30
    private static let maxHandshakesPerSourcePerWindow = maxHandshakesPerWindow / 2
    public static let pairingWindowDuration: TimeInterval = 180
    // Two minutes allow time for controller storage and Bonjour rediscovery after confirmation.
    public static let firstResumeTimeout: TimeInterval = 120
    private static let pinSpace = 10_000

    public let maxConnections: Int
    public var pin: String { pairingWindowRemaining == nil ? "" : lastIssuedPIN }
    private var lastIssuedPIN = ""
    public private(set) var pairings: ReaderRemoteHostPairings
    public private(set) var consecutiveFailures = 0
    public private(set) var transportFailures = 0
    private let clock: @Sendable () -> TimeInterval
    private let date: @Sendable () -> Date
    private let random: @Sendable (Int) -> Int
    private let randomBytes: @Sendable (Int) -> Data
    private var connections: [Int: Connection] = [:]
    private var nextConnectionID = 1
    private var keyGeneration = 0
    private var pairingWindowEnds: TimeInterval?
    private var provisional: (pairing: ReaderRemotePairing, connection: Int, deadline: TimeInterval)?
    private var lockedUntil: TimeInterval?
    private var throttledUntil: TimeInterval?
    private var recentHandshakes: [(startedAt: TimeInterval, source: String?)] = []
    private var sourceWaits: [String: SourceWait] = [:]
    private var sourceTransportFailures: [String: (count: Int, lastFailure: TimeInterval)] = [:]

    private struct SourceWait: Sendable {
        let deadline: TimeInterval
        let isCredentialFailure: Bool
    }

    private struct Connection: Sendable {
        var state = ConnectionState.handshaking
        var decoder = ReaderRemoteFrameDecoder()
        let keyGeneration: Int
        let acceptsPIN: Bool
        let source: String?
        let countsTowardSharedBackoff: Bool
        var pairingID: String?
        var pending: PendingPairing?
    }

    private struct PendingPairing: Sendable {
        let pairing: ReaderRemotePairing
        let clientConfirmation: Data
        let hostConfirmation: Data
    }

    // `clock` must be monotonic; random sources must be cryptographically secure.
    public init(
        maxConnections: Int = ReaderRemoteProtocol.maxConnections,
        pairings: ReaderRemoteHostPairings,
        clock: @escaping @Sendable () -> TimeInterval,
        date: @escaping @Sendable () -> Date = { Date() },
        random: @escaping @Sendable (Int) -> Int = { Int.random(in: 0..<$0) },
        randomBytes: @escaping @Sendable (Int) -> Data = { ReaderRemotePairing.systemRandomBytes($0) }
    ) {
        self.maxConnections = max(1, maxConnections)
        self.pairings = pairings
        self.clock = clock
        self.date = date
        self.random = random
        self.randomBytes = randomBytes
    }

    public var description: String { "ReaderRemoteHostSession(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public var connectionCount: Int { connections.count }

    public func state(of connection: Int) -> ConnectionState? { connections[connection]?.state }

    public func pairingID(of connection: Int) -> String? { connections[connection]?.pairingID }

    public var acceptedKeys: AcceptedKeys {
        var keys = pairings.pairings
        if let pairing = resumableProvisionalPairing { keys.append(pairing) }
        let allowsPIN = pairingWindowRemaining != nil && (keys.isEmpty || retryAfter == nil)
        return AcceptedKeys(pin: allowsPIN ? lastIssuedPIN : nil, pairings: keys)
    }

    public var provisionalConnectionID: Int? { provisional?.connection }
    public var firstResumeRemaining: TimeInterval? { remaining(until: provisional?.deadline) }

    private var resumableProvisionalPairing: ReaderRemotePairing? {
        firstResumeRemaining == nil ? nil : provisional?.pairing
    }

    // On expiry, call `closePairingWindow` and remove the PIN key from the listener.
    public var pairingWindowRemaining: TimeInterval? { remaining(until: pairingWindowEnds) }

    @discardableResult
    public mutating func openPairingWindow() -> [Int] {
        pairingWindowEnds = clock() + Self.pairingWindowDuration
        return rotatePIN()
    }

    @discardableResult
    public mutating func closePairingWindow() -> [Int] {
        guard pairingWindowEnds != nil || provisional != nil else { return [] }
        return invalidateWindowAndRetireHandshakes()
    }

    @discardableResult
    public mutating func revokePairing(_ id: String) -> [Int] {
        guard pairings.revoke(id) || provisional?.pairing.id == id else { return [] }
        let bound = connections.filter { $0.value.pairingID == id && $0.value.state == .authenticated }.keys
        for connection in bound { connections[connection]?.state = .closing }
        return (Array(bound) + invalidateWindowAndRetireHandshakes()).sorted()
    }

    @discardableResult
    public mutating func revokeAllPairings() -> [Int] {
        pairings.revokeAll()
        let bound = connections.filter { $0.value.state == .authenticated }.keys
        for connection in bound { connections[connection]?.state = .closing }
        return (Array(bound) + invalidateWindowAndRetireHandshakes()).sorted()
    }

    private mutating func invalidateWindowAndRetireHandshakes() -> [Int] {
        pairingWindowEnds = nil
        provisional = nil
        return retirePendingHandshakes()
    }

    public var lockoutRemaining: TimeInterval? { remaining(until: lockedUntil) }

    public var retryAfter: TimeInterval? {
        let rateLimit = recentHandshakes.count >= Self.maxHandshakesPerWindow
            ? remaining(until: recentHandshakes.first.map { $0.startedAt + Self.handshakeWindow }) : nil
        return [lockoutRemaining, remaining(until: throttledUntil), rateLimit].compactMap { $0 }.max()
    }

    // Drop rejected peers before starting TLS.
    public mutating func admit() -> Admission {
        let acceptsPIN = acceptedKeys.pin != nil
        return admit(acceptsPIN: acceptsPIN, source: nil, pinWithheldForCooldown: false)
    }

    public mutating func admit(acceptsPIN: Bool) -> Admission {
        admit(acceptsPIN: acceptsPIN, source: nil)
    }

    public mutating func admit(acceptsPIN: Bool, source: String?) -> Admission {
        let pinWithheldForCooldown = !acceptsPIN && pairingWindowRemaining != nil
        return admit(acceptsPIN: acceptsPIN, source: source, pinWithheldForCooldown: pinWithheldForCooldown)
    }

    public mutating func admit(acceptsPIN: Bool, source: String?, pinWithheldForCooldown: Bool) -> Admission {
        let sharedWait = lockoutRemaining.map(Admission.lockedOut)
            ?? remaining(until: throttledUntil).map(Admission.throttled)
        if let sharedWait,
           acceptsPIN || source == nil || (pairings.pairings.isEmpty && resumableProvisionalPairing == nil) {
            return sharedWait
        }
        // A cooldown listener can receive a callback after the wait that made it omit the PIN.
        let countsTowardSharedBackoff = sharedWait == nil && (acceptsPIN || !pinWithheldForCooldown)
        let now = clock()
        let backoffSource: String? = countsTowardSharedBackoff ? source : (source ?? "")
        sourceWaits = sourceWaits.filter { $0.value.deadline > now }
        if let backoffSource, let wait = sourceWaits[backoffSource] {
            let delay = wait.deadline - now
            return wait.isCredentialFailure ? .lockedOut(retryAfter: delay) : .throttled(retryAfter: delay)
        }
        guard connections.count < maxConnections else { return .tooManyConnections }
        let pending = connections.values.filter { $0.state.isPending }.count
        guard pending < ReaderRemoteProtocol.maxPendingHandshakes else { return .handshakeInProgress }
        recentHandshakes.removeAll { now - $0.startedAt >= Self.handshakeWindow }
        if recentHandshakes.count >= Self.maxHandshakesPerWindow, let oldest = recentHandshakes.first {
            return .throttled(retryAfter: oldest.startedAt + Self.handshakeWindow - now)
        }
        if let source {
            let starts = recentHandshakes.filter { $0.source == source }
            if starts.count >= Self.maxHandshakesPerSourcePerWindow, let oldest = starts.first {
                return .throttled(retryAfter: oldest.startedAt + Self.handshakeWindow - now)
            }
        }
        recentHandshakes.append((now, source))
        let id = nextConnectionID
        nextConnectionID += 1
        connections[id] = Connection(
            keyGeneration: keyGeneration, acceptsPIN: acceptsPIN, source: backoffSource,
            countsTowardSharedBackoff: countsTowardSharedBackoff
        )
        return .admitted(id)
    }

    @discardableResult
    public mutating func handshakeSucceeded(_ connection: Int) -> Bool {
        guard let entry = connections[connection], entry.state == .handshaking,
              entry.keyGeneration == keyGeneration else { return false }
        connections[connection]?.state = .awaitingHello
        return true
    }

    @discardableResult
    public mutating func handshakeRejected(_ connection: Int) -> Bool {
        guard let entry = connections[connection], entry.state == .handshaking else { return false }
        connections[connection]?.state = .closing
        guard entry.keyGeneration == keyGeneration else { return false }
        return credentialFailed(from: connection)
    }

    public mutating func handshakeAbandoned(_ connection: Int) {
        guard let entry = connections[connection], entry.state.isPending else { return }
        connections[connection]?.state = .closing
        let now = clock()
        if entry.countsTowardSharedBackoff {
            transportFailures += 1
            throttledUntil = now + Self.transportBackoff(afterFailures: transportFailures)
        }
        if let source = entry.source {
            let failures = (sourceTransportFailures[source]?.count ?? 0) + 1
            if failures == 1, sourceTransportFailures.count >= Self.maxHandshakesPerWindow,
               let oldest = sourceTransportFailures.min(by: { $0.value.lastFailure < $1.value.lastFailure }) {
                sourceTransportFailures[oldest.key] = nil
            }
            sourceTransportFailures[source] = (failures, now)
            let deadline = now + Self.transportBackoff(afterFailures: failures)
            sourceWaits[source] = SourceWait(deadline: deadline, isCredentialFailure: false)
        }
    }

    // Call only after the transport closes.
    public mutating func closeConnection(_ connection: Int) {
        handshakeAbandoned(connection)
        connections[connection] = nil
    }

    public mutating func drainAll() {
        provisional = nil
        for id in connections.keys { connections[id]?.state = .closing }
    }

    public mutating func resetLockout() {
        resetFailures()
        recentHandshakes.removeAll()
        sourceWaits.removeAll()
        sourceTransportFailures.removeAll()
    }

    @discardableResult
    public mutating func rotatePIN() -> [Int] {
        guard pairingWindowRemaining != nil else { return closePairingWindow() }
        provisional = nil
        var next: String
        repeat {
            let value = random(Self.pinSpace)
            guard (0..<Self.pinSpace).contains(value) else { return closePairingWindow() }
            let digits = String(value)
            next = String(repeating: "0", count: ReaderRemoteProtocol.pinLength - digits.count) + digits
        } while next == lastIssuedPIN
        lastIssuedPIN = next
        return retirePendingHandshakes()
    }

    public mutating func receive(
        _ data: Data, from connection: Int,
        verifyProof: (ReaderRemotePairingSecret, ReaderRemotePairingSecret) -> Bool = { _, _ in false },
        verifyPINProof: (String, ReaderRemotePairingSecret) -> Bool = { _, _ in false },
        derivePairing: (String, String, Data) -> ReaderRemotePairingExchange? = { _, _, _ in nil },
        persistPairings: (ReaderRemoteHostPairings) -> Bool = { _ in false },
        perform: (ReaderRemoteCommand) -> ReaderCommandOutcome, status: () -> ReaderRemoteStatus
    ) -> Response {
        guard var entry = connections[connection], entry.state == .awaitingHello || entry.state == .authenticated else {
            return Response(replies: [], closesConnection: true)
        }
        var response = Response(replies: [])
        guard data.count <= ReaderRemoteProtocol.maxReceiveBytes else {
            return closing(connection, response, with: .frameTooLarge)
        }
        var cursor = data.startIndex
        var frames = 0
        while true {
            let payload: Data
            do {
                guard let next = try entry.decoder.nextPayload(in: data, cursor: &cursor) else { break }
                payload = next
            } catch let error as ReaderRemoteFrameError {
                return closing(connection, response, with: error.code)
            } catch {
                return closing(connection, response, with: .malformedMessage)
            }
            guard frames < ReaderRemoteProtocol.maxFramesPerReceive else {
                return closing(connection, response, with: .frameTooLarge)
            }
            frames += 1
            guard let message = try? ReaderRemoteFraming.decode(ReaderRemoteClientMessage.self, from: payload) else {
                return closing(connection, response, with: .malformedMessage)
            }
            guard connections[connection]?.state == .authenticated else {
                if let pending = connections[connection]?.pending {
                    return confirm(message, from: connection, pending: pending, into: response)
                }
                let error = hello(
                    message, from: connection, into: &response,
                    verifyProof: verifyProof, verifyPINProof: verifyPINProof, derivePairing: derivePairing,
                    persistPairings: persistPairings, status: status
                )
                if let error { return closing(connection, response, with: error) }
                continue
            }
            switch message {
            case let .command(command):
                let outcome = perform(command)
                response.replies.append(.ack(command: command, outcome: outcome, status: status()))
            case .requestStatus:
                response.replies.append(.status(status()))
            case .pair, .pairV2, .confirmPairing, .resume:
                return closing(connection, response, with: .malformedMessage)
            }
        }
        connections[connection]?.decoder = entry.decoder
        return response
    }

    private mutating func hello(
        _ message: ReaderRemoteClientMessage, from connection: Int, into response: inout Response,
        verifyProof: (ReaderRemotePairingSecret, ReaderRemotePairingSecret) -> Bool,
        verifyPINProof: (String, ReaderRemotePairingSecret) -> Bool,
        derivePairing: (String, String, Data) -> ReaderRemotePairingExchange?,
        persistPairings: (ReaderRemoteHostPairings) -> Bool, status: () -> ReaderRemoteStatus
    ) -> ReaderRemoteErrorCode? {
        switch message {
        case .pair: return .unsupportedPairingVersion
        case let .pairV2(name, publicKey, proof):
            // Only the peer that knows the current PIN may pair while the window is open, so an
            // already-paired device cannot hijack the window to mint a shadow key.
            guard connections[connection]?.acceptsPIN == true, pairingWindowRemaining != nil else {
                return .pairingUnavailable
            }
            guard verifyPINProof(pin, proof) else {
                _ = credentialFailed(from: connection)
                return .pairingRejected
            }
            guard publicKey.count == ReaderRemoteProtocol.publicKeyLength else { return .malformedMessage }
            guard pairings.pairings.count < ReaderRemoteHostPairings.maxPairings,
                  let id = ReaderRemotePairing.makeID(randomBytes: randomBytes), pairings.pairing(id: id) == nil
            else { return .pairingUnavailable }
            guard let keys = derivePairing(pairings.hostID, id, publicKey),
                  keys.hostPublicKey.count == ReaderRemoteProtocol.publicKeyLength,
                  keys.clientConfirmation.count == ReaderRemotePairingSecret.byteCount,
                  keys.hostConfirmation.count == ReaderRemotePairingSecret.byteCount else { return .pairingRejected }
            // Built before the write: reading `date` inside the `connections` mutation is an overlapping access.
            let pending = PendingPairing(
                pairing: ReaderRemotePairing(id: id, name: name, pairedAt: date(), secret: keys.secret),
                clientConfirmation: keys.clientConfirmation, hostConfirmation: keys.hostConfirmation
            )
            connections[connection]?.pending = pending
            response.replies.append(.paired(.init(hostID: pairings.hostID, pairingID: id, hostPublicKey: keys.hostPublicKey)))
            return nil
        case let .resume(pairingID, proof):
            let stored = pairings.pairing(id: pairingID)
            guard let pairing = stored ?? resumableProvisionalPairing, pairing.id == pairingID,
                  verifyProof(pairing.secret, proof) else {
                _ = credentialFailed(from: connection)
                return .pairingRejected
            }
            if stored == nil {
                var next = pairings
                guard next.insertConfirmed(pairing), persistPairings(next) else { return .pairingUnavailable }
                pairings = next
                provisional = nil
                response.newlyPairedDevice = pairing.device
            }
            authenticate(connection, as: pairingID)
            response.replies.append(.status(status()))
            return nil
        case .confirmPairing, .command, .requestStatus:
            return .malformedMessage
        }
    }

    private mutating func confirm(
        _ message: ReaderRemoteClientMessage, from connection: Int, pending: PendingPairing, into response: Response
    ) -> Response {
        connections[connection]?.pending = nil
        guard pairingWindowRemaining != nil else { return closing(connection, response, with: .pairingUnavailable) }
        guard case let .confirmPairing(proof) = message else {
            return closing(connection, response, with: .malformedMessage)
        }
        guard ReaderRemotePairing.constantTimeEquals(pending.clientConfirmation, proof) else {
            _ = credentialFailed(from: connection)
            return closing(connection, response, with: .pairingRejected)
        }
        connections[connection]?.state = .closing
        closePairingWindow()
        provisional = (pending.pairing, connection, clock() + Self.firstResumeTimeout)
        resetFailures()
        var response = response
        response.replies.append(.pairingConfirmed(proof: pending.hostConfirmation))
        response.issuedPairingID = pending.pairing.id
        response.closesConnection = true
        return response
    }

    private mutating func authenticate(_ connection: Int, as pairingID: String) {
        connections[connection]?.state = .authenticated
        connections[connection]?.pairingID = pairingID
        if let source = connections[connection]?.source {
            sourceTransportFailures[source] = nil
        }
        if lockoutRemaining == nil {
            consecutiveFailures = 0
            lockedUntil = nil
        }
        if remaining(until: throttledUntil) == nil {
            transportFailures = 0
            throttledUntil = nil
        }
    }

    private mutating func resetFailures() {
        consecutiveFailures = 0
        transportFailures = 0
        lockedUntil = nil
        throttledUntil = nil
    }

    private mutating func closing(_ connection: Int, _ response: Response, with error: ReaderRemoteErrorCode) -> Response {
        connections[connection]?.state = .closing
        var response = response
        response.replies.append(.error(error))
        response.closesConnection = true
        return response
    }

    private mutating func credentialFailed(from connection: Int) -> Bool {
        guard let entry = connections[connection] else { return false }
        let failures = consecutiveFailures + 1
        let deadline = clock() + Self.backoff(afterFailures: failures)
        if let source = entry.source {
            sourceWaits[source] = SourceWait(deadline: deadline, isCredentialFailure: true)
        }
        guard entry.countsTowardSharedBackoff else { return false }
        consecutiveFailures = failures
        lockedUntil = deadline
        guard pairingWindowRemaining != nil, consecutiveFailures % ReaderRemoteProtocol.failuresPerPINRotation == 0 else { return false }
        rotatePIN()
        return true
    }

    private mutating func retirePendingHandshakes() -> [Int] {
        keyGeneration += 1
        let retired = connections.filter { $0.value.state.isPending }.keys.sorted()
        for id in retired {
            connections[id]?.state = .closing
            connections[id]?.pending = nil
        }
        return retired
    }

    public static func backoff(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(baseBackoff * pow(2, Double(min(failures - 1, 30))), maxBackoff)
    }

    public static func transportBackoff(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(baseTransportBackoff * pow(2, Double(min(failures - 1, 30))), maxTransportBackoff)
    }

    private func remaining(until deadline: TimeInterval?) -> TimeInterval? {
        guard let deadline else { return nil }
        let remaining = deadline - clock()
        return remaining > 0 ? remaining : nil
    }
}

private extension ReaderRemoteHostSession.ConnectionState {
    var isPending: Bool { self == .handshaking || self == .awaitingHello }
}

private extension ReaderRemoteFrameError {
    var code: ReaderRemoteErrorCode {
        switch self {
        case .tooLarge: return .frameTooLarge
        case .empty, .malformed: return .malformedMessage
        }
    }
}
