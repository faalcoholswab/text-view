import Foundation

public final class EPUBCoalescingCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private struct Entry {
        let key: Key
        let value: Value
        let cost: Int
    }

    private struct Flight {
        let id: Int
        let generation: Int
        let task: Task<Value, Error>
        var waiters: Set<Int>
    }

    private enum Lookup {
        case cached(Value)
        case flight(Task<Value, Error>, id: Int, waiter: Int)
    }

    private let lock = NSLock()
    private let maxCost: Int
    private let maxEntries: Int
    private let cost: @Sendable (Value) -> Int
    private var entries: [Entry] = []
    private var totalCost = 0
    private var flights: [Key: Flight] = [:]
    private var generation = 0
    private var lastID = 0

    public init(maxCost: Int, maxEntries: Int, cost: @escaping @Sendable (Value) -> Int) {
        self.maxCost = maxCost
        self.maxEntries = maxEntries
        self.cost = cost
    }

    public func value(
        for key: Key, compute: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let priority = Task.currentPriority
        let lookup: Lookup = lock.withLock {
            if let index = entries.firstIndex(where: { $0.key == key }) {
                let hit = entries.remove(at: index)
                entries.append(hit)
                return .cached(hit.value)
            }
            lastID += 1
            let waiter = lastID
            if var flight = flights[key] {
                flight.waiters.insert(waiter)
                flights[key] = flight
                return .flight(flight.task, id: flight.id, waiter: waiter)
            }
            lastID += 1
            let task = Task.detached(priority: priority) { try await compute() }
            flights[key] = Flight(id: lastID, generation: generation, task: task, waiters: [waiter])
            return .flight(task, id: lastID, waiter: waiter)
        }
        switch lookup {
        case let .cached(value):
            return value
        case let .flight(task, id, waiter):
            do {
                let value = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    self.leave(waiter, flight: id, key: key)
                }
                land(flight: id, key: key, value: value)
                try Task.checkCancellation()
                return value
            } catch {
                land(flight: id, key: key, value: nil)
                throw error
            }
        }
    }

    public func purge() {
        lock.withLock {
            generation += 1
            entries.removeAll()
            totalCost = 0
        }
    }

    private func land(flight id: Int, key: Key, value: Value?) {
        lock.withLock {
            guard let flight = flights[key], flight.id == id else { return }
            flights[key] = nil
            if let value, flight.generation == generation { store(Entry(key: key, value: value, cost: cost(value))) }
        }
    }

    private func leave(_ waiter: Int, flight id: Int, key: Key) {
        let abandoned: Task<Value, Error>? = lock.withLock {
            guard var flight = flights[key], flight.id == id else { return nil }
            flight.waiters.remove(waiter)
            guard flight.waiters.isEmpty else {
                flights[key] = flight
                return nil
            }
            flights[key] = nil
            return flight.task
        }
        abandoned?.cancel()
    }

    private func store(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.key == entry.key }) {
            totalCost -= entries.remove(at: index).cost
        }
        guard entry.cost <= maxCost, maxEntries > 0 else { return }
        while !entries.isEmpty, entries.count >= maxEntries || totalCost + entry.cost > maxCost {
            totalCost -= entries.removeFirst().cost
        }
        entries.append(entry)
        totalCost += entry.cost
    }
}

public final class EPUBByteBudget: @unchecked Sendable {
    private struct Waiter {
        let id: Int
        let bytes: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    public let capacity: UInt64
    private let lock = NSLock()
    private var available: UInt64
    private var waiters: [Waiter] = []
    private var lastID = 0

    public init(capacity: UInt64) {
        self.capacity = max(1, capacity)
        available = self.capacity
    }

    public func withReservation<T>(of bytes: UInt64, _ body: () throws -> T) async throws -> T {
        let amount = min(bytes, capacity)
        try await acquire(amount)
        defer { release(amount) }
        try Task.checkCancellation()
        return try body()
    }

    public func reserve(_ bytes: UInt64) async throws -> EPUBByteReservation {
        let amount = min(bytes, capacity)
        try await acquire(amount)
        let reservation = EPUBByteReservation(budget: self, bytes: amount)
        do {
            try Task.checkCancellation()
        } catch {
            reservation.release()
            throw error
        }
        return reservation
    }

    private func acquire(_ amount: UInt64) async throws {
        let id: Int = lock.withLock {
            lastID += 1
            return lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let granted: Bool? = lock.withLock {
                    if Task.isCancelled { return false }
                    if waiters.isEmpty, available >= amount {
                        available -= amount
                        return true
                    }
                    waiters.append(Waiter(id: id, bytes: amount, continuation: continuation))
                    return nil
                }
                switch granted {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let removed: Waiter? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index)
            }
            removed?.continuation.resume(throwing: CancellationError())
            if removed != nil { release(0) }
        }
    }

    fileprivate func release(_ amount: UInt64) {
        let granted: [Waiter] = lock.withLock {
            available += amount
            var granted: [Waiter] = []
            while let first = waiters.first, available >= first.bytes {
                available -= first.bytes
                granted.append(waiters.removeFirst())
            }
            return granted
        }
        for waiter in granted { waiter.continuation.resume() }
    }
}

public final class EPUBByteReservation: @unchecked Sendable {
    private let lock = NSLock()
    private var budget: EPUBByteBudget?
    public let bytes: UInt64

    fileprivate init(budget: EPUBByteBudget, bytes: UInt64) {
        self.budget = budget
        self.bytes = bytes
    }

    deinit { release() }

    public func release() {
        let holder: EPUBByteBudget? = lock.withLock {
            defer { budget = nil }
            return budget
        }
        holder?.release(bytes)
    }
}
