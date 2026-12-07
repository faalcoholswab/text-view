import Foundation

public enum LibraryStoreMigrationBackup {
    private enum BackupError: Error {
        case invalidItem(URL)
    }

    public static func createIfNeeded(at store: URL, targetVersion: String, lastOpenedVersion: String?) throws {
        guard targetVersion != lastOpenedVersion else { return }
        try createBackup(at: store, targetVersion: targetVersion)
    }

    private static func createBackup(at store: URL, targetVersion: String) throws {
        guard let storeType = try itemType(store) else { return }
        guard storeType == .typeRegular else { throw BackupError.invalidItem(store) }

        let root = store.deletingLastPathComponent().appendingPathComponent("LibraryMigrationBackups", isDirectory: true)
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
            } else if name.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil {
                olderBackups.append(entry)
            }
        }
        if let backupType = try itemType(backup) {
            guard backupType == .typeDirectory,
                  try itemType(backup.appendingPathComponent(store.lastPathComponent)) == .typeRegular else {
                throw BackupError.invalidItem(backup)
            }
        } else {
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
            for suffix in ["-wal", "-shm"] {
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

    private static func itemType(_ url: URL) throws -> FileAttributeType? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else { throw BackupError.invalidItem(url) }
            return type
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return nil
        }
    }

    private static func copy(_ source: URL, into directory: URL) throws {
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        let files = FileManager.default
        try files.copyItem(at: source, to: destination)
        #if os(iOS)
        try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
        #endif
    }
}
