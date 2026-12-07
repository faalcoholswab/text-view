import Foundation

public struct LibraryInventory: Sendable {
    public var missing = Set<UUID>()
    public var orphans: [Book] = []
    public var unfinishedImports = false
    public private(set) var recoveryConflicts = Set<UUID>()

    public init(missing: Set<UUID> = [], orphans: [Book] = [], unfinishedImports: Bool = false) {
        self.missing = missing
        self.orphans = orphans
        self.unfinishedImports = unfinishedImports
    }

    public mutating func showRecoveryConflicts(_ ids: Set<UUID>) {
        recoveryConflicts = ids
        orphans.removeAll { ids.contains($0.id) }
    }

    /// A failed scan establishes nothing, so the last known rows stay visible behind the unfinished notice.
    public func updated(by scan: LibraryInventory?) -> LibraryInventory {
        guard let scan else {
            var kept = self
            kept.unfinishedImports = true
            return kept
        }
        return scan
    }
}
