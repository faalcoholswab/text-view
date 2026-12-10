import Foundation

public struct WatchSnapshotArbiter: Sendable {
    public private(set) var contextEpoch: UInt64 = 0
    private var hasQueuedProgressRefresh = false

    public init() {}

    public mutating func receivedContext() { contextEpoch &+= 1 }

    public func acceptsReply(sentAt epoch: UInt64) -> Bool { epoch == contextEpoch }

    public mutating func queueProgressRefresh() { hasQueuedProgressRefresh = true }

    public mutating func takeQueuedProgressRefresh() -> Bool {
        defer { hasQueuedProgressRefresh = false }
        return hasQueuedProgressRefresh
    }
}
