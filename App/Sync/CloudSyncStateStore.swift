import Foundation
import OSLog
import ReaderCore

struct CloudSyncLocalState: Codable, Sendable {
    static let currentVersion = 3

    var version = CloudSyncLocalState.currentVersion
    var deviceID: String
    var accountRecordName: String?
    var journal = CloudSyncJournal()

    init(deviceID: String = UUID().uuidString.lowercased()) {
        self.deviceID = deviceID
    }

    // Never reuse an unbound journal or another account's queue.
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
    case unreadable
}

enum CloudSyncStateFile {
    private static let logger = Logger(subsystem: "com.local.textview", category: "cloud-sync")

    private struct Header: Decodable {
        let version: Int
        let deviceID: String?
    }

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
                return .loaded(CloudSyncLocalState(deviceID: header.deviceID ?? UUID().uuidString.lowercased()))
            }
            guard header.version == CloudSyncLocalState.currentVersion else { return .unreadable }
            return .loaded(try CloudSyncCoding.decode(CloudSyncLocalState.self, from: data))
        } catch {
            logger.error("iCloud sync state was unreadable; sync is paused.")
            return .unreadable
        }
    }

    static func save(_ state: CloudSyncLocalState) throws {
        let data = try CloudSyncCoding.encode(state)
        try data.write(to: fileURL(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // Against an older library, the journal would report every newer record as deleted here.
    static func forgetSyncedRecords() throws {
        switch load() {
        case .unreadable:
            try discardUnreadable()
        case var .loaded(state):
            guard state.journal != CloudSyncJournal() else { return }
            state.journal.resetKeepingWithdrawals()
            try save(state)
        }
    }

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

// Take `gate` before `stateLock`; visibility readers use only `stateLock` so they never wait for Drive I/O.
final class CloudSyncVisibility: @unchecked Sendable {
    private let gate = NSLock()
    private let stateLock = NSLock()
    private var hidden: Set<String> = []
    private var available: Set<String> = []

    // Never call from the main actor: it waits for a running iCloud Drive file operation.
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

    func ifPublic(_ bookKey: String, _ body: () throws -> Void) rethrows -> Bool {
        try gated(body) { available.contains(bookKey) && !hidden.contains(bookKey) }
    }

    func ifNoPublicCopy(_ bookKey: String, _ body: () throws -> Void) rethrows -> Bool {
        try gated(body) { !available.contains(bookKey) }
    }

    private func gated(_ body: () throws -> Void, when condition: () -> Bool) rethrows -> Bool {
        try gate.withLock {
            guard stateLock.withLock(condition) else { return false }
            try body()
            return true
        }
    }
}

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

    static var wifiOnlyDownloads: Bool {
        get { UserDefaults.standard.object(forKey: wifiOnlyKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: wifiOnlyKey) }
    }
}
