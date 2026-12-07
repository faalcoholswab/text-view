import Foundation

/// Decides which staged import copies a replay may delete while imports keep running beside it.
public struct ImportReplayCleanup: Sendable {
    public enum Location: Sendable {
        case incoming, privateStaging
    }

    private var replayed = Set<UUID>()
    private var keptStaging = Set<UUID>()
    private var inFlight = Set<UUID>()

    public init() {}

    /// Returns whether this replay owns the journal. A running import keeps its files through the cleanup,
    /// because it may still end with a conflict that preserves them.
    public mutating func claim(_ transaction: UUID, isActive: Bool) -> Bool {
        guard !isActive else {
            inFlight.insert(transaction)
            return false
        }
        replayed.insert(transaction)
        return true
    }

    public mutating func keepStagedCopy(_ transaction: UUID) {
        keptStaging.insert(transaction)
    }

    /// Probe right before deleting. Activity is probed first: an import that has ended no longer changes its
    /// journal, while one probed after its journal could write it and end between the two probes.
    public func mayRemovePart(
        of transaction: UUID, in location: Location, isActive: () -> Bool, hasJournal: () -> Bool
    ) -> Bool {
        guard !inFlight.contains(transaction), !isActive() else { return false }
        if replayed.contains(transaction) {
            return location == .privateStaging && !keptStaging.contains(transaction)
        }
        return !hasJournal()
    }

    /// An install that loses to another import keeps its journal as a recovery conflict, so only a verification
    /// copy may go; the part the journal owns is the recovery copy.
    public static func mayRemoveVerifiedFile(_ verified: URL, readFrom candidate: URL) -> Bool {
        verified.standardizedFileURL != candidate.standardizedFileURL
    }
}
