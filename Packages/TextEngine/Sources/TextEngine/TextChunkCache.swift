import Foundation

public final class TextChunkCache: @unchecked Sendable {
    struct Key: Hashable {
        enum Span: Hashable {
            case forward(start: UInt64, chunkSize: Int)
            case exact(Range<UInt64>)
        }

        let snapshotID: UUID
        let url: URL
        let encoding: TextEncodingKind
        let span: Span
    }

    private final class Entry {
        let key: Key
        let chunk: TextChunk
        let cost: Int
        weak var previous: Entry?
        var next: Entry?

        init(key: Key, chunk: TextChunk, cost: Int) {
            self.key = key
            self.chunk = chunk
            self.cost = cost
        }
    }

    public let byteBudget: Int
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var leastRecent: Entry?
    private var mostRecent: Entry?
    private var cost = 0

    public init(byteBudget: Int = 8 * 1024 * 1024) {
        self.byteBudget = max(0, byteBudget)
    }

    public var currentCost: Int {
        lock.lock()
        defer { lock.unlock() }
        return cost
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        while let entry = leastRecent { remove(entry) }
    }

    public func removeAll(forFile url: URL) {
        let url = url.standardizedFileURL
        removeAll { $0.url == url }
    }

    func removeAll(forSnapshot snapshotID: UUID) {
        removeAll { $0.snapshotID == snapshotID }
    }

    private func removeAll(where predicate: (Key) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        let matches = entries.values.filter { predicate($0.key) }
        for entry in matches { remove(entry) }
    }

    func chunk(for key: Key) -> TextChunk? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        unlink(entry)
        append(entry)
        return entry.chunk
    }

    func insert(_ chunk: TextChunk, for key: Key) {
        // The line index can outweigh the text for newline-dense chunks, so it counts too.
        let (indexCost, indexOverflow) = chunk.lineStarts.capacity
            .multipliedReportingOverflow(by: MemoryLayout<TextLineStart>.stride)
        let (chunkCost, totalOverflow) = chunk.text.utf8.count.addingReportingOverflow(indexCost)
        guard !indexOverflow, !totalOverflow, chunkCost > 0, chunkCost <= byteBudget else { return }
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] { remove(existing) }
        while chunkCost > byteBudget - cost, let entry = leastRecent { remove(entry) }
        let entry = Entry(key: key, chunk: chunk, cost: chunkCost)
        entries[key] = entry
        cost += chunkCost
        append(entry)
    }

    private func remove(_ entry: Entry) {
        unlink(entry)
        entries.removeValue(forKey: entry.key)
        cost -= entry.cost
    }

    private func unlink(_ entry: Entry) {
        if let previous = entry.previous { previous.next = entry.next } else { leastRecent = entry.next }
        if let next = entry.next { next.previous = entry.previous } else { mostRecent = entry.previous }
        entry.previous = nil
        entry.next = nil
    }

    private func append(_ entry: Entry) {
        entry.previous = mostRecent
        mostRecent?.next = entry
        mostRecent = entry
        if leastRecent == nil { leastRecent = entry }
    }
}
