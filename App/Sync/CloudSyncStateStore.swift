import Foundation
import OSLog
import ReaderCore

/// Everything iCloud metadata sync keeps beside the library: this device's ID, the iCloud
/// account the journal belongs to, and the journal (queue, last-known records, tombstones,
/// withdrawn books, `CKSyncEngine` state). One JSON file, so the SwiftData schema stays unchanged.
struct CloudSyncLocalState: Codable, Sendable {
    /// 3: journal of record schema version 2. Older pre-release files start over (device ID kept).
    static let currentVersion = 3

    var version = CloudSyncLocalState.currentVersion
    var deviceID: String
    /// `CKCurrentUserDefaultName` record name of the account `journal` was built against.
    var accountRecordName: String?
    var journal = CloudSyncJournal()

    init(deviceID: String = UUID().uuidString.lowercased()) {
        self.deviceID = deviceID
    }

    /// Binds the state to the signed-in account. Another (or an unknown) account's queue,
    /// tombstones and engine state are discarded; the device ID stays.
    mutating func bind(toAccount account: String) -> Bool {
        guard accountRecordName != account else { return false }
        let discarded = journal != CloudSyncJournal()
        journal.reset()
        accountRecordName = account
        return discarded
    }
}

enum CloudSyncStateLoad: Sendable {
    case loaded(CloudSyncLocalState)
    /// The file exists but cannot be read or decoded; sync stays paused rather than starting over.
    case unreadable
}

/// `Application Support/CloudSync/state.json`: app-private, excluded from device backups (a
/// restored copy would carry another device's ID and queue), protected until first unlock.
enum CloudSyncStateFile {
    private static let logger = Logger(subsystem: "com.local.textview", category: "cloud-sync")

    private struct Header: Decodable {
        let version: Int
        let deviceID: String?
    }

    /// Blocking I/O; call off the main thread. A fresh state only when there is no file.
    static func load() -> CloudSyncStateLoad {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL())
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .loaded(CloudSyncLocalState())
        } catch let error as NSError
            where error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue) {
            return .loaded(CloudSyncLocalState())
        } catch {
            logger.error("iCloud sync state could not be read; sync is paused.")
            return .unreadable
        }
        do {
            let header = try CloudSyncCoding.decode(Header.self, from: data)
            if header.version < CloudSyncLocalState.currentVersion {
                // A pre-release format without account binding: start over, keep the device ID.
                return .loaded(CloudSyncLocalState(deviceID: header.deviceID ?? UUID().uuidString.lowercased()))
            }
            guard header.version == CloudSyncLocalState.currentVersion else { return .unreadable }
            return .loaded(try CloudSyncCoding.decode(CloudSyncLocalState.self, from: data))
        } catch {
            logger.error("iCloud sync state was unreadable; sync is paused.")
            return .unreadable
        }
    }

    /// Blocking I/O; call off the main thread.
    static func save(_ state: CloudSyncLocalState) throws {
        let data = try CloudSyncCoding.encode(state)
        try data.write(to: fileURL(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The user chose to start over: the unreadable file is kept aside for diagnosis.
    static func discardUnreadable() throws {
        let url = try fileURL()
        let aside = url.deletingLastPathComponent().appendingPathComponent("state.unreadable.json")
        try? FileManager.default.removeItem(at: aside)
        do { try FileManager.default.moveItem(at: url, to: aside) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private static func fileURL() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        var directory = support.appendingPathComponent("CloudSync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory.appendingPathComponent("state.json")
    }
}

/// Which book keys are only in the secret vault, and which have a public copy, right now.
/// Written by `LibraryStoreActor` around every save, read by the sync engine's batch builder and
/// iCloud Drive from any thread.
///
/// iCloud Drive publishes and deletes a book file inside `ifPublic` / `ifNoPublicCopy`, which
/// hold off visibility updates until the file operation returned. A save moving a book in or out
/// of the vault therefore happens wholly before or wholly after such an operation, never during it.
///
/// Two locks, always taken in the order `gate` → `stateLock`: `gate` serializes transitions
/// (`update`) with file operations and is held across them; `stateLock` only guards the two sets
/// for an instant. Readers (`isHidden`, `hasPublicCopy`, e.g. on the main actor) take `stateLock`
/// alone, so they never wait for file work.
final class CloudSyncVisibility: @unchecked Sendable {
    private let gate = NSLock()
    private let stateLock = NSLock()
    private var hidden: Set<String> = []
    private var available: Set<String> = []

    /// Never call from the main actor: it waits for a running iCloud Drive file operation.
    func update(hidden: Set<String>, available: Set<String>) {
        gate.withLock {
            stateLock.withLock {
                self.hidden = hidden
                self.available = available
            }
        }
    }

    func isHidden(_ bookKey: String) -> Bool {
        stateLock.withLock { hidden.contains(bookKey) }
    }

    func hasPublicCopy(_ bookKey: String) -> Bool {
        stateLock.withLock { available.contains(bookKey) }
    }

    /// Runs `body` only while `bookKey` has a public copy and is not hidden. Returns whether it ran.
    func ifPublic(_ bookKey: String, _ body: () throws -> Void) rethrows -> Bool {
        try gated(body) { available.contains(bookKey) && !hidden.contains(bookKey) }
    }

    /// Runs `body` only while `bookKey` has no public copy. Returns whether it ran.
    func ifNoPublicCopy(_ bookKey: String, _ body: () throws -> Void) rethrows -> Bool {
        try gated(body) { !available.contains(bookKey) }
    }

    /// Holds `gate` for the whole operation, so no `update` lands in between; the sets are read
    /// under `stateLock`, which is released before `body` runs.
    private func gated(_ body: () throws -> Void, when condition: () -> Bool) rethrows -> Bool {
        try gate.withLock {
            guard stateLock.withLock(condition) else { return false }
            try body()
            return true
        }
    }
}

/// Sync switches, read from any thread.
enum CloudSyncPreferences {
    private static let metaKey = "textview.cloud-sync.meta-enabled"
    private static let driveKey = "textview.cloud-sync.drive-enabled"
    private static let wifiOnlyKey = "textview.cloud-sync.wifi-only-downloads"

    static var metaEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: metaKey) }
        set { UserDefaults.standard.set(newValue, forKey: metaKey) }
    }

    static var driveEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: driveKey) }
        set { UserDefaults.standard.set(newValue, forKey: driveKey) }
    }

    /// Defaults to on: book downloads wait for a known Wi-Fi connection.
    static var wifiOnlyDownloads: Bool {
        get { UserDefaults.standard.object(forKey: wifiOnlyKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: wifiOnlyKey) }
    }
}
