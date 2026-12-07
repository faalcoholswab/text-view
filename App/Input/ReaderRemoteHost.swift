import CryptoKit
import Foundation
import Network
import Observation
import ReaderCore
import Security

@MainActor
@Observable
final class ReaderRemoteHost {
    static let shared = ReaderRemoteHost()

    enum State: Equatable {
        case off, waitingForPairing, starting, advertising
        case waiting
        case failed
    }

    private static let handshakeTimeout: Duration = .seconds(10)
    private(set) var state = State.off
    private var displayedPIN = ""
    var pin: String { displayedPIN.isEmpty || session.pairingWindowRemaining == nil ? "" : displayedPIN }
    private(set) var connectedRemotes = 0
    private(set) var wakeActivityRevision: UInt = 0
    @ObservationIgnored private(set) var lastRemoteStatusUptime: TimeInterval?
    private(set) var failedAttempts = 0
    private(set) var hostID: String?
    private(set) var pairedDevices: [ReaderRemotePairedDevice] = []
    private(set) var pairingNotices: [ReaderRemotePairedDevice] = []
    private(set) var isPairingOpen = false
    private(set) var pairingStorageFailed = false

    private struct PendingPairingReply {
        let id: Int
        let connection: NWConnection
        let replies: [ReaderRemoteHostMessage]
        var isSending = false
    }

    @ObservationIgnored private var session: ReaderRemoteHostSession
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var listenerAcceptsPIN = false
    @ObservationIgnored private var enrollmentTimer: Task<Void, Never>?
    @ObservationIgnored private var pairingTimer: Task<Void, Never>?
    @ObservationIgnored private var connections: [Int: NWConnection] = [:]
    @ObservationIgnored private var pendingPairingReply: PendingPairingReply?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var listenerGeneration = 0

    private init() {
        let saved = try? ReaderRemotePairingKeychain.loadHost()
        let session = Self.makeSession(saved ?? ReaderRemoteHostPairings(hostID: ""))
        self.session = session
        hostID = saved?.hostID
        pairedDevices = saved?.devices ?? []
        pairingStorageFailed = saved == nil
    }

    private static func makeSession(_ pairings: ReaderRemoteHostPairings) -> ReaderRemoteHostSession {
        ReaderRemoteHostSession(
            pairings: pairings,
            clock: { ProcessInfo.processInfo.systemUptime },
            randomBytes: { ReaderRemotePairingKeychain.randomBytes($0) }
        )
    }

    func update(_ policy: ReaderRemoteLifetimePolicy) {
        if policy.keepsHostAlive {
            if !running { start() }
        } else if running || state != .off {
            stop(notifyingPaired: policy.hostingAllowed ? nil : .pairingUnavailable)
        }
    }

    func openPairing() {
        guard running, pairedDevices.count < ReaderRemoteHostPairings.maxPairings else { return }
        finishPairingWindow()
        session.resetLockout()
        cancel(session.openPairingWindow())
        updatePIN()
        guard running, isPairingOpen else { return }
        pairingTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(ReaderRemoteHostSession.pairingWindowDuration)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.closePairing()
        }
    }

    func closePairing() {
        guard isPairingOpen || session.provisionalConnectionID != nil else { return }
        finishPairingWindow()
        cancel(session.closePairingWindow())
        if running { startListener() }
    }

    func rotatePIN() {
        session.resetLockout()
        failedAttempts = 0
        guard isPairingOpen || session.provisionalConnectionID != nil else { return }
        cancel(session.rotatePIN())
        updatePIN()
    }

    func dismissPairingNotice(_ id: String) {
        pairingNotices.removeAll { $0.id == id }
    }

    @discardableResult
    func revoke(_ id: String) -> Bool {
        var next = session.pairings
        guard next.revoke(id), save(next) else { return false }
        cancel(session.revokePairing(id), notifyingPaired: .pairingRejected)
        finishPairingWindow()
        pairingsChanged()
        return true
    }

    func revokeAll() {
        guard hostID != nil else { return }
        var next = session.pairings
        next.revokeAll()
        guard save(next) else { return }
        cancel(session.revokeAllPairings(), notifyingPaired: .pairingRejected)
        finishPairingWindow()
        pairingsChanged()
    }

    private func discardProvisionalPairing(from id: Int) {
        guard session.provisionalConnectionID == id else { return }
        closePairing()
    }

    private func finishPairingWindow() {
        displayedPIN = ""
        isPairingOpen = false
        pairingTimer?.cancel()
        pairingTimer = nil
        pendingPairingReply?.connection.cancel()
        pendingPairingReply = nil
    }

    private func save(_ pairings: ReaderRemoteHostPairings) -> Bool {
        do {
            try ReaderRemotePairingKeychain.save(pairings, account: .host)
            pairingStorageFailed = false
            return true
        } catch {
            pairingStorageFailed = true
            return false
        }
    }

    private func pairingsChanged() {
        pairedDevices = session.pairings.devices
        updateConnectedRemotes()
        if running { startListener() }
    }

    private func cancel(_ ids: [Int], notifyingPaired reason: ReaderRemoteErrorCode? = nil) {
        for id in ids {
            guard let connection = connections[id] else { continue }
            if let reason, session.pairingID(of: id) != nil {
                send([.error(reason)], on: connection, thenClose: true)
            } else {
                connection.cancel()
            }
        }
    }

    private func updatePIN() {
        let next = session.pin
        if next.isEmpty {
            cancel(session.closePairingWindow())
            finishPairingWindow()
        } else {
            displayedPIN = next
            isPairingOpen = true
        }
        failedAttempts = session.consecutiveFailures
        if running { startListener() }
    }

    private func start() {
        if hostID == nil {
            guard let saved = try? ReaderRemotePairingKeychain.loadHost() else {
                fail()
                return
            }
            session = Self.makeSession(saved)
            hostID = saved.hostID
            pairedDevices = saved.devices
            pairingStorageFailed = false
        }
        running = true
        startListener()
    }

    private func startListener() {
        listener?.cancel()
        listener = nil
        listenerGeneration += 1
        let current = listenerGeneration
        let keys = session.acceptedKeys
        let acceptsPIN = keys.pin != nil
        let pinWithheldForCooldown = !acceptsPIN && !session.pin.isEmpty
        listenerAcceptsPIN = acceptsPIN
        enrollmentTimer?.cancel()
        enrollmentTimer = nil
        if pinWithheldForCooldown {
            let remaining = session.retryAfter ?? 0
            enrollmentTimer = Task { [weak self] in
                var delay = remaining
                while true {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    guard let self, self.running, self.listenerGeneration == current, !self.session.pin.isEmpty else { return }
                    if self.session.acceptedKeys.pin != nil {
                        self.startListener()
                        return
                    }
                    delay = self.session.retryAfter ?? 0
                }
            }
        }
        guard !keys.isEmpty else {
            state = .waitingForPairing
            return
        }
        guard let parameters = ReaderRemoteTLS.hostParameters(keys: keys),
              let listener = try? NWListener(using: parameters) else {
            fail()
            return
        }
        listener.service = NWListener.Service(
            type: ReaderRemoteProtocol.serviceType,
            txtRecord: NWTXTRecord([
                ReaderRemoteProtocol.hostIDTXTKey: session.pairings.hostID,
                ReaderRemoteProtocol.versionTXTKey: String(ReaderRemoteProtocol.pairingVersion),
            ])
        )
        self.listener = listener
        state = .starting
        // Every listener and connection callback runs on the main queue given to start().
        listener.stateUpdateHandler = { @Sendable [weak self] state in
            MainActor.assumeIsolated { self?.listenerChanged(state, generation: current) }
        }
        listener.newConnectionHandler = { @Sendable [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.running, self.listenerGeneration == current else {
                    connection.cancel()
                    return
                }
                self.accept(connection, acceptsPIN: acceptsPIN, pinWithheldForCooldown: pinWithheldForCooldown)
            }
        }
        listener.start(queue: .main)
    }

    private func stop(notifyingPaired reason: ReaderRemoteErrorCode? = nil) {
        listenerGeneration += 1
        running = false
        listener?.cancel()
        listener = nil
        enrollmentTimer?.cancel()
        enrollmentTimer = nil
        finishPairingWindow()
        session.closePairingWindow()
        session.drainAll()
        cancel(Array(connections.keys), notifyingPaired: reason)
        updateConnectedRemotes()
        state = .off
    }

    private func fail() {
        stop()
        state = .failed
    }

    private func listenerChanged(_ newState: NWListener.State, generation current: Int) {
        guard current == listenerGeneration else { return }
        switch newState {
        case .ready:
            state = .advertising
            if let item = pendingPairingReply, !item.isSending {
                guard let remaining = session.firstResumeRemaining else {
                    discardProvisionalPairing(from: item.id)
                    return
                }
                pendingPairingReply?.isSending = true
                let id = item.id
                pairingTimer?.cancel()
                pairingTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                    self?.discardProvisionalPairing(from: id)
                }
                send(item.replies, on: item.connection, thenClose: true, confirmationFrom: item.id)
            }
        case .waiting: state = .waiting
        case .failed: fail()
        default: break
        }
    }

    private func accept(_ connection: NWConnection, acceptsPIN: Bool, pinWithheldForCooldown: Bool) {
        if (isPairingOpen && session.pairingWindowRemaining == nil)
            || (session.provisionalConnectionID != nil && session.firstResumeRemaining == nil) {
            closePairing()
            connection.cancel()
            return
        }
        let source: String?
        if case let .hostPort(host, _) = connection.endpoint {
            source = String(describing: host)
        } else {
            source = nil
        }
        guard case let .admitted(id) = session.admit(
            acceptsPIN: acceptsPIN, source: source, pinWithheldForCooldown: pinWithheldForCooldown
        ) else {
            connection.cancel()
            return
        }
        connections[id] = connection
        connection.stateUpdateHandler = { @Sendable [weak self] state in
            MainActor.assumeIsolated { self?.connectionChanged(state, id: id) }
        }
        connection.start(queue: .main)
        Task { [weak self] in
            try? await Task.sleep(for: Self.handshakeTimeout)
            guard let self, self.connections[id] === connection,
                  let state = self.session.state(of: id), state == .handshaking || state == .awaitingHello else { return }
            self.session.handshakeAbandoned(id)
            self.refreshListenerPIN()
            connection.cancel()
        }
        refreshListenerPIN()
    }

    private func refreshListenerPIN() {
        if running, listenerAcceptsPIN != (session.acceptedKeys.pin != nil) { startListener() }
    }

    private func connectionChanged(_ state: NWConnection.State, id: Int) {
        guard let connection = connections[id] else { return }
        switch state {
        case .ready:
            guard ReaderRemoteTLS.usesPSK(connection), session.handshakeSucceeded(id) else {
                connection.cancel()
                return
            }
            receive(on: connection, id: id)
        case let .waiting(error), let .failed(error):
            if ReaderRemoteTLS.credentialRejected(error) {
                if session.handshakeRejected(id) { updatePIN() }
                failedAttempts = session.consecutiveFailures
            } else {
                session.handshakeAbandoned(id)
            }
            refreshListenerPIN()
            connection.cancel()
        case .cancelled:
            connections[id] = nil
            session.closeConnection(id)
            if let item = pendingPairingReply, item.id == id {
                pendingPairingReply = nil
                if !item.isSending { discardProvisionalPairing(from: id) }
            }
            updateConnectedRemotes()
            refreshListenerPIN()
        default:
            break
        }
    }

    private func updateConnectedRemotes() {
        let count = connections.keys.filter { session.state(of: $0) == .authenticated }.count
        if count != connectedRemotes { connectedRemotes = count }
        if count == 0, lastRemoteStatusUptime != nil {
            lastRemoteStatusUptime = nil
            wakeActivityRevision &+= 1
        }
    }

    private func noteRemoteStatus() {
        let now = ProcessInfo.processInfo.systemUptime
        let wasIdle = lastRemoteStatusUptime.map {
            ReaderRemoteLifetimePolicy.remoteStatusRemaining(since: $0, at: now) == 0
        } ?? true
        lastRemoteStatusUptime = now
        if wasIdle { wakeActivityRevision &+= 1 }
    }

    private func receive(on connection: NWConnection, id: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: ReaderRemoteProtocol.maxReceiveBytes) { @Sendable [weak self] data, _, complete, error in
            let failed = error != nil
            MainActor.assumeIsolated {
                guard let self, self.connections[id] === connection,
                      let state = self.session.state(of: id), state == .awaitingHello || state == .authenticated else { return }
                if let data, !data.isEmpty, !self.handle(data, from: id, on: connection) { return }
                if complete || failed {
                    connection.cancel()
                } else {
                    self.receive(on: connection, id: id)
                }
            }
        }
    }

    private func handle(_ data: Data, from id: Int, on connection: NWConnection) -> Bool {
        let center = ReaderCommandCenter.shared
        let awaitingHello = session.state(of: id) == .awaitingHello
        let binding = awaitingHello ? ReaderRemoteTLS.channelBinding(for: connection) : nil
        let previousPIN = session.pin
        let response = session.receive(
            data, from: id,
            verifyProof: { key, proof in
                guard let binding, let expected = ReaderRemoteTLS.proof(key: key, channelBinding: binding) else { return false }
                return expected == proof
            },
            verifyPINProof: { pin, proof in
                guard let binding, let secret = ReaderRemoteTLS.pinSecret(pin),
                      let expected = ReaderRemoteTLS.proof(key: secret, channelBinding: binding) else { return false }
                return expected == proof
            },
            derivePairing: { hostID, pairingID, clientPublicKey in
                guard let binding else { return nil }
                return ReaderRemoteTLS.pairingExchange(
                    role: .host, privateKey: .init(), peerPublicKey: clientPublicKey,
                    hostID: hostID, pairingID: pairingID, channelBinding: binding
                )
            },
            persistPairings: { self.save($0) },
            perform: { center.perform($0, source: .bonjourRemote) },
            status: { center.statusForExternalConsumer() }
        )
        failedAttempts = session.consecutiveFailures
        updateConnectedRemotes()
        if !response.closesConnection, session.state(of: id) == .authenticated {
            for case .status in response.replies {
                noteRemoteStatus()
                break
            }
        }
        if response.issuedPairingID != nil {
            finishPairingWindow()
            pendingPairingReply = PendingPairingReply(id: id, connection: connection, replies: response.replies)
            startListener()
            guard running else { return false }
            pairingTimer = Task { [weak self] in
                do { try await Task.sleep(for: Self.handshakeTimeout) } catch { return }
                guard let self, let item = self.pendingPairingReply, item.id == id, !item.isSending else { return }
                self.pendingPairingReply = nil
                self.discardProvisionalPairing(from: id)
                self.send([.error(.pairingUnavailable)], on: item.connection, thenClose: true)
            }
            return false
        }
        if let device = response.newlyPairedDevice {
            finishPairingWindow()
            pairedDevices = session.pairings.devices
            pairingNotices.append(device)
        } else if previousPIN != session.pin {
            updatePIN()
        }
        send(response.replies, on: connection, thenClose: response.closesConnection)
        if awaitingHello { refreshListenerPIN() }
        return !response.closesConnection
    }

    private func send(
        _ replies: [ReaderRemoteHostMessage], on connection: NWConnection, thenClose: Bool, confirmationFrom id: Int? = nil
    ) {
        var data = Data()
        for reply in replies {
            if let frame = try? ReaderRemoteFraming.frame(reply) {
                data.append(frame)
            } else if let id {
                discardProvisionalPairing(from: id)
                connection.cancel()
                return
            }
        }
        guard !data.isEmpty else {
            if thenClose { connection.cancel() }
            return
        }
        connection.send(content: data, completion: .contentProcessed { @Sendable [weak self] error in
            MainActor.assumeIsolated {
                if error != nil, let id { self?.discardProvisionalPairing(from: id) }
                if thenClose { connection.cancel() }
            }
        })
    }
}
