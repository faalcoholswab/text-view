import Foundation

/// One device's own reading time per day and the books it finished there. Each device writes only
/// its own record (`readingStats.<deviceID>`) and totals are summed over devices, so no device's
/// time is lost; values only grow, and merging the same contribution again never counts twice.
public struct CloudReadingStatsContribution: Codable, Sendable, Hashable {
    public static let maxSecondsPerDay: Double = 86_400

    public let deviceID: String
    /// `ReadingDay.key` → seconds this device read that day.
    public private(set) var secondsByDay: [String: Double]
    /// Book key → `ReadingDay.key` of the day this device first finished it.
    public private(set) var finishedDayByBook: [String: String]

    public init(deviceID: String, secondsByDay: [String: Double] = [:], finishedDayByBook: [String: String] = [:]) {
        self.deviceID = deviceID
        self.secondsByDay = secondsByDay.compactMapValues(Self.sanitized)
        self.finishedDayByBook = finishedDayByBook
    }

    private enum CodingKeys: String, CodingKey { case deviceID, secondsByDay, finishedDayByBook }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            deviceID: try values.decode(String.self, forKey: .deviceID),
            secondsByDay: try values.decodeIfPresent([String: Double].self, forKey: .secondsByDay) ?? [:],
            finishedDayByBook: try values.decodeIfPresent([String: String].self, forKey: .finishedDayByBook) ?? [:]
        )
    }

    public var totalSeconds: Double { secondsByDay.values.reduce(0, +) }

    /// Per-day maximum and earliest finish day: commutative, associative and idempotent, so two
    /// copies of one device's record converge whatever order they arrive in.
    public func merged(with other: CloudReadingStatsContribution) -> CloudReadingStatsContribution {
        var seconds = secondsByDay
        for (day, value) in other.secondsByDay { seconds[day] = max(seconds[day] ?? 0, value) }
        var finished = finishedDayByBook
        for (book, day) in other.finishedDayByBook { finished[book] = min(finished[book] ?? day, day) }
        return CloudReadingStatsContribution(
            deviceID: min(deviceID, other.deviceID), secondsByDay: seconds, finishedDayByBook: finished
        )
    }

    public func excluding(bookKeys excluded: Set<String>) -> CloudReadingStatsContribution {
        guard !excluded.isEmpty, !finishedDayByBook.isEmpty else { return self }
        let filtered = finishedDayByBook.filter { !excluded.contains($0.key) }
        guard filtered.count != finishedDayByBook.count else { return self }
        return CloudReadingStatsContribution(deviceID: deviceID, secondsByDay: secondsByDay, finishedDayByBook: filtered)
    }

    fileprivate static func sanitized(_ value: Double) -> Double? {
        guard value.isFinite, value > 0 else { return nil }
        return min(value, maxSecondsPerDay)
    }

    /// Whole milliseconds keep derived records byte-stable between captures.
    fileprivate static func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
}

/// Reading statistics with their iCloud parts, persisted as one document so a save is atomic:
///
/// - `local`: everything read on this device since the last reset, as shown before syncing;
/// - `privateSecondsByDay` and `privateFinishedBookIDs`: the part of `local` that never leaves
///   the device (secret vault reading, counters restored from a backup that may already contain
///   other devices' time, and statistics recorded before this split existed — display only);
/// - the own baseline: what this device had contributed when it was last reset or restored;
/// - other devices' latest contributions, and their values at the last reset.
///
/// Displayed statistics are derived: local plus each other device's growth since the last reset.
/// `publicDisplayStats` first removes private local counters so they cannot affect the merge.
/// Stored counters aren't changed by either projection.
public struct CloudReadingStatsState: Codable, Sendable, Hashable {
    public private(set) var local: ReadingStats
    public private(set) var privateSecondsByDay: [String: Double] = [:]
    /// Vault completions and completions restored from backup or unclassified legacy data.
    public private(set) var privateFinishedBookIDs: Set<UUID> = []
    /// Catalog-derived classifications survive even after the book is deleted or the stats reset.
    public private(set) var vaultFinishedBookIDs: Set<UUID> = []
    /// Stable cloud book keys withdrawn into the vault; scrubbed from baselines, exports, and merges.
    public private(set) var withdrawnBookKeys: Set<String> = []
    /// Public restore history is display-only and never enters this device's cloud contribution.
    public private(set) var restoredPublicStats: ReadingStats?
    public private(set) var ownBaselineSeconds: [String: Double] = [:]
    public private(set) var ownBaselineFinished: [String: String] = [:]
    /// The latest cloud copy of this device's own record.
    public private(set) var ownCloud: CloudReadingStatsContribution?
    public private(set) var remote: [String: CloudReadingStatsContribution] = [:]
    public private(set) var remoteBaseline: [String: CloudReadingStatsContribution] = [:]
    /// Book key → local book ID, for other devices' finished books.
    public private(set) var finishedBookIDByKey: [String: UUID] = [:]

    public init() {
        self.local = ReadingStats()
    }

    /// Wraps populated statistics with explicit provenance. Unknown provenance defaults to private
    /// (display-only), matching the legacy decoder, so mixed statistics are never exported publicly.
    public init(local: ReadingStats, provenance: ReadingStatsBackupProvenance? = nil) {
        self.local = local
        if provenance != .publicOnly,
           !local.logs.isEmpty || !local.archivedFinishedBookIDs.isEmpty {
            markAllLocalPrivate()
        }
    }

    // MARK: Local reading

    public mutating func recordLocal(seconds: Double, endingAt end: Date, calendar: Calendar, isPrivate: Bool) {
        guard isPrivate else {
            local.record(seconds: seconds, endingAt: end, calendar: calendar)
            return
        }
        let days = Self.dayKeys(seconds: seconds, endingAt: end, calendar: calendar)
        let before = Self.seconds(in: local, days: days)
        local.record(seconds: seconds, endingAt: end, calendar: calendar)
        for (day, value) in Self.seconds(in: local, days: days) {
            let added = value - (before[day] ?? 0)
            if added > 0 { privateSecondsByDay[day] = (privateSecondsByDay[day] ?? 0) + added }
        }
    }

    public mutating func markLocalFinished(bookID: UUID, at date: Date, calendar: Calendar, isPrivate: Bool = false) {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return }
        // One completion is kept per book. For a book classified into the vault, which already hides
        // all of its completions while it is there, a finish recorded publicly before stays the
        // book's public completion: finishing it again in the vault records nothing new, so it must
        // not turn that earlier finish private (leaving the vault then shows it again). Without the
        // classification the private event is the only thing hiding the book, so it applies.
        let hasPublicFinish = vaultFinishedBookIDs.contains(bookID) && !privateFinishedBookIDs.contains(bookID)
            && (local.hasFinished(bookID) || restoredPublicStats?.hasFinished(bookID) == true)
        if restoredPublicStats?.hasFinished(bookID) != true {
            local.markFinished(bookID: bookID, at: date, calendar: calendar)
        }
        // A subsequent public event must not undo a private classification.
        if isPrivate, !hasPublicFinish { privateFinishedBookIDs.insert(bookID) }
    }

    @discardableResult
    public mutating func classifyVaultFinishedBooks(_ ids: Set<UUID>) -> Bool {
        guard !ids.isSubset(of: vaultFinishedBookIDs) else { return false }
        vaultFinishedBookIDs.formUnion(ids)
        return true
    }

    /// Withdraws books by stable cloud key (and optional local IDs). Cached cloud contributions are
    /// scrubbed and future merges filtered, so stale device contributions cannot restore them; they
    /// are fetched again after `restoreWithdrawnBooks`. This device's own baseline finishes and key
    /// resolutions are only hidden (`ownContribution` filters them), so a withdrawal is reversible.
    @discardableResult
    public mutating func withdrawBooks(keys: Set<String>, ids: Set<UUID> = []) -> Bool {
        var changed = false
        if !ids.isSubset(of: vaultFinishedBookIDs) {
            vaultFinishedBookIDs.formUnion(ids)
            changed = true
        }
        guard !keys.isEmpty else { return changed }
        if !keys.isSubset(of: withdrawnBookKeys) {
            withdrawnBookKeys.formUnion(keys)
            changed = true
        }
        if let cloud = ownCloud {
            let scrubbed = cloud.excluding(bookKeys: keys)
            if scrubbed != cloud { ownCloud = scrubbed; changed = true }
        }
        for (device, contribution) in remote {
            let scrubbed = contribution.excluding(bookKeys: keys)
            if scrubbed != contribution { remote[device] = scrubbed; changed = true }
        }
        for (device, contribution) in remoteBaseline {
            let scrubbed = contribution.excluding(bookKeys: keys)
            if scrubbed != contribution { remoteBaseline[device] = scrubbed; changed = true }
        }
        return changed
    }

    /// Re-enables public cloud statistics for books explicitly moved back out of the vault.
    @discardableResult
    public mutating func restoreWithdrawnBooks(keys: Set<String>, ids: Set<UUID> = []) -> Bool {
        var changed = false
        for key in keys where withdrawnBookKeys.remove(key) != nil { changed = true }
        for id in ids where vaultFinishedBookIDs.remove(id) != nil { changed = true }
        return changed
    }

    /// Undoes withdrawals the catalog no longer backs: a vault move that failed or was interrupted
    /// after its withdrawal was saved, or a book that left the vault. `publicBooks` maps each
    /// public book (not being moved into the vault) to its cloud key; a key still used by a vault
    /// book (`vaultBookKeys`) stays withdrawn. Private (vault-time) finishes stay private.
    @discardableResult
    public mutating func reconcileWithdrawals(publicBooks: [UUID: String], vaultBookKeys: Set<String>) -> Bool {
        let ids = vaultFinishedBookIDs.intersection(publicBooks.keys)
        let keys = withdrawnBookKeys.intersection(publicBooks.values).subtracting(vaultBookKeys)
        guard !ids.isEmpty || !keys.isEmpty else { return false }
        return restoreWithdrawnBooks(keys: keys, ids: ids)
    }

    private var hiddenFinishedBookIDs: Set<UUID> {
        privateFinishedBookIDs.union(vaultFinishedBookIDs)
    }

    /// Book IDs this device finished, for `ownContribution`'s key lookup.
    public var localFinishedBookIDs: Set<UUID> {
        Set(local.logs.flatMap(\.finishedBookIDs))
    }

    // MARK: Cloud

    /// This device's record: its baseline plus everything read here since, without private time.
    /// Finished books are named only when `bookKey` knows them (never for secret vault books).
    public func ownContribution(deviceID: String, bookKey: (UUID) -> String?) -> CloudReadingStatsContribution {
        var seconds = ownBaselineSeconds
        for log in local.logs {
            let day = log.day.key
            let shared = log.seconds - (privateSecondsByDay[day] ?? 0)
            if shared > 0 { seconds[day] = (seconds[day] ?? 0) + shared }
        }
        var finished = ownBaselineFinished.filter { !withdrawnBookKeys.contains($0.key) }
        let hiddenFinished = hiddenFinishedBookIDs
        for log in local.logs {
            for id in log.finishedBookIDs where !hiddenFinished.contains(id) {
                guard let key = bookKey(id), !withdrawnBookKeys.contains(key) else { continue }
                finished[key] = min(finished[key] ?? log.day.key, log.day.key)
            }
        }
        return CloudReadingStatsContribution(
            deviceID: deviceID, secondsByDay: seconds.mapValues(CloudReadingStatsContribution.rounded),
            finishedDayByBook: finished
        )
    }

    /// Folds in a fetched contribution. Returns whether the document changed; the same
    /// contribution again changes nothing.
    @discardableResult
    public mutating func merge(_ contribution: CloudReadingStatsContribution, localDeviceID: String) -> Bool {
        let sanitized = contribution.excluding(bookKeys: withdrawnBookKeys)
        if sanitized.deviceID == localDeviceID {
            let merged = (ownCloud?.merged(with: sanitized) ?? sanitized).excluding(bookKeys: withdrawnBookKeys)
            guard merged != ownCloud else { return false }
            ownCloud = merged
            return true
        }
        let merged = (remote[sanitized.deviceID]?.merged(with: sanitized) ?? sanitized).excluding(bookKeys: withdrawnBookKeys)
        guard merged != remote[sanitized.deviceID] else { return false }
        remote[sanitized.deviceID] = merged
        return true
    }

    /// Other devices' finished books not resolved to a local book yet.
    public var unresolvedFinishedBookKeys: Set<String> {
        var keys = Set<String>()
        for (device, contribution) in remote {
            let baseline = remoteBaseline[device]?.finishedDayByBook ?? [:]
            for key in contribution.finishedDayByBook.keys where baseline[key] == nil && finishedBookIDByKey[key] == nil {
                keys.insert(key)
            }
        }
        return keys
    }

    @discardableResult
    public mutating func resolveFinishedBooks(_ ids: [String: UUID]) -> Bool {
        var changed = false
        for (key, id) in ids where finishedBookIDByKey[key] != id {
            finishedBookIDByKey[key] = id
            changed = true
        }
        return changed
    }

    // MARK: Reset and restore

    /// Clears what is shown. This device's contribution keeps its total so far, so other
    /// devices lose nothing; other devices' time read before the reset is not shown again.
    public mutating func reset() {
        rebase(local: ReadingStats())
    }

    /// Moves the sync baselines without re-uploading restored counters. Only explicitly public
    /// snapshots can be shown while locked; mixed/unknown statistics are ignored for locked restore.
    public mutating func restore(
        _ replacement: ReadingStats, provenance: ReadingStatsBackupProvenance? = nil,
        preservePrivate: Bool = false, calendar: Calendar = .current
    ) {
        if provenance == .publicOnly {
            // A public backup only names completions of books the restore could match. Public
            // completions shown here for any other book stay shown instead of being replaced away.
            // Only the public projection counts: it drops the compacted local archive, whose
            // provenance is unknown, so preserving must not publish completions from it.
            let hiddenBefore = hiddenFinishedBookIDs
            var keptPublicFinishes = local.publicProjection(
                privateSecondsByDay: privateSecondsByDay, privateFinishedBookIDs: hiddenBefore
            ).finishesOnly(excluding: [])
            if let history = restoredPublicStats?.finishesOnly(excluding: hiddenBefore) {
                keptPublicFinishes = keptPublicFinishes.addingDisplayHistory(history, calendar: calendar)
            }
            keptPublicFinishes = keptPublicFinishes.excludingFinishedBooks(replacement.allFinishedBookIDs)
            let previousPrivateIDs = preservePrivate ? privateFinishedBookIDs : []
            var previousPrivate: ReadingStats
            if preservePrivate {
                let hidden = hiddenFinishedBookIDs
                let localPrivate = local.privateProjection(
                    secondsByDay: privateSecondsByDay, finishedBookIDs: hidden, preserveUnclassifiedArchive: true
                )
                let publicHistoryFinishes = restoredPublicStats?.privateProjection(
                    secondsByDay: [:], finishedBookIDs: hidden, preserveUnclassifiedArchive: false
                )
                previousPrivate = publicHistoryFinishes.map {
                    localPrivate.addingDisplayHistory($0, calendar: calendar)
                } ?? localPrivate
                // Rebasing drops remote growth, so keep hidden finishes known only from other devices.
                for (id, date) in remoteGrowthFinishes(of: hidden, calendar: calendar) {
                    previousPrivate.markFinished(bookID: id, at: date, calendar: calendar)
                }
            } else {
                previousPrivate = ReadingStats()
            }
            rebase(local: previousPrivate)
            markAllLocalPrivate()
            privateFinishedBookIDs.formUnion(previousPrivateIDs)
            restoredPublicStats = replacement.addingDisplayHistory(keptPublicFinishes, calendar: calendar)
        } else if !preservePrivate {
            rebase(local: replacement)
            markAllLocalPrivate()
        }
    }

    private mutating func rebase(local replacement: ReadingStats) {
        // Finished books since the last capture are not known by key here; the cloud copy is.
        let own = ownContribution(deviceID: ownCloud?.deviceID ?? "") { _ in nil }
        let carried = (ownCloud.map { $0.merged(with: own) } ?? own).excluding(bookKeys: withdrawnBookKeys)
        ownBaselineSeconds = carried.secondsByDay
        // Withdrawn entries are kept (hidden by `ownContribution`) so leaving the vault restores them.
        ownBaselineFinished = carried.finishedDayByBook.merging(ownBaselineFinished) { min($0, $1) }
        local = replacement
        restoredPublicStats = nil
        privateSecondsByDay = [:]
        privateFinishedBookIDs = []
        remoteBaseline = remote
    }

    private func remoteGrowthFinishes(of ids: Set<UUID>, calendar: Calendar) -> [(UUID, Date)] {
        var result: [(UUID, Date)] = []
        for device in remote.keys.sorted() {
            guard let contribution = remote[device] else { continue }
            let baseline = remoteBaseline[device]
            for (key, day) in contribution.finishedDayByBook.sorted(by: { $0.key < $1.key })
                where baseline?.finishedDayByBook[key] == nil {
                guard let id = finishedBookIDByKey[key], ids.contains(id),
                      let interval = Self.dayInterval(day, calendar: calendar) else { continue }
                result.append((id, interval.start.addingTimeInterval(interval.duration / 2)))
            }
        }
        return result
    }

    /// Everything in `local` becomes display-only (restored or unclassified data).
    private mutating func markAllLocalPrivate() {
        privateFinishedBookIDs.formUnion(local.archivedFinishedBookIDs)
        for log in local.logs {
            if log.seconds > 0 { privateSecondsByDay[log.day.key] = log.seconds }
            privateFinishedBookIDs.formUnion(log.finishedBookIDs)
        }
    }

    // MARK: Display

    /// Local statistics plus every other device's growth since the last reset.
    public func displayStats(calendar: Calendar) -> ReadingStats {
        let base = restoredPublicStats?.addingDisplayHistory(local, calendar: calendar) ?? local
        return displayStats(startingWith: base, excludingFinishedBooks: [], calendar: calendar)
    }

    /// Removes private counters before remote growth fills the remaining daily capacity.
    public func publicDisplayStats(calendar: Calendar) -> ReadingStats {
        let hidden = hiddenFinishedBookIDs
        let publicLocal = local.publicProjection(privateSecondsByDay: privateSecondsByDay, privateFinishedBookIDs: hidden)
        let base = restoredPublicStats?.excludingFinishedBooks(hidden).addingDisplayHistory(publicLocal, calendar: calendar)
            ?? publicLocal
        return displayStats(startingWith: base, excludingFinishedBooks: hidden, calendar: calendar)
    }

    private func displayStats(
        startingWith local: ReadingStats, excludingFinishedBooks excludedIDs: Set<UUID>, calendar: Calendar
    ) -> ReadingStats {
        var stats = local
        for device in remote.keys.sorted() {
            guard let contribution = remote[device] else { continue }
            let baseline = remoteBaseline[device]
            for day in contribution.secondsByDay.keys.sorted() {
                let added = (contribution.secondsByDay[day] ?? 0) - (baseline?.secondsByDay[day] ?? 0)
                guard added > 0, let end = Self.dayInterval(day, calendar: calendar)?.end else { continue }
                var remaining = added
                while remaining > 0 {
                    // `record` caps one session; an end at midnight books the time on the day before it.
                    let chunk = min(remaining, ReadingStats.maxSessionSeconds)
                    stats.record(seconds: chunk, endingAt: end, calendar: calendar)
                    remaining -= chunk
                }
            }
            for (key, day) in contribution.finishedDayByBook.sorted(by: { $0.key < $1.key })
                where baseline?.finishedDayByBook[key] == nil {
                guard let id = finishedBookIDByKey[key], !excludedIDs.contains(id),
                      let interval = Self.dayInterval(day, calendar: calendar) else { continue }
                stats.markFinished(bookID: id, at: interval.start.addingTimeInterval(interval.duration / 2), calendar: calendar)
            }
        }
        return stats
    }

    /// Whether `displayStats` differs from `local`, i.e. deriving it is worth doing off the main thread.
    public var hasRemoteGrowth: Bool {
        for (device, contribution) in remote {
            let baseline = remoteBaseline[device]
            for (day, value) in contribution.secondsByDay where value > (baseline?.secondsByDay[day] ?? 0) { return true }
            for key in contribution.finishedDayByBook.keys where baseline?.finishedDayByBook[key] == nil { return true }
        }
        return false
    }

    // MARK: Days

    /// The local calendar day named by a `ReadingDay.key` (`YYYY-MM-DD`, a leading `-` for BCE).
    public static func dayInterval(_ key: String, calendar: Calendar) -> DateInterval? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 3, let month = Int(parts[parts.count - 2]), let day = Int(parts[parts.count - 1]),
              let year = Int(parts.dropLast(2).joined(separator: "-")),
              let noon = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)),
              ReadingDay(date: noon, calendar: calendar).key == key else { return nil }
        return calendar.dateInterval(of: .day, for: noon)
    }

    /// The days a session of `seconds` ending at `end` can touch (`record` caps a session).
    private static func dayKeys(seconds: Double, endingAt end: Date, calendar: Calendar) -> Set<String> {
        let span = seconds.isFinite ? min(max(seconds, 0), ReadingStats.maxSessionSeconds) : 0
        var keys: Set<String> = [ReadingDay(date: end, calendar: calendar).key]
        var offset: TimeInterval = 0
        while offset < span + 3600 {
            keys.insert(ReadingDay(date: end.addingTimeInterval(-min(offset, span + 1)), calendar: calendar).key)
            offset += 1800
        }
        return keys
    }

    private static func seconds(in stats: ReadingStats, days: Set<String>) -> [String: Double] {
        var result: [String: Double] = [:]
        for log in stats.logs.reversed() {
            let key = log.day.key
            if days.contains(key) { result[key] = log.seconds }
            if result.count == days.count { break }
        }
        return result
    }

    // MARK: Coding

    /// Stored beside the `ReadingStats` fields, so the file stays readable as plain statistics.
    private struct CloudSection: Codable, Hashable {
        var privateSecondsByDay: [String: Double]
        var privateFinishedBookIDs: Set<UUID>
        var vaultFinishedBookIDs: Set<UUID>?
        var withdrawnBookKeys: Set<String>?
        var restoredPublicStats: ReadingStats?
        var ownBaselineSeconds: [String: Double]
        var ownBaselineFinished: [String: String]
        var ownCloud: CloudReadingStatsContribution?
        var remote: [String: CloudReadingStatsContribution]
        var remoteBaseline: [String: CloudReadingStatsContribution]
        var finishedBookIDByKey: [String: UUID]
    }

    private enum SectionKey: String, CodingKey { case cloudSync }

    public init(from decoder: Decoder) throws {
        local = try ReadingStats(from: decoder)
        let values = try decoder.container(keyedBy: SectionKey.self)
        guard let section = try values.decodeIfPresent(CloudSection.self, forKey: .cloudSync) else {
            // Statistics saved before the cloud split: their provenance is unknown, so display only.
            markAllLocalPrivate()
            return
        }
        privateSecondsByDay = section.privateSecondsByDay
        privateFinishedBookIDs = section.privateFinishedBookIDs
        vaultFinishedBookIDs = section.vaultFinishedBookIDs ?? []
        withdrawnBookKeys = section.withdrawnBookKeys ?? []
        restoredPublicStats = section.restoredPublicStats
        ownBaselineSeconds = section.ownBaselineSeconds
        ownBaselineFinished = section.ownBaselineFinished
        ownCloud = section.ownCloud?.excluding(bookKeys: withdrawnBookKeys)
        remote = section.remote.mapValues { $0.excluding(bookKeys: withdrawnBookKeys) }
        remoteBaseline = section.remoteBaseline.mapValues { $0.excluding(bookKeys: withdrawnBookKeys) }
        finishedBookIDByKey = section.finishedBookIDByKey
    }

    public func encode(to encoder: Encoder) throws {
        try local.encode(to: encoder)
        var values = encoder.container(keyedBy: SectionKey.self)
        try values.encode(CloudSection(
            privateSecondsByDay: privateSecondsByDay, privateFinishedBookIDs: privateFinishedBookIDs,
            vaultFinishedBookIDs: vaultFinishedBookIDs.isEmpty ? nil : vaultFinishedBookIDs,
            withdrawnBookKeys: withdrawnBookKeys.isEmpty ? nil : withdrawnBookKeys,
            restoredPublicStats: restoredPublicStats,
            ownBaselineSeconds: ownBaselineSeconds,
            ownBaselineFinished: ownBaselineFinished, ownCloud: ownCloud, remote: remote,
            remoteBaseline: remoteBaseline, finishedBookIDByKey: finishedBookIDByKey
        ), forKey: .cloudSync)
    }
}
