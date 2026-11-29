import Darwin
import Foundation
@preconcurrency import Network
import TransferKit

/// Shared across Wi-Fi sessions so a vault move also excludes a newly started listener.
enum WiFiTransferVaultAccess {
    static let downloads = TransferDownloadRegistry()

    static func revokeDownloads(for ids: Set<UUID>) async -> TransferDownloadRegistry.Revocation {
        await downloads.revokeDownloads(for: ids)
    }

    static func liftDownloadRevocation(_ revocation: TransferDownloadRegistry.Revocation) async {
        await downloads.liftRevocation(revocation)
    }
}

@MainActor
final class WiFiTransferServer {
    enum State {
        case ready(ipv4: String, port: UInt16)
        case waiting(message: String)
        case failed(message: String)
        case idleTimeout
    }

    private static let permissionMessage = String(localized: "설정에서 이 앱의 ‘로컬 네트워크’ 접근을 허용한 뒤 다시 시도해 주세요.")
    private let wifiAddress: String
    private let auth: TransferSessionAuth
    private let router: TransferHTTPRouter
    private let report: @MainActor (State) -> Void
    private var listener: NWListener?
    private var wifiMonitor: NWPathMonitor?
    private var addressCheck: Task<Void, Never>?
    private let idleClock = ContinuousClock()
    private var idleDeadline: ContinuousClock.Instant?
    private var idleTimer: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var clients: [UUID: Client] = [:]
    private var activeUploads: Set<UUID> = []
    private var initialPIN: String?

    private struct Client {
        let connection: WiFiTransferConnection
        let task: Task<Void, Never>
    }

    init(wifiAddress: String, auth: TransferSessionAuth, router: TransferHTTPRouter,
         report: @escaping @MainActor (State) -> Void) {
        self.wifiAddress = wifiAddress
        self.auth = auth
        self.router = router
        self.report = report
    }

    var pin: String? { auth.pin }
    var canReissuePIN: Bool { auth.canReissuePIN }

    func reissuePIN() {
        auth.reissuePIN()
    }

    func start() {
        guard listener == nil else { return }
        generation &+= 1
        let current = generation
        do {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .wifi
            parameters.prohibitedInterfaceTypes = [.cellular]
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
            let listener = try NWListener(using: parameters, on: .any)
            self.listener = listener
            // Both listener callbacks run on the main queue supplied to start().
            listener.stateUpdateHandler = { @Sendable [weak self] state in
                MainActor.assumeIsolated { self?.receive(state, generation: current) }
            }
            listener.newConnectionHandler = { @Sendable [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection, generation: current)
                }
            }
            initialPIN = auth.startSession()
            listener.start(queue: .main)
            monitorWiFiAddress(generation: current)
            renewIdleDeadline()
        } catch {
            report(.failed(message: Self.failureMessage(error)))
        }
    }

    /// Network and auth are stopped before returning; the tasks are returned only for disk cleanup.
    func stop() -> [Task<Void, Never>] {
        generation &+= 1
        auth.endSession()
        initialPIN = nil
        idleTimer?.cancel()
        idleTimer = nil
        idleDeadline = nil
        addressCheck?.cancel()
        addressCheck = nil
        wifiMonitor?.cancel()
        wifiMonitor = nil
        listener?.cancel()
        listener = nil
        let active = Array(clients.values)
        clients.removeAll()
        activeUploads.removeAll()
        for client in active {
            client.connection.cancel()
            client.task.cancel()
        }
        return active.map(\.task)
    }

    private func receive(_ state: NWListener.State, generation current: UInt64) {
        guard generation == current, let listener else { return }
        switch state {
        case .ready:
            guard confirmWiFiAddress(generation: current) else { return }
            guard let port = listener.port else {
                report(.failed(message: String(localized: "Wi-Fi 전송 포트를 확인하지 못했어요. 다시 시도해 주세요.")))
                return
            }
            report(.ready(ipv4: wifiAddress, port: port.rawValue))
        case let .waiting(error):
            report(.waiting(message: Self.isPermissionError(error)
                ? Self.permissionMessage : String(localized: "네트워크 연결을 기다리고 있어요. Wi-Fi 연결을 확인해 주세요.")))
        case let .failed(error):
            report(.failed(message: Self.failureMessage(error)))
        case .cancelled:
            report(.failed(message: Self.failureMessage(nil)))
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection, generation current: UInt64) {
        guard clients.count < 4, let port = listener?.port?.rawValue, confirmWiFiAddress(generation: current) else {
            connection.cancel()
            return
        }
        let id = UUID()
        let adapter = WiFiTransferConnection(connection) { [weak self] in
            guard let self, self.generation == current, self.clients[id] != nil else { return }
            self.beginUploadActivity(id)
        }
        adapter.start { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current, self.clients[id] != nil else { return }
                self.report(.failed(message: Self.permissionMessage))
            }
        }
        let expectedAddress = wifiAddress.lowercased()
        let expectedHost = "\(expectedAddress):\(port)"
        let task = Task { [weak self, router] in
            await router.serve(adapter, onReadActivity: { [weak self] activity in
                await self?.recordReadActivity(activity, clientID: id, generation: current)
            }) { host in
                host == expectedHost || (port == 80 && host == expectedAddress)
            }
            adapter.cancel()
            self?.finishClient(id, generation: current)
        }
        clients[id] = Client(connection: adapter, task: task)
    }

    func pinDidChange(_ newPIN: String?) {
        // Startup sets its own deadline. Renew on pairing or local PIN reissue.
        guard let newPIN, newPIN != initialPIN else { return }
        renewIdleDeadline()
    }

    func renewIdleDeadline() {
        guard listener != nil else { return }
        idleDeadline = idleClock.now.advanced(by: .seconds(600))
        armIdleTimeout()
    }

    func beginUploadActivity(_ id: UUID) {
        guard listener != nil else { return }
        activeUploads.insert(id)
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func recordReadActivity(_ activity: TransferHTTPRouter.ReadActivity, clientID id: UUID, generation current: UInt64) {
        guard generation == current, clients[id] != nil else { return }
        switch activity {
        case .authenticatedRead, .downloadCompleted:
            renewIdleDeadline()
        case .downloadStarted:
            beginUploadActivity(id)
        }
    }

    func finishUploadActivity(_ id: UUID) {
        if activeUploads.remove(id) != nil {
            armIdleTimeout()
        }
    }

    private func finishClient(_ id: UUID, generation current: UInt64) {
        guard current == generation else { return }
        clients[id] = nil
        finishUploadActivity(id)
    }

    private func armIdleTimeout() {
        guard activeUploads.isEmpty, let deadline = idleDeadline else { return }
        idleTimer?.cancel()
        idleTimer = nil
        let clock = idleClock
        // Active streams suspend the timer; a completed authenticated download renews its deadline.
        guard deadline > clock.now else {
            report(.idleTimeout)
            return
        }
        let current = generation
        idleTimer = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self, self.generation == current, self.activeUploads.isEmpty else { return }
            self.report(.idleTimeout)
        }
    }

    private func monitorWiFiAddress(generation current: UInt64) {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        wifiMonitor = monitor
        monitor.pathUpdateHandler = { @Sendable [weak self] _ in
            MainActor.assumeIsolated { _ = self?.confirmWiFiAddress(generation: current) }
        }
        monitor.start(queue: .main)

        // A DHCP address change can leave the same Network.framework path available.
        addressCheck = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !Task.isCancelled, self?.confirmWiFiAddress(generation: current) == true else { return }
            }
        }
    }

    private func confirmWiFiAddress(generation current: UInt64) -> Bool {
        guard generation == current, listener != nil else { return false }
        guard Self.localWiFiIPv4Address() == wifiAddress else {
            report(.failed(message: String(localized: "Wi-Fi 주소가 바뀌었거나 연결이 끊겼어요. Wi-Fi에 연결한 뒤 파일 받기를 다시 켜 주세요.")))
            return false
        }
        return true
    }

    private static func isPermissionError(_ error: Error?) -> Bool {
        guard let error = error as? NWError, case let .posix(code) = error else { return false }
        return code == .EACCES || code == .EPERM
    }

    private static func failureMessage(_ error: Error?) -> String {
        isPermissionError(error) ? permissionMessage : String(localized: "Wi-Fi 전송을 시작하거나 계속할 수 없어요. 연결을 확인한 뒤 다시 시도해 주세요.")
    }

    static func localWiFiIPv4Address() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }

        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let node = cursor {
            let interface = node.pointee
            cursor = interface.ifa_next
            guard interface.ifa_flags & requiredFlags == requiredFlags,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let name = interface.ifa_name, String(cString: name) == "en0" else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(NI_MAXHOST),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(cString: host)
        }
        return nil
    }
}

// Mutable connection state, Network callbacks, and continuation completion share one serial queue.
private final class WiFiTransferConnection: TransferConnection, @unchecked Sendable {
    private enum IOError: Error { case closed, emptyRead, operationInProgress, idle }
    private static let ioTimeout: DispatchTimeInterval = .seconds(15)
    private static let headerTimeout: DispatchTimeInterval = .seconds(15)

    let remoteHost: String?
    private let connection: NWConnection
    private let onReceivingUpload: @MainActor @Sendable () -> Void
    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer
    private var closed = false
    private var reachedEOF = false
    private var pendingID: UUID?
    private var failPending: ((Error) -> Void)?
    private var deadline = DispatchTime.distantFuture
    private var headerDeadline: DispatchTime?
    private var activityParser: TransferHTTPRequestParser? = .init()
    private var uploadBodyBytes: Int?

    init(_ connection: NWConnection, onReceivingUpload: @escaping @MainActor @Sendable () -> Void) {
        self.connection = connection
        self.onReceivingUpload = onReceivingUpload
        remoteHost = Self.numericHost(of: connection.endpoint)
        let queue = DispatchQueue(label: "com.local.textview.transfer.connection")
        self.queue = queue
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self, DispatchTime.now() >= self.deadline else { return }
            self.close(with: IOError.idle)
        }
        timer.schedule(deadline: .distantFuture)
        timer.activate()
    }

    func start(onPermissionDenied: @escaping @Sendable () -> Void) {
        queue.sync {
            guard !closed else { return }
            let limit = DispatchTime.now() + Self.headerTimeout
            headerDeadline = limit
            deadline = limit
            timer.schedule(deadline: limit)
            connection.stateUpdateHandler = { @Sendable [weak self] state in
                guard let self else { return }
                switch state {
                case .waiting, .failed:
                    if self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        onPermissionDenied()
                    }
                    if case let .failed(error) = state { self.close(with: error) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func cancel() {
        queue.sync { close(with: CancellationError()) }
    }

    func receive(maximumLength: Int) async throws -> Data? {
        let result: (data: Data?, startsUpload: Bool) = try await performIO { finish in
            guard !self.reachedEOF else {
                finish(.success((nil, false)))
                return
            }
            self.connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, complete, error in
                if let error {
                    finish(.failure(error))
                } else if let data, !data.isEmpty {
                    self.reachedEOF = complete
                    let startsUpload = self.observeUploadRead(data)
                    if complete { self.headerDeadline = nil }
                    finish(.success((data, startsUpload)))
                } else if complete {
                    self.reachedEOF = true
                    self.headerDeadline = nil
                    finish(.success((nil, false)))
                } else {
                    finish(.failure(IOError.emptyRead))
                }
            }
        }
        if result.startsUpload { await onReceivingUpload() }
        return result.data
    }

    private func observeUploadRead(_ data: Data) -> Bool {
        if let previous = uploadBodyBytes {
            let total = previous + data.count
            if total > TransferHTTPLimits.standard.maxAuthBodyBytes {
                uploadBodyBytes = nil
                return true
            }
            uploadBodyBytes = total
            return false
        }
        do {
            if case let .complete(head, bodyPrefix)? = try activityParser?.append(data) {
                activityParser = nil
                headerDeadline = nil
                // A prefix can arrive before authentication. Only a subsequent body read
                // requested by the router proves it accepted the upload token.
                if head.method == "POST", head.path == "/api/upload" {
                    uploadBodyBytes = bodyPrefix.count
                }
            }
        } catch {
            activityParser = nil
            headerDeadline = nil
        }
        return false
    }

    private static func numericHost(of endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        let bytes: Data
        let family: Int32
        switch host {
        case let .ipv4(address): (bytes, family) = (address.rawValue, AF_INET)
        case let .ipv6(address): (bytes, family) = (address.rawValue, AF_INET6)
        default: return nil
        }
        // The raw bytes exclude the port and interface scope.
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> String? in
            guard let address = source.baseAddress,
                  inet_ntop(family, address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buffer)
        }
    }

    func send(_ data: Data) async throws {
        let _: Void = try await performIO { finish in
            self.connection.send(content: data, completion: .contentProcessed { error in
                if let error { finish(.failure(error)) }
                else { finish(.success(())) }
            })
        }
    }

    private func performIO<Value: Sendable>(
        _ submit: @escaping @Sendable (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.closed else { continuation.resume(throwing: IOError.closed); return }
                    guard self.pendingID == nil else { continuation.resume(throwing: IOError.operationInProgress); return }
                    let now = DispatchTime.now()
                    if let headerDeadline = self.headerDeadline, now >= headerDeadline {
                        self.close(with: IOError.idle)
                        continuation.resume(throwing: IOError.idle)
                        return
                    }
                    let id = UUID()
                    self.pendingID = id
                    self.failPending = { continuation.resume(throwing: $0) }
                    let ioDeadline = now + Self.ioTimeout
                    self.deadline = self.headerDeadline.map { min(ioDeadline, $0) } ?? ioDeadline
                    self.timer.schedule(deadline: self.deadline)
                    submit { result in
                        // Cancel/timeout may have already resumed this operation before Network calls back.
                        guard self.pendingID == id else { return }
                        self.pendingID = nil
                        self.failPending = nil
                        let nextDeadline = self.headerDeadline ?? .distantFuture
                        self.deadline = nextDeadline
                        self.timer.schedule(deadline: nextDeadline)
                        continuation.resume(with: result)
                    }
                }
            }
        } onCancel: {
            cancel()
        }
    }

    private func close(with error: Error) {
        guard !closed else { return }
        closed = true
        headerDeadline = nil
        connection.cancel()
        timer.cancel()
        pendingID = nil
        let fail = failPending
        failPending = nil
        fail?(error)
    }
}
