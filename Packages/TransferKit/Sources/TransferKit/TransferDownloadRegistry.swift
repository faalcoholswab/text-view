import Foundation

/// Coordinates download admission with vault transitions, including across router restarts.
public actor TransferDownloadRegistry {
    public struct Revocation: Sendable {
        fileprivate let id: UUID
        fileprivate let bookIDs: Set<UUID>
    }

    private var blocks: [UUID: Set<UUID>] = [:]
    private var downloads: [UUID: [UUID: Task<Void, Never>]] = [:]

    public init() {}

    /// Block new opens before cancelling the admitted operations. Returns only after their cleanup.
    /// Hold the returned revocation until the caller's vault move commits or fails.
    public func revokeDownloads(for bookIDs: Set<UUID>) async -> Revocation {
        let revocation = Revocation(id: UUID(), bookIDs: bookIDs)
        var draining: [Task<Void, Never>] = []
        for bookID in bookIDs {
            blocks[bookID, default: []].insert(revocation.id)
            if let active = downloads[bookID] { draining.append(contentsOf: active.values) }
        }
        for task in draining { task.cancel() }
        for task in draining { await task.value }
        return revocation
    }

    public func liftRevocation(_ revocation: Revocation) {
        for bookID in revocation.bookIDs {
            blocks[bookID]?.remove(revocation.id)
            if blocks[bookID]?.isEmpty == true { blocks[bookID] = nil }
        }
    }

    /// Registration happens before opening the file so a concurrent transition also drains pending opens.
    func withDownload(for bookID: UUID, operation: @escaping @Sendable () async -> Void) async -> Bool {
        guard blocks[bookID] == nil else { return false }
        let id = UUID()
        let task = Task { await operation() }
        downloads[bookID, default: [:]][id] = task
        defer {
            downloads[bookID]?.removeValue(forKey: id)
            if downloads[bookID]?.isEmpty == true { downloads[bookID] = nil }
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return true
    }
}
