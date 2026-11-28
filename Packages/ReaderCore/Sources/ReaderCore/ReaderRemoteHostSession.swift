import Foundation

/// The reading device's side of the remote. A peer completes TLS with one of the keys in
/// `acceptedKeys` (its pairing key, or the PIN key while the pairing window is open), then
/// sends a hello naming that key: `pairV2` begins enrollment, `resume` is checked
/// against a committed or provisional key. This type decides which connections may start a handshake, what
/// a failed one costs, and which pairing each connection belongs to.
///
/// At most `maxConnections` connections hold a slot, from admission until their transport has
/// closed (`closeConnection`), and only `maxPendingHandshakes` of them may be mid-handshake
/// (TLS or hello). Two kinds of failed handshake are kept apart:
/// - credential failures (`handshakeRejected`, or a `resume` whose key does not match): a wrong
///   PIN or pairing key. These are counted across all connections (reconnecting does not reset
///   them); each starts an exponentially growing lockout, and every `failuresPerPINRotation`
///   consecutive ones replace the PIN.
/// - `handshakeAbandoned` (or a close before any verdict): the network failed or the peer
///   stalled; no key was checked. These only add a short, capped wait and never change the PIN.
/// Independently, at most `maxHandshakesPerWindow` handshakes start per `handshakeWindow`, which
/// bounds guessing even if a wrong key were not recognised as such.
/// Whenever a key stops being accepted (new PIN, pairing window closed, pairing revoked), every
/// handshake still running is retired; `handshakeSucceeded` and the hello refuse them.
public struct ReaderRemoteHostSession: Sendable {
    public enum ConnectionState: Equatable, Sendable {
        case handshaking
        /// TLS completed. Waiting for a hello or for proof of the proposed pairing key.
        case awaitingHello
        case authenticated
        /// Shutting down; still holds its slot until `closeConnection`.
        case closing
    }

    /// The keys a new connection may use: what the listener's TLS configuration holds.
    public struct AcceptedKeys: Equatable, Sendable {
        /// Only while the pairing window is open.
        public let pin: String?
        public let pairings: [ReaderRemotePairing]

        public var isEmpty: Bool { pin == nil && pairings.isEmpty }
    }

    public enum Admission: Equatable, Sendable {
        case admitted(Int)
        case tooManyConnections
        /// Another connection is still proving the PIN.
        case handshakeInProgress
        /// A recent wrong key; nothing is admitted for `retryAfter` seconds.
        case lockedOut(retryAfter: TimeInterval)
        /// Recent handshakes that failed without a verdict, or too many handshakes lately.
        case throttled(retryAfter: TimeInterval)
    }

    /// What to send back and whether the connection must close afterwards.
    public struct Response: Equatable, Sendable {
        public var replies: [ReaderRemoteHostMessage]
        public var closesConnection: Bool
        /// Identifies the provisional key the listener must accept before sending the host confirmation.
        public var issuedPairingID: String?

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
    /// How long the PIN key is accepted after the host's user asks to pair a new remote.
    public static let pairingWindowDuration: TimeInterval = 180
    /// Two minutes allow time for controller storage and Bonjour rediscovery after confirmation.
    public static let firstResumeTimeout: TimeInterval = 120
    private static let pinSpace = 10_000

    public let maxConnections: Int
    public var pin: String { pairingWindowRemaining == nil ? "" : lastIssuedPIN }
    // Retain the previous draw across window closure so the next window also rejects a repeat.
    private var lastIssuedPIN = ""
    public private(set) var pairings: ReaderRemoteHostPairings
    /// Consecutive wrong keys.
    public private(set) var consecutiveFailures = 0
    /// Consecutive handshakes that ended without a verdict on the key.
    public private(set) var transportFailures = 0
    private let clock: @Sendable () -> TimeInterval
    private let date: @Sendable () -> Date
    private let random: @Sendable (Int) -> Int
    private let randomBytes: @Sendable (Int) -> Data
    private var connections: [Int: Connection] = [:]
    private var nextConnectionID = 1
    /// Bumped whenever a key stops being accepted.
    private var keyGeneration = 0
    private var pairingWindowEnds: TimeInterval?
    private var provisional: (pairing: ReaderRemotePairing, connection: Int, deadline: TimeInterval)?
    private var lockedUntil: TimeInterval?
    private var throttledUntil: TimeInterval?
    /// Start times of handshakes within the last `handshakeWindow`.
    private var recentHandshakes: [TimeInterval] = []

    private struct Connection: Sendable {
        var state = ConnectionState.handshaking
        var decoder = ReaderRemoteFrameDecoder()
        /// The key set the handshake runs under.
        let keyGeneration: Int
        var pairingID: String?
        var pending: PendingPairing?
    }

    private struct PendingPairing: Sendable {
        let pairing: ReaderRemotePairing
        let clientConfirmation: Data
        let hostConfirmation: Data
    }

    /// - Parameters:
    ///   - pairings: The stored pairings and host ID.
    ///   - clock: Monotonic seconds, e.g. system uptime.
    ///   - date: Wall-clock time, stamped on new pairings.
    ///   - random: A uniformly random value in `0..<upperBound`; the default uses the system's secure generator.
    ///   - randomBytes: `count` secure random bytes, or fewer when the source failed.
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

    /// Connections holding a slot: handshaking, authenticated, or closing until their transport has closed.
    public var connectionCount: Int { connections.count }

    public func state(of connection: Int) -> ConnectionState? { connections[connection]?.state }

    /// The pairing an authenticated connection belongs to.
    public func pairingID(of connection: Int) -> String? { connections[connection]?.pairingID }

    public var acceptedKeys: AcceptedKeys {
        var keys = pairings.pairings
        if let pairing = resumableProvisionalPairing { keys.append(pairing) }
        return AcceptedKeys(pin: pairingWindowRemaining == nil ? nil : lastIssuedPIN, pairings: keys)
    }

    /// Identifies the enrollment even after its transport closes, so late callbacks can be ignored.
    public var provisionalConnectionID: Int? { provisional?.connection }
    public var firstResumeRemaining: TimeInterval? { remaining(until: provisional?.deadline) }

    private var resumableProvisionalPairing: ReaderRemotePairing? {
        firstResumeRemaining == nil ? nil : provisional?.pairing
    }

    /// Seconds left in the pairing window; nil when it is closed or has run out (the caller
    /// then calls `closePairingWindow`, so the listener drops the PIN key).
    public var pairingWindowRemaining: TimeInterval? { remaining(until: pairingWindowEnds) }

    /// Lets one new remote pair with the PIN for `pairingWindowDuration` seconds.
    @discardableResult
    public mutating func openPairingWindow() -> [Int] {
        pairingWindowEnds = clock() + Self.pairingWindowDuration
        return rotatePIN()
    }

    /// Stops accepting the PIN and any provisional key. Returns retired handshakes for the caller to close.
    @discardableResult
    public mutating func closePairingWindow() -> [Int] {
        guard pairingWindowEnds != nil || provisional != nil else { return [] }
        return invalidateWindowAndRetireHandshakes()
    }

    /// Unpairs a remote. Returns its live connections and the retired handshakes, for the
    /// caller to close.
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

    /// Seconds left of the lockout after a wrong key; nil when there is none.
    public var lockoutRemaining: TimeInterval? { remaining(until: lockedUntil) }

    /// Seconds until a connection is admitted again after wrong PINs or failed transports; nil
    /// when neither holds admission back.
    public var retryAfter: TimeInterval? {
        [lockoutRemaining, remaining(until: throttledUntil)].compactMap { $0 }.max()
    }

    /// Whether a new peer may start a handshake. A rejected one must be dropped without
    /// starting it, so it neither holds a slot nor gets to try a key.
    public mutating func admit() -> Admission {
        if let wait = lockoutRemaining { return .lockedOut(retryAfter: wait) }
        if let wait = remaining(until: throttledUntil) { return .throttled(retryAfter: wait) }
        guard connections.count < maxConnections else { return .tooManyConnections }
        let pending = connections.values.filter { $0.state.isPending }.count
        guard pending < ReaderRemoteProtocol.maxPendingHandshakes else { return .handshakeInProgress }
        let now = clock()
        recentHandshakes.removeAll { now - $0 >= Self.handshakeWindow }
        if recentHandshakes.count >= Self.maxHandshakesPerWindow, let oldest = recentHandshakes.first {
            return .throttled(retryAfter: oldest + Self.handshakeWindow - now)
        }
        recentHandshakes.append(now)
        let id = nextConnectionID
        nextConnectionID += 1
        connections[id] = Connection(keyGeneration: keyGeneration)
        return .admitted(id)
    }

    /// TLS completed; the connection now waits for its hello. Returns false, and grants
    /// nothing, when the handshake is no longer current (a key it may have used stopped being
    /// accepted, or the host shut it down); the caller closes it.
    @discardableResult
    public mutating func handshakeSucceeded(_ connection: Int) -> Bool {
        guard let entry = connections[connection], entry.state == .handshaking,
              entry.keyGeneration == keyGeneration else { return false }
        connections[connection]?.state = .awaitingHello
        return true
    }

    /// TLS rejected the peer's key: a wrong PIN or pairing key. Returns true when this failure
    /// replaced the PIN.
    @discardableResult
    public mutating func handshakeRejected(_ connection: Int) -> Bool {
        guard let entry = connections[connection], entry.state == .handshaking else { return false }
        connections[connection]?.state = .closing
        // A handshake under retired keys says nothing about the current ones.
        guard entry.keyGeneration == keyGeneration else { return false }
        return credentialFailed()
    }

    /// The handshake ended without a verdict on the key (network failure, timeout, a peer that
    /// went away): a short, capped wait, and the PIN stays.
    public mutating func handshakeAbandoned(_ connection: Int) {
        guard connections[connection]?.state.isPending == true else { return }
        connections[connection]?.state = .closing
        transportFailures += 1
        throttledUntil = clock() + Self.transportBackoff(afterFailures: transportFailures)
    }

    /// Frees the slot once the connection's transport has closed. A handshake still running
    /// without a verdict counts as abandoned.
    public mutating func closeConnection(_ connection: Int) {
        handshakeAbandoned(connection)
        connections[connection] = nil
    }

    /// The host is shutting every connection down: nothing counts as a failure, and every slot
    /// stays taken until `closeConnection` reports its transport closed.
    public mutating func drainAll() {
        provisional = nil
        for id in connections.keys { connections[id]?.state = .closing }
    }

    /// Clears wrong-key and transport waits, e.g. when the host's user makes a new PIN.
    public mutating func resetLockout() {
        consecutiveFailures = 0
        transportFailures = 0
        lockedUntil = nil
        throttledUntil = nil
        recentHandshakes.removeAll()
    }

    /// A new PIN, always different from the current one. Authenticated connections and committed pairings
    /// stay; the handshakes still running are retired and returned, for the caller to close.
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

    /// Bytes received after TLS completed. The first frame must be the hello; a framing or
    /// decoding error, a hello that does not check out, or anything else answers with an error
    /// and asks to close the connection; its slot stays taken until `closeConnection`.
    /// Supply persistent storage through `persistPairings` to commit before granting reader access.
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
        let payloads: [Data]
        do {
            payloads = try entry.decoder.append(data)
        } catch let error as ReaderRemoteFrameError {
            entry.state = .closing
            connections[connection] = entry
            return Response(replies: [.error(error.code)], closesConnection: true)
        } catch {
            connections[connection]?.state = .closing
            return Response(replies: [.error(.malformedMessage)], closesConnection: true)
        }
        connections[connection] = entry
        var response = Response(replies: [])
        for payload in payloads {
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
        return response
    }

    /// Handles the first frame after TLS. A v2 PIN hello leaves the connection pending until confirmation.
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
            guard pairingWindowRemaining != nil else { return .pairingUnavailable }
            guard verifyPINProof(pin, proof) else {
                _ = credentialFailed()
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
                // The peer holds some accepted key but not this pairing's: a wrong key.
                _ = credentialFailed()
                return .pairingRejected
            }
            if stored == nil {
                var next = pairings
                guard next.insertConfirmed(pairing), persistPairings(next) else { return .pairingUnavailable }
                pairings = next
                provisional = nil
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
            _ = credentialFailed()
            return closing(connection, response, with: .pairingRejected)
        }
        // A PIN-keyed connection never gains reader access, including for pipelined frames.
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
        resetFailures()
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

    /// Counts a wrong key. Returns true when it replaced the PIN.
    private mutating func credentialFailed() -> Bool {
        consecutiveFailures += 1
        lockedUntil = clock() + Self.backoff(afterFailures: consecutiveFailures)
        guard pairingWindowRemaining != nil, consecutiveFailures % ReaderRemoteProtocol.failuresPerPINRotation == 0 else { return false }
        rotatePIN()
        return true
    }

    /// Marks every handshake still running (TLS or hello) as closing, so none completes under a
    /// key that is no longer accepted.
    private mutating func retirePendingHandshakes() -> [Int] {
        keyGeneration += 1
        let retired = connections.filter { $0.value.state.isPending }.keys.sorted()
        for id in retired {
            connections[id]?.state = .closing
            connections[id]?.pending = nil
        }
        return retired
    }

    /// 1, 2, 4, … seconds after the first, second, third failure, at most `maxBackoff`.
    public static func backoff(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(baseBackoff * pow(2, Double(min(failures - 1, 30))), maxBackoff)
    }

    /// 0.5, 1, 2, … seconds after consecutive handshakes without a verdict, at most `maxTransportBackoff`.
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
