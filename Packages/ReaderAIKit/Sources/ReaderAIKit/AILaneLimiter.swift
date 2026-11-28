import Foundation

/// An async semaphore whose lane count can change while work waits (thermal or memory changes).
/// Waiters are served first come, first served.
public actor AILaneLimiter {
    public private(set) var lanes: Int
    public private(set) var busy = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    public init(lanes: Int) {
        self.lanes = max(1, lanes)
    }

    public var waiting: Int { waiters.count }

    /// Lanes beyond the new count finish their current work; no new work starts on them.
    public func setLanes(_ count: Int) {
        lanes = max(1, count)
        resumeWaiters()
    }

    /// Returns false, holding no lane, when the waiting task is cancelled.
    public func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if busy < lanes, waiters.isEmpty {
            busy += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Cancellation before this point has already set the flag, and the cancel
                // handler's hop cannot run until this synchronous step ends.
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    public func release() {
        busy = max(0, busy - 1)
        resumeWaiters()
    }

    private func resumeWaiters() {
        while busy < lanes, !waiters.isEmpty {
            busy += 1
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}
