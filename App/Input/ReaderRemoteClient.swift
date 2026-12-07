import CryptoKit
import Foundation
import Network
import Observation
import ReaderCore
import UIKit

@MainActor
@Observable
final class ReaderRemoteClient {
    struct Peer: Identifiable, Hashable {
        let name: String
        let endpoint: NWEndpoint
        let hostID: String
        let pairingVersion: String?
        var id: NWEndpoint { endpoint }
    }

    enum Phase: Equatable {
        case browsing, needsPIN, needsReconnect, connecting, connected
    }

    private enum Credential {
        case pin(ReaderRemotePairingSecret, Curve25519.KeyAgreement.PrivateKey)
        case confirming(ReaderRemotePairingGrant, ReaderRemotePairingExchange)
        case paired(ReaderRemotePairing)
    }

    private static let connectionTimeout: Duration = .seconds(12)
    private static let receiveChunk = 8 * 1024

    private(set) var peers: [Peer] = []
    private(set) var phase = Phase.browsing
    private(set) var peer: Peer?
    private(set) var status: ReaderRemoteStatus?
    private(set) var lastOutcome: ReaderCommandOutcome?
    private(set) var message: String?
    private(set) var browseFailed = false

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var decoder = ReaderRemoteFrameDecoder()
    @ObservationIgnored private var browseGeneration = 0
    @ObservationIgnored private var connectionGeneration = 0
    @ObservationIgnored private var statusPolling: Task<Void, Never>?
    @ObservationIgnored private var connectionTimer: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectBackoff = ReaderRemoteLifetimePolicy.ReconnectBackoff()
    @ObservationIgnored private var resumesAutomatically = false
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private var lastStatusUptime: TimeInterval?
    @ObservationIgnored private var credential: Credential?
    @ObservationIgnored private var tlsReady = false

    func updateScene(_ scene: ReaderRemoteLifetimePolicy.Scene) {
        switch scene {
        case .active:
            guard !isForeground else { return }
            isForeground = true
            startBrowsing()
            attemptAutomaticReconnect()
        case .inactive:
            break
        case .background:
            isForeground = false
            cancelReconnect()
            stopBrowsing()
            if connection != nil {
                closeConnection()
                phase = resumesAutomatically ? .needsReconnect : .needsPIN
            }
        }
    }

    func startBrowsing() {
        stopBrowsing()
        browseFailed = false
        if phase == .browsing { message = nil }
        _ = try? ReaderRemotePairingKeychain.loadController()
        browseGeneration += 1
        let current = browseGeneration
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: ReaderRemoteProtocol.serviceType, domain: nil), using: parameters)
        self.browser = browser
        // Both callbacks run on the main queue given to start().
        browser.stateUpdateHandler = { @Sendable [weak self] state in
            MainActor.assumeIsolated { self?.browserChanged(state, generation: current) }
        }
        browser.browseResultsChangedHandler = { @Sendable [weak self] results, _ in
            let found = results.compactMap { result -> Peer? in
                guard case let .service(name, _, _, _) = result.endpoint,
                      case let .bonjour(record) = result.metadata,
                      let hostID = record[ReaderRemoteProtocol.hostIDTXTKey],
                      ReaderRemotePairing.isValidID(hostID) else { return nil }
                return Peer(
                    name: name, endpoint: result.endpoint, hostID: hostID,
                    pairingVersion: record[ReaderRemoteProtocol.versionTXTKey]
                )
            }
            MainActor.assumeIsolated {
                guard let self, self.browseGeneration == current else { return }
                let own = ReaderRemoteHost.shared.hostID
                self.peers = Set(found).filter { $0.hostID != own }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        isForeground = false
        resetReconnect()
        stopBrowsing()
        closeConnection()
        peer = nil
        phase = .browsing
    }

    func select(_ peer: Peer) {
        resetReconnect()
        closeConnection()
        self.peer = peer
        message = nil
        connectIfPaired(to: peer)
    }

    func deselect() {
        resetReconnect()
        closeConnection()
        peer = nil
        message = nil
        phase = .browsing
    }

    func submit(pin: String) {
        let digits = String(pin.filter { $0.isASCII && $0.isNumber })
        guard phase == .needsPIN, let selected = peer, digits.count == ReaderRemoteProtocol.pinLength else { return }
        let peer = rediscovered(selected) ?? selected
        guard checkPairingVersion(of: peer) else { return }
        guard let secret = ReaderRemoteTLS.pinSecret(digits),
              let parameters = ReaderRemoteTLS.clientParameters(pin: digits) else {
            message = String(localized: "보안 연결을 준비하지 못했어요.")
            return
        }
        connect(to: peer, using: parameters, credential: .pin(secret, .init()))
    }

    func reconnect() {
        guard phase == .needsReconnect else { return }
        cancelReconnect()
        reconnectBackoff = .init()
        resumesAutomatically = true
        attemptAutomaticReconnect()
    }

    func repair() {
        guard phase == .needsReconnect, let selected = peer else { return }
        resetReconnect()
        let peer = rediscovered(selected) ?? selected
        guard checkPairingVersion(of: peer) else { return }
        self.peer = peer
        do {
            var saved = try ReaderRemotePairingKeychain.loadController()
            saved.forget(host: peer.hostID)
            try ReaderRemotePairingKeychain.save(saved, account: .controller)
            message = nil
            phase = .needsPIN
        } catch {
            message = String(localized: "저장된 페어링을 지우지 못했어요. 잠시 뒤 다시 시도해 주세요.")
        }
    }

    func send(_ command: ReaderRemoteCommand) {
        guard phase == .connected else { return }
        send(.command(command))
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func resetReconnect() {
        cancelReconnect()
        reconnectBackoff = .init()
        resumesAutomatically = false
    }

    private func scheduleReconnect() {
        guard isForeground, resumesAutomatically, phase == .needsReconnect, reconnectTask == nil else { return }
        let delay = reconnectBackoff.nextDelay()
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.attemptAutomaticReconnect()
        }
    }

    private func attemptAutomaticReconnect() {
        guard isForeground, resumesAutomatically, phase == .needsReconnect, let peer else { return }
        switch ReaderRemoteLifetimePolicy.ReconnectStep(isBrowsing: browser != nil, rediscovered: rediscovered(peer)) {
        case .startBrowsing: startBrowsing()
        case .waitForHost: break
        case let .connect(target): connectIfPaired(to: target)
        }
        scheduleReconnect()
    }

    private func rediscovered(_ peer: Peer) -> Peer? {
        ReaderRemoteLifetimePolicy.rediscoveredPeer(matching: peer, in: peers, hostID: \.hostID, endpoint: \.endpoint)
    }

    private func checkPairingVersion(of peer: Peer) -> Bool {
        guard peer.pairingVersion == String(ReaderRemoteProtocol.pairingVersion) else {
            pairingVersionMismatch()
            return false
        }
        return true
    }

    private func pairingVersionMismatch() {
        resetReconnect()
        closeConnection()
        phase = .needsReconnect
        message = String(localized: "상대 기기의 Text View를 업데이트한 뒤 다시 페어링해 주세요.")
    }

    private func connectIfPaired(to peer: Peer) {
        self.peer = peer
        guard checkPairingVersion(of: peer) else { return }
        do {
            guard let pairing = try ReaderRemotePairingKeychain.loadController().pairing(forHost: peer.hostID) else {
                resetReconnect()
                phase = .needsPIN
                message = nil
                return
            }
            connect(to: peer, pairing: pairing)
        } catch {
            phase = .needsReconnect
            message = String(localized: "이 기기의 페어링 정보를 읽지 못했어요. 잠시 뒤 다시 시도해 주세요.")
        }
    }

    private func connect(to peer: Peer, pairing: ReaderRemotePairing) {
        guard let parameters = ReaderRemoteTLS.clientParameters(pairing: pairing) else {
            phase = .needsReconnect
            message = String(localized: "보안 연결을 준비하지 못했어요.")
            return
        }
        resumesAutomatically = true
        connect(to: peer, using: parameters, credential: .paired(pairing))
    }

    private func connect(to peer: Peer, using parameters: NWParameters, credential: Credential) {
        closeConnection()
        self.peer = peer
        self.credential = credential
        let current = connectionGeneration
        let connection = NWConnection(to: peer.endpoint, using: parameters)
        self.connection = connection
        decoder = ReaderRemoteFrameDecoder()
        phase = .connecting
        message = nil
        connection.stateUpdateHandler = { @Sendable [weak self] state in
            MainActor.assumeIsolated { self?.connectionChanged(state, generation: current) }
        }
        connection.start(queue: .main)
        connectionTimer = Task { [weak self] in
            do { try await Task.sleep(for: Self.connectionTimeout) } catch { return }
            guard !Task.isCancelled, let self, self.connectionGeneration == current else { return }
            self.connectionEnded(
                String(localized: "연결 응답이 없어요. 상대 기기와 Wi-Fi를 확인한 뒤 다시 시도해 주세요."), action: .init(hostError: nil)
            )
        }
    }

    private func closeConnection() {
        connectionGeneration += 1
        statusPolling?.cancel()
        statusPolling = nil
        connectionTimer?.cancel()
        connectionTimer = nil
        connection?.cancel()
        connection = nil
        status = nil
        lastOutcome = nil
        lastStatusUptime = nil
        credential = nil
        tlsReady = false
    }

    private func connectionEnded(_ text: String, action: ReaderRemoteLifetimePolicy.PairedDisconnectAction = .waitForUser) {
        let wasPaired: Bool
        if case .paired = credential {
            wasPaired = true
        } else {
            wasPaired = false
        }
        closeConnection()
        message = text
        phase = peer == nil ? .browsing : (wasPaired ? .needsReconnect : .needsPIN)
        if wasPaired && action == .retry { scheduleReconnect() } else { resetReconnect() }
    }

    private func connectionLost() {
        connectionEnded(String(localized: "연결이 끊어졌어요. 다시 연결해 주세요."), action: .init(hostError: nil))
    }

    private func pairingRejected() {
        connectionEnded(String(localized: "상대 기기에서 페어링을 받아들이지 않았어요."), action: .init(hostError: .pairingRejected))
    }

    private func stopBrowsing() {
        browseGeneration += 1
        browser?.cancel()
        browser = nil
        peers = []
    }

    private func browserChanged(_ state: NWBrowser.State, generation current: Int) {
        guard current == browseGeneration else { return }
        switch state {
        case .waiting:
            message = String(localized: "기기를 찾을 수 없어요. 로컬 네트워크 접근 권한과 Wi-Fi를 확인해 주세요.")
        case .failed:
            stopBrowsing()
            browseFailed = true
            message = String(localized: "주변 기기를 검색할 수 없어요. 설정 앱에서 Text View의 로컬 네트워크 접근을 허용한 뒤 다시 찾아 주세요.")
        case .ready:
            if phase == .browsing { message = nil }
        default:
            break
        }
    }

    private func connectionChanged(_ state: NWConnection.State, generation current: Int) {
        guard current == connectionGeneration, let connection else { return }
        switch state {
        case .ready:
            guard !tlsReady else { return }
            guard ReaderRemoteTLS.usesPSK(connection), let credential else {
                connectionEnded(String(localized: "보안 연결을 확인하지 못했어요."))
                return
            }
            tlsReady = true
            receive(on: connection, generation: current)
            switch credential {
            case let .pin(secret, privateKey):
                guard let binding = ReaderRemoteTLS.channelBinding(for: connection),
                      let proof = ReaderRemoteTLS.proof(key: secret, channelBinding: binding) else {
                    connectionEnded(String(localized: "보안 연결을 확인하지 못했어요."))
                    return
                }
                let name = ReaderRemotePairing.sanitizedName(UIDevice.current.name)
                send(.pairV2(name: name, publicKey: privateKey.publicKey.rawRepresentation, proof: proof))
            case .confirming:
                return
            case let .paired(pairing):
                guard let binding = ReaderRemoteTLS.channelBinding(for: connection),
                      let proof = ReaderRemoteTLS.proof(key: pairing.secret, channelBinding: binding) else {
                    connectionEnded(String(localized: "보안 연결을 확인하지 못했어요."))
                    return
                }
                send(.resume(pairingID: pairing.id, proof: proof))
            }
        case let .waiting(error):
            if case .tls = error { handleConnectionFailure(error) }
        case let .failed(error):
            handleConnectionFailure(error)
        default:
            break
        }
    }

    private func handleConnectionFailure(_ error: NWError) {
        switch credential {
        case .paired where !tlsReady && ReaderRemoteTLS.pairingRejected(error):
            pairingRejected()
        case .pin, .confirming:
            connectionEnded(String(localized: "연결하지 못했어요. 상대 기기의 페어링 창과 PIN을 확인하고 잠시 뒤 다시 시도해 주세요."))
        default:
            connectionEnded(
                String(localized: "연결하지 못했어요. 상대 기기와 Wi-Fi를 확인한 뒤 다시 시도해 주세요."), action: .init(hostError: nil)
            )
        }
    }

    private func receive(on connection: NWConnection, generation current: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunk) { @Sendable [weak self] data, _, complete, error in
            let failed = error != nil
            MainActor.assumeIsolated {
                guard let self, self.connectionGeneration == current else { return }
                if let data, !data.isEmpty { self.received(data) }
                guard self.connectionGeneration == current else { return }
                if complete || failed {
                    self.connectionLost()
                } else {
                    self.receive(on: connection, generation: current)
                }
            }
        }
    }

    private func received(_ data: Data) {
        let payloads: [Data]
        do {
            payloads = try decoder.append(data)
        } catch {
            connectionEnded(String(localized: "기기에서 알 수 없는 응답이 왔어요."))
            return
        }
        for payload in payloads {
            guard let reply = try? ReaderRemoteFraming.decode(ReaderRemoteHostMessage.self, from: payload) else {
                connectionEnded(String(localized: "기기에서 알 수 없는 응답이 왔어요."))
                return
            }
            switch reply {
            case let .paired(grant):
                guard accept(grant) else {
                    connectionEnded(String(localized: "상대 기기의 페어링 정보를 확인할 수 없어요."))
                    return
                }
            case let .pairingConfirmed(proof):
                do {
                    if try !finishPairing(proof) {
                        connectionEnded(String(localized: "페어링을 확인하지 못했어요. 상대 기기에서 새 페어링을 시작하고 PIN을 다시 입력해 주세요."))
                    }
                } catch {
                    connectionEnded(String(localized: "이 기기에 페어링을 저장하지 못했어요. 상대 기기에서 새 페어링을 시작한 뒤 다시 시도해 주세요."))
                }
                return
            case let .ack(_, outcome, status):
                guard phase == .connected else { continue }
                lastOutcome = outcome
                self.status = status
                lastStatusUptime = ProcessInfo.processInfo.systemUptime
            case let .status(status):
                guard case .paired = credential else { continue }
                lastStatusUptime = ProcessInfo.processInfo.systemUptime
                if phase == .connecting {
                    connectionTimer?.cancel()
                    connectionTimer = nil
                    reconnectBackoff = .init()
                    phase = .connected
                    startStatusPolling()
                }
                self.status = status
            case let .error(code):
                let text: String
                switch code {
                case .unsupportedPairingVersion:
                    pairingVersionMismatch()
                    return
                case .pairingRejected:
                    pairingRejected()
                    return
                case .pairingUnavailable:
                    if case .paired = credential {
                        text = String(localized: "조작할 기기의 설정에서 다른 기기에서 조작 허용을 켜 주세요. 처음 연결할 때는 새 기기 페어링도 시작해 주세요.")
                    } else {
                        text = String(localized: "상대 기기에서 새 페어링을 시작할 수 없어요. 페어링 창과 저장 상태를 확인해 주세요.")
                    }
                case .malformedMessage, .frameTooLarge:
                    text = String(localized: "기기와 통신하지 못했어요. 두 기기의 앱 버전을 확인해 주세요.")
                }
                connectionEnded(text, action: .init(hostError: code))
                return
            }
        }
    }

    private func accept(_ grant: ReaderRemotePairingGrant) -> Bool {
        guard phase == .connecting, case let .pin(_, privateKey) = credential,
              let peer, grant.hostID == peer.hostID,
              let connection, let binding = ReaderRemoteTLS.channelBinding(for: connection),
              let keys = ReaderRemoteTLS.pairingExchange(
                role: .client, privateKey: privateKey, peerPublicKey: grant.hostPublicKey,
                hostID: grant.hostID, pairingID: grant.pairingID, channelBinding: binding
              ) else { return false }

        credential = .confirming(grant, keys)
        send(.confirmPairing(proof: keys.clientConfirmation))
        return true
    }

    private func finishPairing(_ proof: Data) throws -> Bool {
        guard phase == .connecting, case let .confirming(grant, keys) = credential,
              let peer, peer.hostID == grant.hostID,
              ReaderRemotePairing.constantTimeEquals(keys.hostConfirmation, proof) else { return false }

        var saved = try ReaderRemotePairingKeychain.loadController()
        guard saved.accept(grant, secret: keys.secret, hostName: peer.name, at: Date()) != nil else {
            return false
        }
        try ReaderRemotePairingKeychain.save(saved, account: .controller)
        closeConnection()
        phase = .needsReconnect
        reconnect()
        return true
    }

    private func send(_ message: ReaderRemoteClientMessage) {
        guard let connection, let frame = try? ReaderRemoteFraming.frame(message) else { return }
        connection.send(content: frame, completion: .contentProcessed { @Sendable _ in })
    }

    private func startStatusPolling() {
        statusPolling?.cancel()
        let current = connectionGeneration
        statusPolling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: ReaderRemoteLifetimePolicy.statusPollInterval) } catch { return }
                guard let self, self.connectionGeneration == current, self.phase == .connected else { return }
                if let lastStatus = self.lastStatusUptime,
                   ReaderRemoteLifetimePolicy.remoteStatusRemaining(
                       since: lastStatus, at: ProcessInfo.processInfo.systemUptime
                   ) == 0 {
                    self.connectionLost()
                    return
                }
                self.send(.requestStatus)
            }
        }
    }
}
