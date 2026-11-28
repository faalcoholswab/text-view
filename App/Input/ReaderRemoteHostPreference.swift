import Foundation
import Observation
import OSLog

/// Whether this device lets other devices control it, kept on this device only: a marker file
/// excluded from device backups, outside `ViewerSettings` (synced through iCloud and included
/// in library backups). Off by default and after a restore to another device.
@MainActor
@Observable
final class ReaderRemoteHostPreference {
    static let shared = ReaderRemoteHostPreference()

    private static let logger = Logger(subsystem: "com.local.textview", category: "remote-host")
    private static let directoryName = "DeviceLocalPreferences"
    private static let fileName = "reader-remote-host-enabled"

    /// Whether this device hosts now. Turning it off takes effect at once, even if saving fails.
    private(set) var isEnabled: Bool
    /// The choice that could not be saved, so Settings can say so and offer `retrySave()`. A
    /// failed opt-out keeps hosting off for now, but the next launch would read it as on.
    private(set) var unsavedChoice: Bool?
    /// What the next launch will read.
    @ObservationIgnored private var storedEnabled: Bool

    private init() {
        let stored = (try? Self.fileURL(create: false)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        storedEnabled = stored
        isEnabled = stored
    }

    /// An opt-in that cannot be saved stays off, so hosting never outlives what is on disk.
    func setEnabled(_ enabled: Bool) {
        if !enabled { isEnabled = false }
        guard enabled != storedEnabled else {
            isEnabled = enabled
            unsavedChoice = nil
            return
        }
        do {
            try Self.persist(enabled)
            storedEnabled = enabled
            isEnabled = enabled
            unsavedChoice = nil
        } catch {
            Self.logger.error("Could not save the remote control preference: \(error.localizedDescription)")
            unsavedChoice = enabled
        }
    }

    func retrySave() {
        guard let unsavedChoice else { return }
        setEnabled(unsavedChoice)
    }

    private static func fileURL(create: Bool) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        )
        let directory = support.appendingPathComponent(directoryName, isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = directory
            try excluded.setResourceValues(values)
        }
        return directory.appendingPathComponent(fileName)
    }

    private static func persist(_ enabled: Bool) throws {
        if enabled {
            try Data().write(to: try fileURL(create: true), options: .atomic)
        } else {
            let url = try fileURL(create: false)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
