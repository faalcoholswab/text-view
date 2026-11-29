import Foundation

/// The reading device's side of the remote. A peer completes TLS with one of the keys in
/// `acceptedKeys` (its pairing key, or the PIN key while the pairing window is open), then
/// sends a hello naming that key: `pairV2` begins enrollment, `resume` is checked
/// against a committed or provisional key. This type decides which connections may start a handshake, what
/// a failed one costs, and which pairing each connection belongs to.
///
/// At most `maxConnections` connections hold a slot, from admission until their transport has
/// closed (`closeConnection`), and only `maxPendingHandshakes` of them may be mid-handshake
/// (TLS or hello). A listener offering the PIN enforces shared waits. A pairing-only listener can
/// admit a known network source under its own waits. Both also enforce rolling start limits.
/// Two kinds of handshake failure are kept apart:
/// - credential failures (`handshakeRejected` or a failed proof): each starts an exponentially
///   growing lockout, and every `failuresPerPINRotation` consecutive ones replace an active PIN.
/// - `handshakeAbandoned` (or a close before any verdict): the network failed or the peer
///   stalled; no key was checked. These only add a short, capped wait and never change the PIN.
/// At most `maxHandshakesPerWindow` attempts start per `handshakeWindow`, with a smaller
/// allowance per known network source.
/// Whenever a key stops being accepted (new PIN, pairing window closed, pairing revoked), every
/// handshake still running is retired; `handshakeSucceeded` and the hello refuse them.
public struct ReaderRemoteHostSession: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public enum ConnectionState: Equatable, Sendable {
        case handshaking
        /// TLS completed. Waiting for a hello or for proof of the proposed pairing key.
        case awaitingHello
        case authenticated
        /// Shutting down; still holds its slot until `closeConnection`.
        case closing
    }

    /// The keys a new connection may use: what the listener's TLS configuration holds.
    public struct AcceptedKeys: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        /// Only while the pairing window is open.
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
        /// Another connection is still completing a handshake.
        case handshakeInProgress
        /// A recent wrong key; admission waits for `retryAfter` seconds.
        case lockedOut(retryAfter: TimeInterval)
        /// Admission waits after transport failures or too many recent attempts.
        case throttled(retryAfter: TimeInterval)
    }

    /// What to send back and whether the connection must close afterwards.
    public struct Response: Equatable, Sendable {
        public var replies: [ReaderRemoteHostMessage]
        public var closesConnection: Bool
        /// Identifies the provisional key the listener must accept before sending the host confirmation.
        public var issuedPairingID: String?
        /// The device whose first resume committed its pairing to storage.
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
    /// Consecutive credential failures.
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
        /// The key set the handshake runs under.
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

    public var description: String { "ReaderRemoteHostSession(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    /// Connections holding a slot: handshaking, authenticated, or closing until their transport has closed.
    public var connectionCount: Int { connections.count }

    public func state(of connection: Int) -> ConnectionState? { connections[connection]?.state }

    /// The pairing an authenticated connection belongs to.
    public func pairingID(of connection: Int) -> String? { connections[connection]?.pairingID }

    public var acceptedKeys: AcceptedKeys {
        var keys = pairings.pairings
        if let pairing = resumableProvisionalPairing { keys.append(pairing) }
        // A PIN-only listener can stay advertised while admission enforces the wait.
        let allowsPIN = pairingWindowRemaining != nil && (keys.isEmpty || retryAfter == nil)
        return AcceptedKeys(pin: allowsPIN ? lastIssuedPIN : nil, pairings: keys)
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

    /// Seconds left of the shared lockout after a wrong key.
    public var lockoutRemaining: TimeInterval? { remaining(until: lockedUntil) }

    /// Seconds until PIN attempts can resume after failure or rate limiting.
    public var retryAfter: TimeInterval? {
        let rateLimit = recentHandshakes.count >= Self.maxHandshakesPerWindow
            ? remaining(until: recentHandshakes.first.map { $0.startedAt + Self.handshakeWindow }) : nil
        return [lockoutRemaining, remaining(until: throttledUntil), rateLimit].compactMap { $0 }.max()
    }

    /// Admission without a listener configuration uses shared backoff. A rejected peer must be dropped without
    /// starting it, so it neither holds a slot nor gets to try a key.
    public mutating func admit() -> Admission {
        let acceptsPIN = acceptedKeys.pin != nil
        return admit(acceptsPIN: acceptsPIN, source: nil, pinWithheldForCooldown: false)
    }

    /// Use the PIN configuration of the listener that owns this connection.
    public mutating func admit(acceptsPIN: Bool) -> Admission {
        admit(acceptsPIN: acceptsPIN, source: nil)
    }

    /// A stable network address lets a pairing-only listener apply failure waits per source.
    public mutating func admit(acceptsPIN: Bool, source: String?) -> Admission {
        let pinWithheldForCooldown = !acceptsPIN && pairingWindowRemaining != nil
        return admit(acceptsPIN: acceptsPIN, source: source, pinWithheldForCooldown: pinWithheldForCooldown)
    }

    /// Supply the cooldown state from when the listener's key table was configured.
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
        // Pairing-only peers without a source address share a local wait.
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

    /// TLS rejected the peer's key. Returns true when the failure replaced the PIN.
    @discardableResult
    public mutating func handshakeRejected(_ connection: Int) -> Bool {
        guard let entry = connections[connection], entry.state == .handshaking else { return false }
        connections[connection]?.state = .closing
        guard entry.keyGeneration == keyGeneration else { return false }
        return credentialFailed(from: connection)
    }

    /// The handshake ended without a verdict on the key. Retries wait briefly, and the PIN stays.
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
            // Bound retained streaks independently of active waits, which must run to completion.
            if failures == 1, sourceTransportFailures.count >= Self.maxHandshakesPerWindow,
               let oldest = sourceTransportFailures.min(by: { $0.value.lastFailure < $1.value.lastFailure }) {
                sourceTransportFailures[oldest.key] = nil
            }
            sourceTransportFailures[source] = (failures, now)
            let deadline = now + Self.transportBackoff(afterFailures: failures)
            sourceWaits[source] = SourceWait(deadline: deadline, isCredentialFailure: false)
        }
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
        resetFailures()
        recentHandshakes.removeAll()
        sourceWaits.removeAll()
        sourceTransportFailures.removeAll()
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
        if let source = connections[connection]?.source {
            sourceTransportFailures[source] = nil
        }
        // A reconnect can succeed while another source's wait is still active.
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

    /// Counts a wrong key. Returns true when it replaced the PIN.
    private mutating func credentialFailed(from connection: Int) -> Bool {
        guard let entry = connections[connection] else { return false }
        let failures = consecutiveFailures + 1
        let deadline = clock() + Self.backoff(afterFailures: failures)
        if let source = entry.source {
            sourceWaits[source] = SourceWait(deadline: deadline, isCredentialFailure: true)
        }
        // An attempt admitted during a shared wait only changes its source's backoff.
        guard entry.countsTowardSharedBackoff else { return false }
        consecutiveFailures = failures
        lockedUntil = deadline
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
