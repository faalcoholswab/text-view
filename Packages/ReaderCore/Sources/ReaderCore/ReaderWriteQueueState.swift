import Foundation

public struct ReaderWriteQueueState<Work> {
    public enum SaveState: Equatable {
        case pending, failed, saved
    }

    public struct Pending {
        public let token: UUID
        public let task: Work
    }

    private var pending: [UUID: Pending] = [:]
    private var failedPositions: Set<UUID> = []

    public init() {}

    public subscript(id: UUID) -> Pending? { pending[id] }

    public mutating func enqueue(for id: UUID, token: UUID, makeTask: (Work?) -> Work) {
        let task = makeTask(pending[id]?.task)
        pending[id] = Pending(token: token, task: task)
    }

    public func isLatest(_ token: UUID, for id: UUID) -> Bool {
        pending[id]?.token == token
    }

    public func canRetry(_ token: UUID, for id: UUID, attempt: Int, retries: Int) -> Bool {
        attempt < retries && isLatest(token, for: id)
    }

    @discardableResult
    public mutating func finish(for id: UUID, token: UUID) -> Bool {
        guard isLatest(token, for: id) else { return false }
        pending[id] = nil
        return true
    }

    public mutating func recordPositionFailure(for id: UUID) {
        failedPositions.insert(id)
    }

    public mutating func clearPositionFailure(for id: UUID) {
        failedPositions.remove(id)
    }

    public func saveState(for id: UUID) -> SaveState {
        if pending[id] != nil { return .pending }
        return failedPositions.contains(id) ? .failed : .saved
    }
}
