import Foundation

public struct ReaderRemoteLifetimePolicy: Equatable, Sendable {
    public enum Scene: Equatable, Sendable {
        case active, inactive, background
    }

    public static let localWakeIdleLimit: TimeInterval = 600
    public static let statusPollInterval: Duration = .seconds(5)
    private static let statusTimeout: TimeInterval = 30

    public let scene: Scene
    public let hostingAllowed: Bool
    public let isLocked: Bool

    public init(scene: Scene, hostingAllowed: Bool, isLocked: Bool) {
        self.scene = scene
        self.hostingAllowed = hostingAllowed
        self.isLocked = isLocked
    }

    public var keepsHostAlive: Bool { hostingAllowed && scene != .background && !isLocked }

    public var canKeepReaderAwake: Bool { scene == .active && !isLocked }

    public static func remoteStatusRemaining(since lastStatus: TimeInterval, at now: TimeInterval) -> TimeInterval {
        max(0, statusTimeout - (now - lastStatus))
    }

    public func wakeRemaining(
        localKeepAwake: Bool, lastInteraction: TimeInterval, lastRemoteStatus: TimeInterval?, now: TimeInterval
    ) -> TimeInterval {
        guard canKeepReaderAwake else { return 0 }
        let localRemaining = localKeepAwake ? Self.localWakeIdleLimit - (now - lastInteraction) : 0
        let remoteRemaining = (keepsHostAlive ? lastRemoteStatus : nil).map {
            Self.remoteStatusRemaining(since: $0, at: now)
        } ?? 0
        return max(0, localRemaining, remoteRemaining)
    }

    public enum PairedDisconnectAction: Equatable, Sendable {
        case retry, waitForUser

        public init(hostError: ReaderRemoteErrorCode?) {
            self = hostError == nil ? .retry : .waitForUser
        }
    }

    public enum ReconnectStep<Peer: Equatable>: Equatable {
        case startBrowsing, waitForHost, connect(Peer)

        public init(isBrowsing: Bool, rediscovered peer: Peer?) {
            if !isBrowsing { self = .startBrowsing }
            else if let peer { self = .connect(peer) }
            else { self = .waitForHost }
        }
    }

    public static func rediscoveredPeer<Peer, Endpoint: Equatable>(
        matching saved: Peer, in peers: [Peer], hostID: KeyPath<Peer, String>, endpoint: KeyPath<Peer, Endpoint>
    ) -> Peer? {
        let sameHost = peers.filter { $0[keyPath: hostID] == saved[keyPath: hostID] }
        if let exact = sameHost.first(where: { $0[keyPath: endpoint] == saved[keyPath: endpoint] }) {
            return exact
        }
        return sameHost.count == 1 ? sameHost[0] : nil
    }

    public struct ReconnectBackoff: Sendable {
        private var seconds = 1

        public init() {}

        public mutating func nextDelay() -> Duration {
            let delay = Duration.seconds(seconds)
            seconds = min(2 * seconds, 30)
            return delay
        }
    }
}
