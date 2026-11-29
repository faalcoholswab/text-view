import Foundation

/// One device's own reading time per day and the books it finished there. Each device writes only
/// its own record (`readingStats.<deviceID>`) and totals are summed over devices, so no device's
/// time is counted twice. A tombstone resets only that device's contribution.
public struct CloudReadingStatsContribution: Codable, Sendable, Hashable {
    public static let maxSecondsPerDay: Double = 86_400
    private static let legacyTimestamp = -Double.greatestFiniteMagnitude

    public let deviceID: String
    /// `ReadingDay.key` → seconds this device read that day.
    public private(set) var secondsByDay: [String: Double]
    /// Book key → `ReadingDay.key` of the day this device first finished it.
    public private(set) var finishedDayByBook: [String: String]

    private struct Version: Codable, Sendable, Hashable {
        var timestamp: TimeInterval
        var secondsByDay: [String: Double]
        var finishedDayByBook: [String: String]
    }

    private struct History: Codable, Sendable, Hashable {
        var versions: [Version]
        var deletedThrough: TimeInterval?
    }

    private var history: History?
    fileprivate var backupSourceIDs: [UUID]?

    public var deletionCutoff: Date? {
        history?.deletedThrough.map { Date(timeIntervalSinceReferenceDate: $0) }
    }

    var latestWrite: Date? {
        guard let timestamp = history?.versions.first?.timestamp, timestamp != Self.legacyTimestamp else { return nil }
        return Date(timeIntervalSinceReferenceDate: timestamp)
    }

    var latestEventTime: TimeInterval {
        (latestWrite ?? deletionCutoff)?.timeIntervalSinceReferenceDate ?? Self.legacyTimestamp
    }

    var hasProvenance: Bool { deletionCutoff != nil || latestWrite != nil }

    public init(deviceID: String, secondsByDay: [String: Double] = [:], finishedDayByBook: [String: String] = [:]) {
        self.deviceID = deviceID
        self.secondsByDay = secondsByDay.compactMapValues(Self.sanitized)
        self.finishedDayByBook = finishedDayByBook
    }

    public init?(envelope: CloudSyncEnvelope) {
        guard envelope.recordKind == .readingStats else { return nil }
        if envelope.isDeleted {
            let prefix = CloudSyncRecordKind.readingStats.recordName(key: "")
            guard envelope.recordID.hasPrefix(prefix), envelope.recordID.count > prefix.count else { return nil }
            self = Self(deviceID: String(envelope.recordID.dropFirst(prefix.count)))
                .discardingVersions(through: envelope.updatedAt)
        } else {
            guard let contribution = try? envelope.decodePayload(Self.self) else { return nil }
            self = contribution
        }
    }

    private enum CodingKeys: String, CodingKey { case deviceID, secondsByDay, finishedDayByBook, history, backupSourceIDs }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            deviceID: try values.decode(String.self, forKey: .deviceID),
            secondsByDay: try values.decodeIfPresent([String: Double].self, forKey: .secondsByDay) ?? [:],
            finishedDayByBook: try values.decodeIfPresent([String: String].self, forKey: .finishedDayByBook) ?? [:]
        )
        if let history = try values.decodeIfPresent(History.self, forKey: .history) {
            self = Self.folding(deviceID: deviceID, versions: history.versions, deletedThrough: history.deletedThrough)
        }
        self = withBackupSources(try values.decodeIfPresent([UUID].self, forKey: .backupSourceIDs))
    }

    public var totalSeconds: Double { secondsByDay.values.reduce(0, +) }

    /// Per-day maximum and earliest finish day: commutative, associative and idempotent, so two
    /// copies of one device's record converge whatever order they arrive in.
    public func merged(with other: CloudReadingStatsContribution) -> CloudReadingStatsContribution {
        guard history != nil || other.history != nil else { return mergingValues(with: other) }
        let cutoff = [history?.deletedThrough, other.history?.deletedThrough].compactMap { $0 }.max()
        // A legacy envelope's timestamp may belong to a merge that included much older values.
        let allVersions = versions(at: Self.legacyTimestamp) + other.versions(at: Self.legacyTimestamp)
        return Self.folding(deviceID: min(deviceID, other.deviceID), versions: allVersions, deletedThrough: cutoff)
            .withBackupSources(backupSourceIDs, other.backupSourceIDs)
    }

    fileprivate func mergingValues(with other: CloudReadingStatsContribution) -> CloudReadingStatsContribution {
        var seconds = secondsByDay
        for (day, value) in other.secondsByDay { seconds[day] = max(seconds[day] ?? 0, value) }
        var finished = finishedDayByBook
        for (book, day) in other.finishedDayByBook { finished[book] = min(finished[book] ?? day, day) }
        return CloudReadingStatsContribution(
            deviceID: min(deviceID, other.deviceID), secondsByDay: seconds, finishedDayByBook: finished
        ).withBackupSources(backupSourceIDs, other.backupSourceIDs)
    }

    fileprivate func withBackupSources(_ first: [UUID]?, _ second: [UUID]? = nil) -> Self {
        guard deletionCutoff == nil, first != nil || second != nil else { return self }
        var result = self
        let sources = Set((first ?? []) + (second ?? []))
        result.backupSourceIDs = sources.isEmpty ? nil : sources.sorted { $0.uuidString < $1.uuidString }
        return result
    }

    public func excluding(bookKeys excluded: Set<String>) -> CloudReadingStatsContribution {
        guard !excluded.isEmpty, !finishedDayByBook.isEmpty else { return self }
        let filtered = finishedDayByBook.filter { !excluded.contains($0.key) }
        guard filtered.count != finishedDayByBook.count else { return self }
        if let history {
            let versions = history.versions.map { version in
                var version = version
                version.finishedDayByBook = version.finishedDayByBook.filter { !excluded.contains($0.key) }
                return version
            }
            return Self.folding(deviceID: deviceID, versions: versions, deletedThrough: history.deletedThrough)
                .withBackupSources(backupSourceIDs)
        }
        return Self(deviceID: deviceID, secondsByDay: secondsByDay, finishedDayByBook: filtered).withBackupSources(backupSourceIDs)
    }

    private func versions(at timestamp: TimeInterval) -> [Version] {
        history?.versions ?? [Version(timestamp: timestamp, secondsByDay: secondsByDay, finishedDayByBook: finishedDayByBook)]
    }

    func versioned(at date: Date) -> Self {
        guard history == nil else { return self }
        var result = self
        result.history = History(versions: versions(at: date.timeIntervalSinceReferenceDate), deletedThrough: nil)
        return result
    }

    func recordingGrowth(from local: Self, at date: Date) -> Self {
        let baseline = local.backupSourceIDs == nil ? self : withBackupSources(backupSourceIDs, local.backupSourceIDs)
        var added: [String: Double] = [:]
        for (day, total) in local.secondsByDay {
            let delta = total - secondsByDay[day, default: 0]
            if delta > 0 { added[day] = delta }
        }
        let finishes = local.finishedDayByBook.filter { key, day in
            finishedDayByBook[key].map { day < $0 } ?? true
        }
        guard !added.isEmpty || !finishes.isEmpty else { return baseline }
        let increment = Self(deviceID: deviceID, secondsByDay: added, finishedDayByBook: finishes)
        return baseline.addingTime(increment.versioned(at: date))
    }

    fileprivate func timeFacts(newSince previous: Self?) -> Self {
        let oldRows = Dictionary(uniqueKeysWithValues: (previous?.versions(at: Self.legacyTimestamp) ?? [])
            .map { ($0.timestamp, $0.secondsByDay) })
        let rows = versions(at: Self.legacyTimestamp).map { row in
            Version(timestamp: row.timestamp, secondsByDay: row.secondsByDay.filter {
                $0.value > (oldRows[row.timestamp]?[$0.key] ?? 0)
            }, finishedDayByBook: [:])
        }
        return Self.folding(deviceID: deviceID, versions: rows, deletedThrough: history?.deletedThrough)
    }

    fileprivate func replacingTime(with time: Self) -> Self {
        let finishes = versions(at: Self.legacyTimestamp).map {
            Version(timestamp: $0.timestamp, secondsByDay: [:], finishedDayByBook: $0.finishedDayByBook)
        }
        return Self.folding(deviceID: deviceID, versions: finishes, deletedThrough: history?.deletedThrough)
            .merged(with: time.timeFacts(newSince: nil))
    }

    fileprivate func backupTime(including local: Self) -> Self {
        // Unissued growth belongs to the known baseline only. A later deletion must be able to remove it.
        let timestamp = history?.deletedThrough?.nextUp ?? Self.legacyTimestamp
        return recordingGrowth(from: local, at: Date(timeIntervalSinceReferenceDate: timestamp)).timeFacts(newSince: nil)
    }

    fileprivate func addingTime(_ other: Self) -> Self {
        // Descending timestamps enumerate every possible surviving suffix on both sides.
        var leftRows = Array(versions(at: Self.legacyTimestamp).reversed())
        var rightRows = Array(other.versions(at: Self.legacyTimestamp).reversed())
        var left: [String: Double] = [:]
        var right: [String: Double] = [:]
        var sums: [Version] = []
        while let stamp = [leftRows.last?.timestamp, rightRows.last?.timestamp].compactMap({ $0 }).max() {
            var seconds: [String: Double] = [:]
            var finishes: [String: String] = [:]
            if leftRows.last?.timestamp == stamp, let row = leftRows.popLast() {
                left.merge(row.secondsByDay, uniquingKeysWith: max)
                for (day, value) in row.secondsByDay {
                    seconds[day] = min(Self.maxSecondsPerDay, value + right[day, default: 0])
                }
                finishes = row.finishedDayByBook
            }
            if rightRows.last?.timestamp == stamp, let row = rightRows.popLast() {
                right.merge(row.secondsByDay, uniquingKeysWith: max)
                for (day, value) in row.secondsByDay {
                    let total = min(Self.maxSecondsPerDay, value + left[day, default: 0])
                    seconds[day] = max(seconds[day, default: 0], total)
                }
                finishes.merge(row.finishedDayByBook, uniquingKeysWith: min)
            }
            sums.append(Version(timestamp: stamp, secondsByDay: seconds, finishedDayByBook: finishes))
        }
        let cutoff = [history?.deletedThrough, other.history?.deletedThrough].compactMap { $0 }.max()
        return Self.folding(deviceID: deviceID, versions: sums, deletedThrough: cutoff)
            .withBackupSources(backupSourceIDs, other.backupSourceIDs)
    }

    func discardingVersions(through date: Date) -> Self {
        let timestamp = date.timeIntervalSinceReferenceDate
        let cutoff = max(timestamp, history?.deletedThrough ?? timestamp)
        return Self.folding(deviceID: deviceID, versions: versions(at: Self.legacyTimestamp), deletedThrough: cutoff)
    }

    func omittingRedundantHistory(at _: Date) -> Self {
        guard history != nil, !hasProvenance else { return self }
        var result = self
        result.history = nil
        return result
    }

    private static func folding(deviceID: String, versions: [Version], deletedThrough: TimeInterval?) -> Self {
        var byTime: [TimeInterval: Version] = [:]
        for version in versions
            where deletedThrough.map({ version.timestamp != Self.legacyTimestamp && version.timestamp > $0 }) ?? true {
            let timestamp = version.timestamp
            if var sameTime = byTime[timestamp] {
                sameTime.secondsByDay.merge(version.secondsByDay, uniquingKeysWith: max)
                sameTime.finishedDayByBook.merge(version.finishedDayByBook, uniquingKeysWith: min)
                byTime[timestamp] = sameTime
            } else {
                byTime[timestamp] = version
            }
        }
        // Even a smaller checkpoint can be independent of local time prepared before the first fetch.
        var seconds: [String: Double] = [:]
        var finished: [String: String] = [:]
        var retained: [Version] = []
        for var version in byTime.values.sorted(by: { $0.timestamp > $1.timestamp }) {
            version.secondsByDay = version.secondsByDay.compactMapValues(Self.sanitized)
            version.finishedDayByBook = version.finishedDayByBook.filter { item in
                finished[item.key].map { item.value < $0 } ?? true
            }
            let preservesProvenance = retained.isEmpty && version.timestamp != Self.legacyTimestamp
            if version.secondsByDay.isEmpty, version.finishedDayByBook.isEmpty, !preservesProvenance { continue }
            seconds.merge(version.secondsByDay, uniquingKeysWith: max)
            finished.merge(version.finishedDayByBook, uniquingKeysWith: min)
            retained.append(version)
        }
        var result = Self(deviceID: deviceID, secondsByDay: seconds, finishedDayByBook: finished)
        if deletedThrough != nil || (retained.first?.timestamp ?? Self.legacyTimestamp) != Self.legacyTimestamp {
            result.history = History(versions: retained, deletedThrough: deletedThrough)
        }
        return result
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
    /// Stable cloud book keys withdrawn into the vault and hidden from exports and merges.
    public private(set) var withdrawnBookKeys: Set<String> = []
    /// Public restore history is display-only and never enters this device's cloud contribution.
    public private(set) var restoredPublicStats: ReadingStats?
    public private(set) var ownBaselineSeconds: [String: Double] = [:]
    public private(set) var ownBaselineFinished: [String: String] = [:]
    private var carriedFinishedDays: [UUID: String] = [:]
    /// The latest cloud copy of this device's own record.
    public private(set) var ownCloud: CloudReadingStatsContribution?
    public private(set) var remote: [String: CloudReadingStatsContribution] = [:]
    private var remoteResetBaseline: [String: CloudReadingStatsContribution] = [:]
    public var remoteBaseline: [String: CloudReadingStatsContribution] {
        guard !withdrawnBookKeys.isEmpty else { return remoteResetBaseline }
        return remoteResetBaseline.mapValues { $0.excluding(bookKeys: withdrawnBookKeys) }
    }
    /// Book key → local book ID, for other devices' finished books.
    public private(set) var finishedBookIDByKey: [String: UUID] = [:]

    private struct LocalCloudExclusion: Codable, Sendable, Hashable {
        var secondsByDay: [String: Double]
        var finishedBookIDs: Set<UUID>
    }

    /// Untimestamped local values already present when the own-record deletion was learned.
    private var localCloudExclusion: LocalCloudExclusion?

    // Independent cloud checkpoints and local earnings are additive from the first capture.
    // Their composed snapshot is kept as a receipt because the journal can echo any subset of it.
    private struct OwnReadingTime: Codable, Sendable, Hashable {
        var base: CloudReadingStatsContribution
        var published: CloudReadingStatsContribution
        var issued: CloudReadingStatsContribution?
        var beforeReset: [String: Double] = [:]

        mutating func discardVersions(through cutoff: Date) {
            base = base.discardingVersions(through: cutoff)
            published = published.discardingVersions(through: cutoff)
            issued = issued?.discardingVersions(through: cutoff)
            // The cutoff excludes all current raw counters. Only these timestamped earnings carry forward.
            beforeReset = published.secondsByDay
        }
    }

    private var ownReadingTime: OwnReadingTime?
    private var statsOwnerID: String?
    private var backupSourceID: UUID?
    private var unboundBackupTime: [UUID: [String: Double]] = [:]

    /// A backup made before sync learns the owner relies on the identifier in this document.
    public var usesProvisionalBackupSource: Bool { statsOwnerID == nil && backupSourceID != nil }

    private func timeAccount(for deviceID: String) -> OwnReadingTime {
        if let account = ownReadingTime, account.base.deviceID == deviceID { return account }
        let empty = CloudReadingStatsContribution(deviceID: deviceID)
        return OwnReadingTime(base: empty, published: empty, beforeReset: ownBaselineSeconds)
    }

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
        } else if local.logs.contains(where: { $0.seconds > 0 }) {
            backupSourceID = UUID()
        }
    }

    // MARK: Local reading

    public mutating func recordLocal(seconds: Double, endingAt end: Date, calendar: Calendar, isPrivate: Bool) {
        guard isPrivate else {
            local.record(seconds: seconds, endingAt: end, calendar: calendar)
            if statsOwnerID == nil, backupSourceID == nil, seconds.isFinite, seconds > 0, end.timeIntervalSinceReferenceDate.isFinite {
                backupSourceID = UUID()
            }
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
        Set(local.logs.flatMap(\.finishedBookIDs)).union(carriedFinishedDays.keys)
    }

    // MARK: Cloud

    /// This device's record: its baseline plus everything read here since, without private time.
    /// Finished books are named only when `bookKey` knows them (never for secret vault books).
    public func ownContribution(deviceID: String, bookKey: (UUID) -> String?) -> CloudReadingStatsContribution {
        let seconds = ownBaselineSeconds.merging(localSeconds(excluding: localCloudExclusion), uniquingKeysWith: +)
        var finished = ownBaselineFinished.filter { !withdrawnBookKeys.contains($0.key) }
        for (id, day) in publicLifetimeFinishDays where !vaultFinishedBookIDs.contains(id) {
            guard let key = bookKey(id), !withdrawnBookKeys.contains(key) else { continue }
            finished[key] = min(finished[key] ?? day, day)
        }
        return CloudReadingStatsContribution(
            deviceID: deviceID, secondsByDay: seconds.mapValues(CloudReadingStatsContribution.rounded),
            finishedDayByBook: finished
        ).withBackupSources(backupSourceID.map { [$0] })
    }

    private var publicLifetimeFinishDays: [UUID: String] {
        // Private classifications apply to the current logs. A private reread can follow a public reset baseline.
        let excluded = privateFinishedBookIDs.union(localCloudExclusion?.finishedBookIDs ?? [])
        var days = carriedFinishedDays
        for log in local.logs {
            for id in log.finishedBookIDs where !excluded.contains(id) {
                days[id] = min(days[id] ?? log.day.key, log.day.key)
            }
        }
        return days
    }

    private func localSeconds(excluding exclusion: LocalCloudExclusion?) -> [String: Double] {
        var seconds: [String: Double] = [:]
        for log in local.logs {
            let day = log.day.key
            let shared = log.seconds - privateSecondsByDay[day, default: 0] - (exclusion?.secondsByDay[day] ?? 0)
            if shared > 0 { seconds[day] = shared }
        }
        return seconds
    }

    /// A read-only preview. The publisher uses prepareOwnContribution to remember what it sent.
    public func ownContribution(
        deviceID: String, capturedAt date: Date, bookKey: (UUID) -> String?
    ) -> CloudReadingStatsContribution {
        var preview = self
        return preview.prepareOwnContribution(deviceID: deviceID, capturedAt: date, bookKey: bookKey)
    }

    /// Remembers the locally authored time before the journal can echo it in a merged record.
    public mutating func prepareOwnContribution(
        deviceID: String, capturedAt date: Date, bookKey: (UUID) -> String?
    ) -> CloudReadingStatsContribution {
        statsOwnerID = deviceID
        let local = ownContribution(deviceID: deviceID, bookKey: bookKey)
        let cached = ownCloud.flatMap { $0.deviceID == deviceID ? $0 : nil }
        let lastEvent = cached?.latestWrite ?? cached?.deletionCutoff
        let stamp = lastEvent.map { max(date, $0.addingTimeInterval(0.001)) } ?? date
        var account = timeAccount(for: deviceID)
        let seconds = account.beforeReset.merging(localSeconds(excluding: localCloudExclusion), uniquingKeysWith: +)
        let earned = CloudReadingStatsContribution(
            deviceID: deviceID, secondsByDay: seconds.mapValues(CloudReadingStatsContribution.rounded)
        )
        let afterLocalWrite = account.published.latestWrite.map { max(stamp, $0.addingTimeInterval(0.001)) } ?? stamp
        account.published = account.published.recordingGrowth(from: earned, at: afterLocalWrite)
        let time = account.base.addingTime(account.published)
        account.issued = time
        ownReadingTime = account
        let finishes = CloudReadingStatsContribution(deviceID: deviceID, finishedDayByBook: local.finishedDayByBook)
        let inherited = CloudReadingStatsContribution(
            deviceID: deviceID, finishedDayByBook: ownBaselineFinished.filter { !withdrawnBookKeys.contains($0.key) }
        )
        let cloud = cached?.merged(with: inherited) ?? inherited
        let snapshot = cloud.recordingGrowth(from: finishes, at: stamp).merged(with: time)
            .withBackupSources(cloud.backupSourceIDs, local.backupSourceIDs)
        if cached == nil, snapshot.secondsByDay.isEmpty, snapshot.finishedDayByBook.isEmpty {
            return snapshot.versioned(at: stamp)
        }
        return snapshot
    }

    /// Folds in a fetched contribution. Returns whether the document changed; the same
    /// contribution again changes nothing.
    @discardableResult
    public mutating func merge(_ contribution: CloudReadingStatsContribution, localDeviceID: String) -> Bool {
        let sanitized = contribution.excluding(bookKeys: withdrawnBookKeys)
        if sanitized.deviceID == localDeviceID {
            let merged = (ownCloud?.merged(with: sanitized) ?? sanitized).excluding(bookKeys: withdrawnBookKeys)
            guard merged != ownCloud else { return false }
            statsOwnerID = localDeviceID
            var account = timeAccount(for: localDeviceID)
            if let cutoff = merged.deletionCutoff, cutoff != ownCloud?.deletionCutoff {
                ownBaselineFinished = [:]
                carriedFinishedDays = [:]
                localCloudExclusion = LocalCloudExclusion(
                    secondsByDay: localSeconds(excluding: nil), finishedBookIDs: localFinishedBookIDs
                )
                account.discardVersions(through: cutoff)
            }
            // A peer can relay our own writes. Only previously unseen observations can add a new base.
            account.base = account.base.merged(with: sanitized.timeFacts(newSince: account.issued))
            ownReadingTime = account
            ownCloud = merged
            bindBackupTime(to: merged)
            ownBaselineSeconds = account.base.secondsByDay.merging(account.beforeReset, uniquingKeysWith: +)
            ownBaselineFinished.merge(merged.finishedDayByBook, uniquingKeysWith: min)
            return true
        }
        let device = sanitized.deviceID
        var merged = (remote[device]?.merged(with: sanitized) ?? sanitized).excluding(bookKeys: withdrawnBookKeys)
        if let cutoff = remoteResetBaseline[device]?.deletionCutoff, merged.deletionCutoff.map({ $0 < cutoff }) ?? true {
            merged = merged.discardingVersions(through: cutoff)
        }
        guard merged != remote[device] else { return false }
        statsOwnerID = localDeviceID
        if ownReadingTime == nil { ownReadingTime = timeAccount(for: localDeviceID) }
        if let cutoff = merged.deletionCutoff, cutoff != remote[device]?.deletionCutoff {
            remoteResetBaseline[device] = remoteResetBaseline[device]?.discardingVersions(through: cutoff)
        }
        remote[device] = merged
        bindBackupTime(to: merged)
        return true
    }

    private mutating func bindBackupTime(to contribution: CloudReadingStatsContribution) {
        let device = contribution.deviceID
        for source in contribution.backupSourceIDs ?? [] {
            guard let days = unboundBackupTime.removeValue(forKey: source) else { continue }
            let credit = CloudReadingStatsContribution(deviceID: device, secondsByDay: days)
            remoteResetBaseline[device] = remoteResetBaseline[device]?.addingTime(credit) ?? credit
        }
    }

    /// Other devices' finished books not resolved to a local book yet.
    public var unresolvedFinishedBookKeys: Set<String> {
        var keys = Set<String>()
        for (device, contribution) in remote {
            let baseline = remoteResetBaseline[device]?.finishedDayByBook ?? [:]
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

    public func backupSnapshot(includeVault: Bool, calendar: Calendar) -> ReadingStats {
        var stats = includeVault ? displayStats(calendar: calendar) : publicDisplayStats(calendar: calendar)
        var checkpoints = remoteResetBaseline.merging(remote) { $0.merged(with: $1) }
            .mapValues { $0.timeFacts(newSince: nil) }
        var bySource = unboundBackupTime
        if let owner = statsOwnerID ?? ownCloud?.deviceID {
            var known = ownCloud.flatMap { $0.deviceID == owner ? $0 : nil } ?? CloudReadingStatsContribution(deviceID: owner)
            if let issued = ownReadingTime?.issued, issued.deviceID == owner { known = known.merged(with: issued) }
            let checkpoint = known.backupTime(including: ownContribution(deviceID: owner) { _ in nil })
            checkpoints[owner] = checkpoints[owner]?.merged(with: checkpoint) ?? checkpoint
            if let source = backupSourceID { bySource[source] = nil }
        } else if let source = backupSourceID {
            let days = ownContribution(deviceID: "", bookKey: { _ in nil }).secondsByDay
            bySource[source, default: [:]].merge(days, uniquingKeysWith: max)
        }
        stats.backupTimeByDevice = checkpoints
        stats.backupTimeBySource = bySource.isEmpty ? nil : bySource
        return stats
    }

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
        var replacement = replacement
        let checkpoints = replacement.backupTimeByDevice
        let sources = replacement.backupTimeBySource
        replacement.backupTimeByDevice = nil
        replacement.backupTimeBySource = nil
        if provenance == .publicOnly {
            // A public backup only names completions of books the restore could match. Public
            // completions shown here for any other book stay shown instead of being replaced away.
            // Only the public projection counts: it drops the compacted local archive, whose
            // provenance is unknown, so preserving must not publish completions from it.
            let keptPublicFinishes = publicDisplayStats(calendar: calendar)
                .finishesOnly(excluding: replacement.allFinishedBookIDs)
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
                    previousPrivate.mergeFinish(bookID: id, at: date, calendar: calendar)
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
        } else {
            return
        }
        if let checkpoints {
            for device in Set(remoteResetBaseline.keys).union(checkpoints.keys) {
                let empty = CloudReadingStatsContribution(deviceID: device)
                let baseline = (remoteResetBaseline[device] ?? empty).replacingTime(with: checkpoints[device] ?? empty)
                remoteResetBaseline[device] = baseline
                if let cutoff = baseline.deletionCutoff {
                    remote[device] = remote[device]?.discardingVersions(through: cutoff)
                }
            }
            unboundBackupTime = sources ?? [:]
            for contribution in remote.values { bindBackupTime(to: contribution) }
            if let cloud = ownCloud { bindBackupTime(to: cloud) }
        }
    }

    private mutating func rebase(local replacement: ReadingStats) {
        // A reset can precede catalog key resolution. Keep eligible IDs for the next capture.
        carriedFinishedDays = publicLifetimeFinishDays
        let own = ownContribution(deviceID: ownCloud?.deviceID ?? "") { _ in nil }
        let carried = (ownCloud.map { $0.mergingValues(with: own) } ?? own).excluding(bookKeys: withdrawnBookKeys)
        ownBaselineSeconds = carried.secondsByDay
        // Withdrawn entries are kept (hidden by `ownContribution`) so leaving the vault restores them.
        ownBaselineFinished = carried.finishedDayByBook.merging(ownBaselineFinished) { min($0, $1) }
        if var account = ownReadingTime {
            account.beforeReset.merge(localSeconds(excluding: localCloudExclusion), uniquingKeysWith: +)
            ownReadingTime = account
        }
        local = replacement
        localCloudExclusion = nil
        restoredPublicStats = nil
        privateSecondsByDay = [:]
        privateFinishedBookIDs = []
        remoteResetBaseline.merge(remote) { $0.merged(with: $1) }
    }

    private func remoteGrowthFinishes(of ids: Set<UUID>, calendar: Calendar) -> [(UUID, Date)] {
        var result: [(UUID, Date)] = []
        for device in remote.keys.sorted() {
            guard let contribution = remote[device] else { continue }
            let baseline = remoteResetBaseline[device]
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
            let baseline = remoteResetBaseline[device]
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
                stats.mergeFinish(bookID: id, at: interval.start.addingTimeInterval(interval.duration / 2), calendar: calendar)
            }
        }
        return stats
    }

    /// Whether `displayStats` differs from `local`, i.e. deriving it is worth doing off the main thread.
    public var hasRemoteGrowth: Bool {
        for (device, contribution) in remote {
            let baseline = remoteResetBaseline[device]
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
        var carriedFinishedDays: [UUID: String]?
        var ownCloud: CloudReadingStatsContribution?
        var localCloudExclusion: LocalCloudExclusion?
        var ownReadingTime: OwnReadingTime?
        var statsOwnerID: String?
        var backupSourceID: UUID?
        var unboundBackupTime: [UUID: [String: Double]]?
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
        carriedFinishedDays = section.carriedFinishedDays ?? [:]
        ownCloud = section.ownCloud?.excluding(bookKeys: withdrawnBookKeys)
        localCloudExclusion = section.localCloudExclusion
        remote = section.remote.mapValues { $0.excluding(bookKeys: withdrawnBookKeys) }
        remoteResetBaseline = section.remoteBaseline
        finishedBookIDByKey = section.finishedBookIDByKey
        ownReadingTime = section.ownReadingTime
        statsOwnerID = section.statsOwnerID ?? ownCloud?.deviceID
        backupSourceID = section.backupSourceID
        unboundBackupTime = section.unboundBackupTime ?? [:]
        if statsOwnerID == nil, backupSourceID == nil,
           !ownBaselineSeconds.isEmpty || !localSeconds(excluding: localCloudExclusion).isEmpty {
            backupSourceID = UUID()
        }
        if ownReadingTime == nil, let owner = statsOwnerID {
            // Old documents have no receipt distinguishing an echo from an independent checkpoint.
            // Preserve their current total and start measuring new local earnings from here.
            let projected = ownContribution(deviceID: owner) { _ in nil }.secondsByDay
            let cloud = ownCloud ?? CloudReadingStatsContribution(deviceID: owner, secondsByDay: projected)
            var extra: [String: Double] = [:]
            for (day, total) in projected {
                let difference = total - cloud.secondsByDay[day, default: 0]
                if difference > 0 { extra[day] = difference }
            }
            ownReadingTime = OwnReadingTime(
                base: cloud.timeFacts(newSince: nil), published: .init(deviceID: cloud.deviceID), beforeReset: extra
            )
            ownBaselineSeconds = projected.merging(cloud.secondsByDay, uniquingKeysWith: max)
            ownBaselineFinished.merge(cloud.finishedDayByBook, uniquingKeysWith: min)
            localCloudExclusion = LocalCloudExclusion(
                secondsByDay: localSeconds(excluding: nil), finishedBookIDs: localCloudExclusion?.finishedBookIDs ?? []
            )
        }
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
            ownBaselineFinished: ownBaselineFinished, carriedFinishedDays: carriedFinishedDays.isEmpty ? nil : carriedFinishedDays,
            ownCloud: ownCloud, localCloudExclusion: localCloudExclusion,
            ownReadingTime: ownReadingTime, statsOwnerID: statsOwnerID,
            backupSourceID: backupSourceID, unboundBackupTime: unboundBackupTime.isEmpty ? nil : unboundBackupTime,
            remote: remote,
            remoteBaseline: remoteResetBaseline, finishedBookIDByKey: finishedBookIDByKey
        ), forKey: .cloudSync)
    }
}
