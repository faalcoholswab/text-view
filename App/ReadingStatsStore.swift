import Foundation
import Observation
import ReaderCore
import UIKit

enum ReadingStatsDates {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}

private struct ReadingStatsDisplay: Sendable {
    let full: ReadingStats
    let publicOnly: ReadingStats

    init(_ document: CloudReadingStatsState, calendar: Calendar) {
        full = document.displayStats(calendar: calendar)
        publicOnly = document.publicDisplayStats(calendar: calendar)
    }
}

@MainActor
@Observable
final class ReadingStatsStore {
    /// Both projections include other devices' synced reading.
    private(set) var stats = ReadingStats()
    private(set) var publicStats = ReadingStats()
    private(set) var hasSaveError = false
    static let dailyGoalRange = 5...180
    static let wakeIdleLimit: TimeInterval = 600
    private(set) var wakeInteractionRevision: UInt = 0
    @ObservationIgnored private(set) var lastInteractionUptime = ProcessInfo.processInfo.systemUptime
    private static let dailyGoalKey = "textview.reading-stats.daily-goal-minutes"
    private(set) var dailyGoalMinutes = 20

    @ObservationIgnored private let file = ReadingStatsFile()
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var allowOverwriteFromReset = false
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingChanges: [Change] = []
    @ObservationIgnored private var pendingVaultFinishedBookIDs: Set<UUID> = []
    @ObservationIgnored private var pendingWithdrawnBookKeys: Set<String> = []
    /// The latest catalog-backed reconciliation received before the document loaded.
    @ObservationIgnored private var pendingWithdrawalReconcile: (publicBooks: [UUID: String], vaultBookKeys: Set<String>)?
    @ObservationIgnored private var isDirty = false
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveAssertion: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var idleTracker = ReadingIdleTracker()
    @ObservationIgnored private var checkpoint: Task<Void, Never>?
    /// The persisted document: local counters, private (secret vault) time, iCloud contributions.
    /// Display statistics are derived from it.
    @ObservationIgnored private var document = CloudReadingStatsState()
    /// Bumped by every change of `document`, so an off-main display derivation is published
    /// only while it still matches.
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var deriveTask: Task<Void, Never>?
    /// Time read now belongs to a secret vault book and is never contributed to iCloud.
    @ObservationIgnored private var readingIsPrivate = false
    /// Told when local reading changes the statistics (not for iCloud merges), so sync can schedule an upload.
    @ObservationIgnored var onLocalChange: (() -> Void)?

    /// Statistics are loaded, so iCloud contributions can be derived from and merged into them.
    var isReadyForCloudSync: Bool { isLoaded && !allowOverwriteFromReset }

    /// Statistics have finished loading (or were explicitly reset), so widget snapshots reflect real totals.
    var hasLoadedDocument: Bool { isLoaded || allowOverwriteFromReset }

    /// The document for computing this device's contribution; nil until loaded.
    func cloudDocument() -> CloudReadingStatsState? {
        isReadyForCloudSync ? document : nil
    }

    func prepareOwnCloudStats(deviceID: String, keys: [UUID: String]) async -> CloudReadingStatsContribution? {
        while isReadyForCloudSync && !Task.isCancelled {
            let previous = document
            let expected = revision
            let (updated, snapshot, changed) = await Task.detached(priority: .utility) {
                var updated = previous
                let snapshot = updated.prepareOwnContribution(deviceID: deviceID, capturedAt: Date()) { keys[$0] }
                return (updated, snapshot, updated != previous)
            }.value
            guard revision == expected else { continue }
            if changed {
                document = updated
                revision &+= 1
                isDirty = true
            }
            // Persist the owner's receipt before the journal can return the write after a restart.
            flush()
            if let task = saveTask { await task.value }
            guard !hasSaveError else { return nil }
            return snapshot
        }
        return nil
    }

    func ecosystemActivity(now: Date) -> EcosystemReadingActivity {
        EcosystemReadingActivity(publicTimeIn: document, now: now, calendar: ReadingStatsDates.calendar)
    }

    func displayStats(in library: LibrarySession) -> ReadingStats {
        if library.isVaultUnlocked { return stats }
        // The stats file may load before the catalog that identifies older vault completions.
        let excluded = library.canWrite
            ? library.vaultBookIDsForReadingStats : Set(publicStats.logs.flatMap(\.finishedBookIDs))
        return publicStats.excludingFinishedBooks(excluded)
    }

    func checkpointPublicReadingActivity() async -> EcosystemReadingActivity? {
        await loadIfNeeded()
        guard isLoaded || allowOverwriteFromReset else { return nil }
        let uptime = ProcessInfo.processInfo.systemUptime
        record(idleTracker.checkpoint(at: uptime), now: uptime)
        updateCheckpoint()
        return ecosystemActivity(now: Date())
    }

    /// Folds fetched contributions (this device's own included) and finished-book resolutions in.
    /// False while the statistics are not loaded. Saved like a local change; the shown statistics
    /// are derived again off the main thread.
    @discardableResult
    func mergeCloud(
        _ contributions: [CloudReadingStatsContribution], localDeviceID: String, resolvedBooks: [String: UUID] = [:]
    ) -> Bool {
        guard isReadyForCloudSync else { return false }
        var updated = document
        var shown = false
        for contribution in contributions {
            if updated.merge(contribution, localDeviceID: localDeviceID), contribution.deviceID != localDeviceID { shown = true }
        }
        if updated.resolveFinishedBooks(resolvedBooks) { shown = true }
        guard updated != document else { return true }
        document = updated
        revision &+= 1
        isDirty = true
        flush()
        if shown { deriveDisplay() }
        return true
    }

    private func deriveDisplay() {
        // Let the current calculation finish and coalesce edits received during it.
        guard deriveTask == nil else { return }
        let snapshot = document
        let expected = revision
        let calendar = ReadingStatsDates.calendar
        deriveTask = Task { [weak self] in
            let display = await Task.detached(priority: .utility) { ReadingStatsDisplay(snapshot, calendar: calendar) }.value
            guard let self, !Task.isCancelled else { return }
            self.deriveTask = nil
            if self.revision == expected { self.publish(display) } else { self.deriveDisplay() }
        }
    }

    private func publish(_ display: ReadingStatsDisplay) {
        if stats != display.full { stats = display.full }
        if publicStats != display.publicOnly { publicStats = display.publicOnly }
    }

    private enum Change {
        case time(seconds: Double, end: Date, calendar: Calendar, isPrivate: Bool)
        case finished(bookID: UUID, date: Date, calendar: Calendar, isPrivate: Bool)
        case reset
    }

    init() {
        let saved = UserDefaults.standard.integer(forKey: Self.dailyGoalKey)
        if Self.dailyGoalRange.contains(saved) { dailyGoalMinutes = saved }
    }

    func setDailyGoal(minutes: Int) {
        guard Self.dailyGoalRange.contains(minutes), minutes != dailyGoalMinutes else { return }
        dailyGoalMinutes = minutes
        UserDefaults.standard.set(minutes, forKey: Self.dailyGoalKey)
    }

    func backupSnapshot(includeVault: Bool = false, excludingVaultBookIDs vaultIDs: Set<UUID> = []) async throws -> ReadingStats {
        await loadIfNeeded()
        try Task.checkCancellation()
        guard isLoaded || allowOverwriteFromReset else { throw BackupStatsError.unreadable }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = idleTracker.checkpoint(at: now)
        record(elapsed, now: now)
        updateCheckpoint()
        // The visible cache may still be waiting on a derivation after a sync merge.
        let snapshot = document
        // A pre-sync backup must identify the same local time even if the app restarts before its first upload.
        if snapshot.usesProvisionalBackupSource {
            isDirty = true
            flush()
            if let task = saveTask { await task.value }
            guard !hasSaveError else { throw BackupStatsError.unwritable }
        }
        let calendar = ReadingStatsDates.calendar
        let result = await Task.detached(priority: .utility) {
            snapshot.backupSnapshot(includeVault: includeVault, calendar: calendar)
        }.value
        try Task.checkCancellation()
        guard !includeVault else { return result }
        // Classification could have changed while the calculation was off-main. The library
        // writer also filters against the current vault catalog before serializing a backup.
        let excluded = vaultIDs.union(document.vaultFinishedBookIDs).union(document.privateFinishedBookIDs)
        return result.excludingFinishedBooks(excluded)
    }

    /// Replaces the selected display counters and awaits disk persistence before returning.
    func applyRestoredBackup(
        _ replacement: ReadingStats, provenance: ReadingStatsBackupProvenance? = nil, preservePrivate: Bool = false
    ) async throws -> Int {
        if preservePrivate && provenance != .publicOnly { return 0 }
        await loadIfNeeded()
        if preservePrivate && !hasLoadedDocument { throw BackupStatsError.unreadable }
        _ = idleTracker.checkpoint(at: ProcessInfo.processInfo.systemUptime)
        updateCheckpoint()
        debounce?.cancel()
        debounce = nil
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        pendingChanges.removeAll()
        if let existingSave = saveTask {
            await existingSave.value
        }
        debounce?.cancel()
        debounce = nil
        deriveTask?.cancel()
        deriveTask = nil
        // Restored counters are shown but never contributed again: they may hold other devices' time.
        document.restore(replacement, provenance: provenance, preservePrivate: preservePrivate,
                         calendar: ReadingStatsDates.calendar)
        revision &+= 1
        publish(ReadingStatsDisplay(document, calendar: ReadingStatsDates.calendar))
        isLoaded = true
        allowOverwriteFromReset = false
        isDirty = false
        hasSaveError = false
        do {
            try await file.save(document)
        } catch {
            isDirty = true
            hasSaveError = true
            throw error
        }
        if isDirty { flush() }
        return replacement.logs.count
    }

    private enum BackupStatsError: LocalizedError {
        case unreadable
        case unwritable

        var errorDescription: String? {
            switch self {
            case .unreadable: String(localized: "읽기 통계를 불러오지 못했어요.")
            case .unwritable: String(localized: "읽기 통계를 저장하지 못했어요.")
            }
        }
    }

    func loadIfNeeded() async {
        guard !isLoaded, !allowOverwriteFromReset else { return }
        if let loadTask {
            await loadTask.value
            return
        }
        let generation = loadGeneration
        let task = Task {
            defer {
                if loadGeneration == generation { loadTask = nil }
            }
            do {
                let loaded = try await file.load()
                guard generation == loadGeneration, !allowOverwriteFromReset else { return }
                document = loaded.document
                publish(loaded.display)
                isLoaded = true
                revision &+= 1
                hasSaveError = false
                applyVaultClassification(pendingVaultFinishedBookIDs, withdrawnBookKeys: pendingWithdrawnBookKeys)
                pendingVaultFinishedBookIDs.removeAll()
                pendingWithdrawnBookKeys.removeAll()
                applyPendingWithdrawalReconcile()
                for change in pendingChanges { apply(change) }
                pendingChanges.removeAll()
            } catch {
                guard generation == loadGeneration, !allowOverwriteFromReset else { return }
                // Keep pending edits and protect existing disk data until load succeeds or resetAll() is invoked.
                hasSaveError = true
            }
        }
        loadTask = task
        await task.value
    }

    /// `isPrivate`: the reader shows a secret vault book; its time stays on this device.
    func setReadingActive(_ isActive: Bool, isPrivate: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        // Time accrued so far belongs to the previous book.
        if isPrivate != readingIsPrivate { record(idleTracker.checkpoint(at: now), now: now) }
        let elapsed = idleTracker.setActive(isActive, at: now)
        record(elapsed, now: now)
        readingIsPrivate = isPrivate
        updateCheckpoint()
    }

    func noteInteraction() {
        let now = ProcessInfo.processInfo.systemUptime
        let wasIdle = now - lastInteractionUptime >= Self.wakeIdleLimit
        lastInteractionUptime = now
        // The wake timer reads the exact timestamp at its deadline; only the first touch after idle
        // needs to wake it back up through SwiftUI.
        if wasIdle { wakeInteractionRevision &+= 1 }
        let elapsed = idleTracker.interact(at: now)
        record(elapsed, now: now)
        updateCheckpoint()
    }

    private func updateCheckpoint() {
        guard idleTracker.isAccruing else {
            checkpoint?.cancel()
            checkpoint = nil
            return
        }
        guard checkpoint == nil else { return }
        checkpoint = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            checkpoint = nil
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = idleTracker.checkpoint(at: now)
            record(elapsed, now: now)
            updateCheckpoint()
        }
    }

    func markFinished(bookID: UUID, at date: Date, isPrivate: Bool = false) {
        edit(.finished(bookID: bookID, date: date, calendar: ReadingStatsDates.calendar, isPrivate: isPrivate))
    }

    /// Catalog publication need not wait for disk I/O to remove a known vault completion.
    func queueVaultFinishedBooks(_ ids: Set<UUID>, withdrawnBookKeys keys: Set<String> = []) {
        guard !ids.isEmpty || !keys.isEmpty else { return }
        if hasLoadedDocument {
            guard applyVaultClassification(ids, withdrawnBookKeys: keys) else { return }
        } else {
            pendingVaultFinishedBookIDs.formUnion(ids)
            pendingWithdrawnBookKeys.formUnion(keys)
            // A catalog read before this withdrawal must not undo it once the document loads.
            if var pending = pendingWithdrawalReconcile {
                for id in ids { pending.publicBooks[id] = nil }
                pending.vaultBookKeys.formUnion(keys)
                pendingWithdrawalReconcile = pending
            }
        }
        flush()
    }

    /// Whether `reconcileVaultWithdrawals` can change anything, so callers can skip building its input.
    var mayHaveVaultWithdrawals: Bool {
        !hasLoadedDocument || !document.withdrawnBookKeys.isEmpty || !document.vaultFinishedBookIDs.isEmpty
    }

    /// Re-enables public statistics withdrawn for books that are public now: a vault move that failed,
    /// was interrupted after its withdrawal was saved, or was reversed. `publicBooks` maps public books
    /// (none being moved into the vault) to their cloud keys; keys in `vaultBookKeys` stay withdrawn.
    func reconcileVaultWithdrawals(publicBooks: [UUID: String], vaultBookKeys: Set<String>) {
        guard hasLoadedDocument else {
            pendingWithdrawalReconcile = (publicBooks, vaultBookKeys)
            return
        }
        guard document.reconcileWithdrawals(publicBooks: publicBooks, vaultBookKeys: vaultBookKeys) else { return }
        didRestoreWithdrawnBooks()
        flush()
    }

    private func applyPendingWithdrawalReconcile() {
        guard let pending = pendingWithdrawalReconcile else { return }
        pendingWithdrawalReconcile = nil
        if document.reconcileWithdrawals(publicBooks: pending.publicBooks, vaultBookKeys: pending.vaultBookKeys) {
            didRestoreWithdrawnBooks()
        }
    }

    private func didRestoreWithdrawnBooks() {
        revision &+= 1
        isDirty = true
        // Restored finishes reappear once the projections are derived again.
        deriveDisplay()
        onLocalChange?()
    }

    /// Persist before changing or deleting catalog membership.
    func classifyVaultFinishedBooks(_ ids: Set<UUID>, withdrawnBookKeys keys: Set<String> = []) async throws {
        guard !ids.isEmpty || !keys.isEmpty else { return }
        queueVaultFinishedBooks(ids, withdrawnBookKeys: keys)
        await loadIfNeeded()
        guard hasLoadedDocument else { throw BackupStatsError.unreadable }
        flush()
        if let task = saveTask { await task.value }
        guard !hasSaveError else { throw BackupStatsError.unwritable }
    }

    @discardableResult
    private func applyVaultClassification(_ ids: Set<UUID>, withdrawnBookKeys keys: Set<String> = []) -> Bool {
        let changed = keys.isEmpty
            ? document.classifyVaultFinishedBooks(ids)
            : document.withdrawBooks(keys: keys, ids: ids)
        guard changed else { return false }
        let filtered = publicStats.excludingFinishedBooks(ids)
        if filtered != publicStats { publicStats = filtered }
        revision &+= 1
        isDirty = true
        onLocalChange?()
        return true
    }

    func resetAll() {
        _ = idleTracker.checkpoint(at: ProcessInfo.processInfo.systemUptime)
        updateCheckpoint()
        if !isLoaded {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
            pendingChanges.removeAll()
            allowOverwriteFromReset = true
            deriveTask?.cancel()
            deriveTask = nil
            document.reset()
            document.withdrawBooks(keys: pendingWithdrawnBookKeys, ids: pendingVaultFinishedBookIDs)
            pendingVaultFinishedBookIDs.removeAll()
            pendingWithdrawnBookKeys.removeAll()
            if let pending = pendingWithdrawalReconcile {
                pendingWithdrawalReconcile = nil
                document.reconcileWithdrawals(publicBooks: pending.publicBooks, vaultBookKeys: pending.vaultBookKeys)
            }
            revision &+= 1
            publish(ReadingStatsDisplay(document, calendar: ReadingStatsDates.calendar))
            isDirty = true
        } else {
            edit(.reset)
        }
        flush()
    }

    func flush(protectInBackground: Bool = false) {
        debounce?.cancel()
        debounce = nil
        guard isDirty || !pendingChanges.isEmpty || !pendingVaultFinishedBookIDs.isEmpty || !pendingWithdrawnBookKeys.isEmpty || saveTask != nil || hasSaveError else {
            return
        }

        if protectInBackground, saveAssertion == .invalid {
            saveAssertion = UIApplication.shared.beginBackgroundTask(withName: "Save reading statistics") { [weak self] in
                self?.endSaveAssertion()
            }
        }
        guard saveTask == nil else { return }
        saveTask = Task {
            defer {
                saveTask = nil
                endSaveAssertion()
            }
            if !isLoaded && !allowOverwriteFromReset {
                await loadIfNeeded()
            }
            guard isLoaded || allowOverwriteFromReset else { return }
            // Only one writer may flush a snapshot. Edits during I/O trigger the next write.
            while isDirty {
                isDirty = false
                do {
                    try await file.save(document)
                    isLoaded = true
                    allowOverwriteFromReset = false
                    hasSaveError = false
                } catch {
                    isDirty = true
                    hasSaveError = true
                    break
                }
            }
        }
    }

    private func endSaveAssertion() {
        guard saveAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(saveAssertion)
        saveAssertion = .invalid
    }

    private func record(_ elapsed: ReadingIdleTracker.Interval?, now: TimeInterval) {
        guard let elapsed else { return }
        let end = Date().addingTimeInterval(elapsed.endUptime - now)
        edit(.time(seconds: elapsed.seconds, end: end, calendar: ReadingStatsDates.calendar, isPrivate: readingIsPrivate))
    }

    private func edit(_ change: Change) {
        if isLoaded || allowOverwriteFromReset {
            apply(change)
        } else {
            pendingChanges.append(change)
        }
        guard isDirty || !pendingChanges.isEmpty else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Re-derives both views from the document so the daily cap and privacy split apply before sync growth.
    private func apply(_ change: Change) {
        var updated = document
        let calendar: Calendar
        switch change {
        case let .time(seconds, end, sessionCalendar, isPrivate):
            calendar = sessionCalendar
            updated.recordLocal(seconds: seconds, endingAt: end, calendar: calendar, isPrivate: isPrivate)
        case let .finished(bookID, date, finishCalendar, isPrivate):
            calendar = finishCalendar
            updated.markLocalFinished(bookID: bookID, at: date, calendar: calendar, isPrivate: isPrivate)
            if isPrivate, updated.privateFinishedBookIDs.contains(bookID) {
                // Do not leave a reclassified finish visible while the background merge is pending.
                let filtered = publicStats.excludingFinishedBooks([bookID])
                if filtered != publicStats { publicStats = filtered }
            }
        case .reset:
            calendar = ReadingStatsDates.calendar
            updated.reset()
            // A deliberate reset replaces an unreadable file even if memory is already empty.
            isDirty = true
        }
        guard updated != document else { return }
        document = updated
        revision &+= 1
        isDirty = true
        if updated.hasRemoteGrowth {
            deriveDisplay()
        } else {
            deriveTask?.cancel()
            deriveTask = nil
            publish(ReadingStatsDisplay(updated, calendar: calendar))
        }
        onLocalChange?()
    }
}

private actor ReadingStatsFile {
    private enum StorageError: Error { case backupExclusionMissing }
    private var cachedFileURL: URL?

    /// The statistics fields plus their iCloud section, written atomically as one file.
    private struct FileContents: Decodable {
        let document: CloudReadingStatsState

        private enum Key: String, CodingKey { case version }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard try fields.decode(Int.self, forKey: .version) == ReadingStats.currentVersion else {
                throw DecodingError.dataCorruptedError(forKey: .version, in: fields, debugDescription: "Unsupported version")
            }
            document = try CloudReadingStatsState(from: decoder)
        }
    }

    struct Loaded: Sendable {
        let document: CloudReadingStatsState
        let display: ReadingStatsDisplay

        init(document: CloudReadingStatsState = CloudReadingStatsState()) {
            self.document = document
            display = ReadingStatsDisplay(document, calendar: ReadingStatsDates.calendar)
        }
    }

    /// Fresh statistics only when there is no file; any other failure throws (and pauses sync).
    func load() throws -> Loaded {
        let url = try fileURL()
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Loaded()
        } catch let error as NSError
            where (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue)) {
            return Loaded()
        }
        let document = try JSONDecoder().decode(FileContents.self, from: data).document
        return Loaded(document: document)
    }

    func save(_ document: CloudReadingStatsState) throws {
        let url = try fileURL()
        let data = try JSONEncoder().encode(document)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            // The child is replaced atomically, not its backup-excluded parent.
            try verifyBackupExclusion(url.deletingLastPathComponent())
        } catch {
            cachedFileURL = nil
            throw error
        }
    }

    private func fileURL() throws -> URL {
        if let cachedFileURL { return cachedFileURL }
        let manager = FileManager.default
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
        var directory = support.appendingPathComponent("ReadingStats", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try excludeFromBackup(&directory)

        var legacy = support.appendingPathComponent("ReadingStats.json")
        let file = directory.appendingPathComponent(legacy.lastPathComponent)
        if manager.fileExists(atPath: legacy.path) {
            if manager.fileExists(atPath: file.path) {
                // A current file takes precedence; keep any legacy duplicate private.
                try excludeFromBackup(&legacy)
            } else {
                try manager.moveItem(at: legacy, to: file)
            }
        }
        cachedFileURL = file
        return file
    }

    private func excludeFromBackup(_ url: inout URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        try verifyBackupExclusion(url)
    }

    private func verifyBackupExclusion(_ url: URL) throws {
        var url = url
        url.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        guard try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw StorageError.backupExclusionMissing
        }
    }
}
