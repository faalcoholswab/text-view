import Foundation
import ReaderCore
import XCTest

final class LibraryStoreMigrationBackupTests: XCTestCase {
    func testPreservesStoreAndSidecarsOncePerTargetVersion() throws {
        let directory = try temporaryDirectory()
        let store = directory.appendingPathComponent("TextViewLibrary.store")
        let wal = store.appendingPathExtensionForSidecar("-wal")
        let shm = store.appendingPathExtensionForSidecar("-shm")
        try Data("old store".utf8).write(to: store)
        try Data("old WAL".utf8).write(to: wal)
        try Data("old SHM".utf8).write(to: shm)

        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: nil)
        try Data("new store".utf8).write(to: store)
        try Data("new WAL".utf8).write(to: wal)
        try FileManager.default.removeItem(at: shm)
        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: nil)
        let previous = directory.appendingPathComponent("LibraryMigrationBackups/5.0.0", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent(store.lastPathComponent)), Data("old store".utf8))
        XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent(wal.lastPathComponent)), Data("old WAL".utf8))
        XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent(shm.lastPathComponent)), Data("old SHM".utf8))
        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "6.0.0", lastOpenedVersion: "5.0.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        let next = directory.appendingPathComponent("LibraryMigrationBackups/6.0.0", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: next.appendingPathComponent(store.lastPathComponent)), Data("new store".utf8))
        XCTAssertEqual(try Data(contentsOf: next.appendingPathComponent(wal.lastPathComponent)), Data("new WAL".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.appendingPathComponent(shm.lastPathComponent).path))
        XCTAssertEqual(try Data(contentsOf: store), Data("new store".utf8))
    }

    func testDoesNotBackUpAnAbsentStoreOrAnUnchangedSchema() throws {
        let directory = try temporaryDirectory()
        let store = directory.appendingPathComponent("TextViewLibrary.store")
        let backups = directory.appendingPathComponent("LibraryMigrationBackups", isDirectory: true)

        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
        try Data("current store".utf8).write(to: store)
        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: "5.0.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path))
    }

    func testFailedSidecarCopyDoesNotPublishAnIncompleteBackupOrBlockRetry() throws {
        let directory = try temporaryDirectory()
        let store = directory.appendingPathComponent("TextViewLibrary.store")
        let wal = store.appendingPathExtensionForSidecar("-wal")
        let backup = directory.appendingPathComponent("LibraryMigrationBackups/5.0.0", isDirectory: true)
        try Data("existing store".utf8).write(to: store)
        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "4.0.0", lastOpenedVersion: "3.0.0")
        let previous = directory.appendingPathComponent("LibraryMigrationBackups/4.0.0/TextViewLibrary.store")
        let stale = directory.appendingPathComponent("LibraryMigrationBackups/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: false)
        try Data("partial".utf8).write(to: stale.appendingPathComponent("TextViewLibrary.store"))
        try FileManager.default.createDirectory(at: wal, withIntermediateDirectories: false)

        XCTAssertThrowsError(
            try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: "4.0.0")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertThrowsError(
            try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: "4.0.0")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try Data(contentsOf: previous), Data("existing store".utf8))
        try FileManager.default.removeItem(at: wal)
        try Data("recovered WAL".utf8).write(to: wal)
        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: "4.0.0")
        XCTAssertEqual(
            try Data(contentsOf: backup.appendingPathComponent(wal.lastPathComponent)), Data("recovered WAL".utf8)
        )
    }

    func testStoreThatNeverOpenedDoesNotReplaceTheLastGoodBackup() throws {
        for lastOpened in [nil, "4.0.0"] {
            let directory = try temporaryDirectory()
            let store = directory.appendingPathComponent("TextViewLibrary.store")
            let backups = directory.appendingPathComponent("LibraryMigrationBackups", isDirectory: true)
            try Data("good".utf8).write(to: store)
            try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "5.0.0", lastOpenedVersion: lastOpened)
            try Data("broken by 5".utf8).write(to: store)
            try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "10.0.0", lastOpenedVersion: lastOpened)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path), ["5.0.0"])

            XCTAssertNotNil(LibraryStoreRestore.backupDate(at: store, targetVersion: "10.0.0"))
            try LibraryStoreRestore.prepare(at: store, targetVersion: "10.0.0")
            XCTAssertTrue(try LibraryStoreRestore.resume(at: store) {})
            XCTAssertEqual(try Data(contentsOf: store), Data("good".utf8))

            try Data("opened by 10".utf8).write(to: store)
            try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: "11.0.0", lastOpenedVersion: "10.0.0")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path), ["11.0.0"])
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}

private extension URL {
    func appendingPathExtensionForSidecar(_ suffix: String) -> URL {
        deletingLastPathComponent().appendingPathComponent(lastPathComponent + suffix)
    }
}
