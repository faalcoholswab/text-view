import XCTest
@testable import ReaderCore

final class LibraryStoreRestoreTests: XCTestCase {
    private let version = "5.0.0"

    private func library() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("TextViewLibrary.store")
        try write("old", at: store)
        try write("old wal", at: sidecar("-wal", of: store))
        try LibraryStoreMigrationBackup.createIfNeeded(at: store, targetVersion: version, lastOpenedVersion: "4.0.0")
        try write("broken", at: store)
        try write("broken wal", at: sidecar("-wal", of: store))
        try write("broken shm", at: sidecar("-shm", of: store))
        return store
    }

    private func write(_ text: String, at url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
    private func sidecar(_ suffix: String, of store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent(store.lastPathComponent + suffix)
    }
    private func root(_ store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent("LibraryStoreRestore")
    }
    private func assertRestored(_ store: URL, line: UInt = #line) {
        XCTAssertEqual(read(store), "old", line: line)
        XCTAssertEqual(read(sidecar("-wal", of: store)), "old wal", line: line)
        XCTAssertNil(read(sidecar("-shm", of: store)), line: line)
    }

    func testRestoresTheBackupAndKeepsTheReplacedStore() throws {
        let store = try library()
        XCTAssertNotNil(LibraryStoreRestore.backupDate(at: store, targetVersion: version))
        try LibraryStoreRestore.prepare(at: store, targetVersion: version)
        XCTAssertEqual(read(store), "broken")

        var calls = 0
        XCTAssertTrue(try LibraryStoreRestore.resume(at: store) { calls += 1 })
        assertRestored(store)
        XCTAssertTrue(try LibraryStoreRestore.resume(at: store) { calls += 1 })
        XCTAssertEqual(calls, 1)
        XCTAssertNil(LibraryStoreRestore.backupDate(at: store, targetVersion: version))
        XCTAssertThrowsError(try LibraryStoreRestore.prepare(at: store, targetVersion: version))

        try LibraryStoreRestore.complete(at: store)
        XCTAssertFalse(try LibraryStoreRestore.resume(at: store) { XCTFail("Nothing is pending") })
        let kept = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root(store).path).first)
        XCTAssertTrue(kept.hasPrefix("replaced-"))
        XCTAssertEqual(read(root(store).appendingPathComponent("\(kept)/replaced/TextViewLibrary.store")), "broken")
        XCTAssertEqual(read(root(store).appendingPathComponent("\(kept)/replaced/TextViewLibrary.store-shm")), "broken shm")
        XCTAssertNotNil(LibraryStoreRestore.backupDate(at: store, targetVersion: version))
    }

    func testABackupMadeByANewerVersionIsNotOffered() throws {
        let store = try library()
        XCTAssertNil(LibraryStoreRestore.backupDate(at: store, targetVersion: "4.0.0"))
        XCTAssertThrowsError(try LibraryStoreRestore.prepare(at: store, targetVersion: "4.0.0"))
        XCTAssertFalse(try LibraryStoreRestore.resume(at: store) { XCTFail("Nothing is pending") })
        XCTAssertEqual(read(store), "broken")
    }

    func testFailedPreparationForReplacementLeavesTheCurrentStore() throws {
        let store = try library()
        try LibraryStoreRestore.prepare(at: store, targetVersion: version)
        XCTAssertThrowsError(try LibraryStoreRestore.resume(at: store) { throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertEqual(read(store), "broken")
        XCTAssertTrue(try LibraryStoreRestore.hasStarted(at: store))
        XCTAssertFalse(try LibraryStoreRestore.isInstalled(at: store))
        XCTAssertTrue(try LibraryStoreRestore.resume(at: store) {})
        XCTAssertTrue(try LibraryStoreRestore.isInstalled(at: store))
        assertRestored(store)
    }

    func testResumesFromEveryInterruptedMove() throws {
        let names = ["TextViewLibrary.store", "TextViewLibrary.store-wal", "TextViewLibrary.store-shm"]
        for moved in 0...names.count {
            let store = try library()
            try LibraryStoreRestore.prepare(at: store, targetVersion: version)
            let aside = root(store).appendingPathComponent("pending/replaced")
            for name in names.prefix(moved) {
                try FileManager.default.moveItem(
                    at: store.deletingLastPathComponent().appendingPathComponent(name), to: aside.appendingPathComponent(name)
                )
            }
            XCTAssertTrue(try LibraryStoreRestore.resume(at: store) {})
            assertRestored(store)
        }
        for moved in 0...2 {
            let store = try library()
            try LibraryStoreRestore.prepare(at: store, targetVersion: version)
            let home = store.deletingLastPathComponent()
            let pending = root(store).appendingPathComponent("pending")
            let installing = root(store).appendingPathComponent("installing")
            for name in names {
                try FileManager.default.moveItem(at: home.appendingPathComponent(name), to: pending.appendingPathComponent("replaced/\(name)"))
            }
            try FileManager.default.moveItem(at: pending, to: installing)
            for name in names.prefix(moved) {
                try FileManager.default.moveItem(at: installing.appendingPathComponent("backup/\(name)"), to: home.appendingPathComponent(name))
            }
            XCTAssertTrue(try LibraryStoreRestore.resume(at: store) { XCTFail("The store was already set aside") })
            assertRestored(store)
        }
    }
}
