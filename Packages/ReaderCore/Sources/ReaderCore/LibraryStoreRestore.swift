import Foundation

/// Puts the copy made before a library update back in place, and keeps the store it replaces.
///
/// The folder name is the progress record, so every step can be repeated after an interruption:
/// `pending` (copy ready, current store untouched) → `installing` (current store set aside) →
/// `installed` (copy in place, follow-up not finished) → `replaced-<UUID>` (done).
public enum LibraryStoreRestore {
    public enum RestoreError: Error {
        case noBackup
        case alreadyStarted
    }

    private enum Phase: String, CaseIterable {
        case pending, installing, installed
    }

    /// When the backup was made, or nil if there is nothing to restore or a restore is already under way.
    public static func backupDate(at store: URL, targetVersion: String) -> Date? {
        guard (try? hasStarted(at: store)) == false,
              let backup = try? LibraryStoreMigrationBackup.usableBackup(for: store, targetVersion: targetVersion),
              let attributes = try? FileManager.default.attributesOfItem(atPath: backup.path) else { return nil }
        return attributes[.modificationDate] as? Date
    }

    /// Commits to the restore without touching the current store; `resume` then carries it out.
    public static func prepare(at store: URL, targetVersion: String) throws {
        guard try !hasStarted(at: store) else { throw RestoreError.alreadyStarted }
        guard let backup = try LibraryStoreMigrationBackup.usableBackup(for: store, targetVersion: targetVersion) else {
            throw RestoreError.noBackup
        }
        let files = FileManager.default
        let root = root(for: store)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        #if os(iOS)
        var directory = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
        for entry in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where UUID(uuidString: entry.lastPathComponent) != nil {
            try files.removeItem(at: entry)
        }
        let staging = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: incoming(in: staging), withIntermediateDirectories: true)
            try files.createDirectory(at: outgoing(in: staging), withIntermediateDirectories: false)
            for name in fileNames(of: store) {
                let source = backup.appendingPathComponent(name)
                guard try LibraryStoreMigrationBackup.itemType(source) != nil else { continue }
                try LibraryStoreMigrationBackup.copy(source, into: incoming(in: staging))
            }
            try files.moveItem(at: staging, to: folder(.pending, for: store))
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    /// Call before opening the store. Returns true until `complete` is called for a restored store.
    public static func resume(at store: URL, beforeReplacing: () throws -> Void) throws -> Bool {
        let files = FileManager.default
        let home = store.deletingLastPathComponent()
        let pending = folder(.pending, for: store)
        let installing = folder(.installing, for: store)
        let installed = folder(.installed, for: store)
        if try LibraryStoreMigrationBackup.itemType(pending) != nil {
            try beforeReplacing()
            try move(fileNames(of: store), from: home, to: outgoing(in: pending))
            try files.moveItem(at: pending, to: installing)
        }
        if try LibraryStoreMigrationBackup.itemType(installing) != nil {
            try move(fileNames(of: store), from: incoming(in: installing), to: home)
            try files.moveItem(at: installing, to: installed)
        }
        return try LibraryStoreMigrationBackup.itemType(installed) != nil
    }

    public static func complete(at store: URL) throws {
        try FileManager.default.moveItem(
            at: folder(.installed, for: store),
            to: root(for: store).appendingPathComponent("replaced-\(UUID().uuidString)", isDirectory: true)
        )
    }

    /// The backup is in place even if the library has not opened with it yet.
    public static func isInstalled(at store: URL) throws -> Bool {
        try LibraryStoreMigrationBackup.itemType(folder(.installed, for: store)) != nil
    }

    public static func hasStarted(at store: URL) throws -> Bool {
        try Phase.allCases.contains { try LibraryStoreMigrationBackup.itemType(folder($0, for: store)) != nil }
    }

    private static func move(_ names: [String], from source: URL, to destination: URL) throws {
        for name in names {
            let file = source.appendingPathComponent(name)
            guard try LibraryStoreMigrationBackup.itemType(file) != nil else { continue }
            try FileManager.default.moveItem(at: file, to: destination.appendingPathComponent(name))
        }
    }

    private static func fileNames(of store: URL) -> [String] {
        ([""] + LibraryStoreMigrationBackup.sidecarSuffixes).map { store.lastPathComponent + $0 }
    }

    private static func root(for store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent("LibraryStoreRestore", isDirectory: true)
    }

    private static func folder(_ phase: Phase, for store: URL) -> URL {
        root(for: store).appendingPathComponent(phase.rawValue, isDirectory: true)
    }

    private static func incoming(in folder: URL) -> URL { folder.appendingPathComponent("backup", isDirectory: true) }
    private static func outgoing(in folder: URL) -> URL { folder.appendingPathComponent("replaced", isDirectory: true) }
}
