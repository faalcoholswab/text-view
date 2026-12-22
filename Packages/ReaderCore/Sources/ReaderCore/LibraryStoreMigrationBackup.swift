import Foundation

public enum LibraryStoreMigrationBackup {
    private enum BackupError: Error {
        case invalidItem(URL)
    }

    static let sidecarSuffixes = ["-wal", "-shm"]

    private static func root(for store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent("LibraryMigrationBackups", isDirectory: true)
    }

    public static func createIfNeeded(at store: URL, targetVersion: String, lastOpenedVersion: String?) throws {
        guard targetVersion != lastOpenedVersion else { return }
        try createBackup(at: store, targetVersion: targetVersion, lastOpenedVersion: lastOpenedVersion)
    }

    /// The copy to go back to: the one for `targetVersion`, or an earlier one that was kept in its place.
    static func usableBackup(for store: URL, targetVersion: String) throws -> URL? {
        let root = root(for: store)
        guard try itemType(root) == .typeDirectory else { return nil }
        let versions = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { isVersion($0) && !isNewer($0, than: targetVersion) }
            .sorted { isNewer($0, than: $1) }
        return try versions.map { root.appendingPathComponent($0, isDirectory: true) }.first { try isComplete($0, for: store) }
    }

    private static func isVersion(_ name: String) -> Bool {
        name.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
    }

    private static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        lhs.compare(rhs, options: .numeric) == .orderedDescending
    }

    private static func isComplete(_ backup: URL, for store: URL) throws -> Bool {
        try itemType(backup) == .typeDirectory
            && itemType(backup.appendingPathComponent(store.lastPathComponent)) == .typeRegular
    }

    private static func createBackup(at store: URL, targetVersion: String, lastOpenedVersion: String?) throws {
        guard let storeType = try itemType(store) else { return }
        guard storeType == .typeRegular else { throw BackupError.invalidItem(store) }

        let root = root(for: store)
        let files = FileManager.default
        if let rootType = try itemType(root) {
            guard rootType == .typeDirectory else { throw BackupError.invalidItem(root) }
        } else {
            try files.createDirectory(at: root, withIntermediateDirectories: false)
        }

        let backup = root.appendingPathComponent(targetVersion, isDirectory: true)
        var olderBackups = [URL]()
        for entry in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            guard name != targetVersion, try itemType(entry) == .typeDirectory else { continue }
            if UUID(uuidString: name) != nil {
                try files.removeItem(at: entry)
            } else if isVersion(name) {
                olderBackups.append(entry)
            }
        }
        if let backupType = try itemType(backup) {
            guard backupType == .typeDirectory,
                  try itemType(backup.appendingPathComponent(store.lastPathComponent)) == .typeRegular else {
                throw BackupError.invalidItem(backup)
            }
        } else {
            // The store has not opened since such a backup was made, so it may be damaged and must not replace it.
            let holdsLastGoodStore = try olderBackups.contains { older in
                try lastOpenedVersion.map { isNewer(older.lastPathComponent, than: $0) } ?? true
                    && isComplete(older, for: store)
            }
            guard !holdsLastGoodStore else { return }
            try publishBackup(at: backup, from: store)
        }
        for old in olderBackups { try files.removeItem(at: old) }
    }

    private static func publishBackup(at backup: URL, from store: URL) throws {
        let files = FileManager.default
        let staging = backup.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            #if os(iOS)
            var directory = staging
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            #endif
            try copy(store, into: staging)
            for suffix in sidecarSuffixes {
                let sidecar = store.deletingLastPathComponent().appendingPathComponent(store.lastPathComponent + suffix)
                guard let type = try itemType(sidecar) else { continue }
                guard type == .typeRegular else { throw BackupError.invalidItem(sidecar) }
                try copy(sidecar, into: staging)
            }
            try files.moveItem(at: staging, to: backup)
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    static func itemType(_ url: URL) throws -> FileAttributeType? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else { throw BackupError.invalidItem(url) }
            return type
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return nil
        }
    }

    static func copy(_ source: URL, into directory: URL) throws {
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        let files = FileManager.default
        try files.copyItem(at: source, to: destination)
        #if os(iOS)
        try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
        #endif
    }
}
