import Foundation

public enum CloudSyncMergeDecision: Sendable, Hashable {
    case unchanged
    case acceptRemote(CloudSyncEnvelope)
    case keepLocal(CloudSyncEnvelope)
    case merged(CloudSyncEnvelope)
    case revoked
}

public enum CloudSyncConflictResolver {
    public static func resolve(local: CloudSyncEnvelope?, remote: CloudSyncEnvelope) -> CloudSyncMergeDecision {
        guard let local else { return .acceptRemote(remote) }
        if local == remote { return .unchanged }
        if let combined = joinedStats(local, remote) ?? mergedProgress(local, remote) {
            if local.recordKind == .readingStats {
                if combined == remote { return .acceptRemote(remote) }
                if combined == local { return .keepLocal(local) }
            } else {
                if combined.payload == remote.payload { return .acceptRemote(remote) }
                if combined.payload == local.payload { return .keepLocal(local) }
            }
            return .merged(combined)
        }
        return lastWriterWins(local, remote) == local ? .keepLocal(local) : .acceptRemote(remote)
    }

    public static func preferred(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope {
        joinedStats(a, b) ?? mergedProgress(a, b) ?? lastWriterWins(a, b)
    }

    public static func lastWriterWins(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt ? a : b }
        if a.isDeleted != b.isDeleted { return a.isDeleted ? a : b }
        if a.deviceID != b.deviceID { return a.deviceID > b.deviceID ? a : b }
        if a.payload != b.payload {
            return b.payload.lexicographicallyPrecedes(a.payload) ? a : b
        }
        if a.version != b.version { return a.version > b.version ? a : b }
        guard let bKey = b.bookKey else { return a }
        guard let aKey = a.bookKey else { return b }
        return aKey >= bKey ? a : b
    }

    public static func combined(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        mergedProgress(a, b) ?? mergedStats(a, b)
    }

    public static func mergedProgress(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        guard a.recordKind == .readingProgress, b.recordKind == .readingProgress, !(a.isDeleted && b.isDeleted) else {
            return nil
        }
        var bookKey: String?
        var candidates: [CloudReadingProgressCandidate] = []
        var cutoffs: [Date] = []
        for envelope in [a, b] {
            guard !envelope.isDeleted else {
                cutoffs.append(envelope.updatedAt)
                continue
            }
            guard let payload = try? envelope.decodePayload(CloudReadingProgressPayload.self) else { return nil }
            bookKey = bookKey ?? payload.bookKey
            candidates += payload.candidates(recordedIn: envelope)
            cutoffs += payload.deletedThrough.map { [$0] } ?? []
        }
        guard let bookKey else { return nil }
        guard let joined = CloudReadingProgressMerge.state(
            bookKey: bookKey, candidates: candidates, deletedThrough: cutoffs.max()
        ) else { return [a, b].first(where: \.isDeleted) }
        return try? CloudReadingProgressMerge.envelope(recordID: a.recordID, state: joined)
    }

    public static func mergedStats(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        guard !a.isDeleted, !b.isDeleted else { return nil }
        return joinedStats(a, b)
    }

    private static func joinedStats(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        guard let first = CloudReadingStatsContribution(envelope: a),
              let second = CloudReadingStatsContribution(envelope: b) else { return nil }
        if a == b { return a }
        // A relay's clock cannot move a value across a deletion boundary.
        let winner: CloudSyncEnvelope
        if first.latestEventTime != second.latestEventTime {
            winner = first.latestEventTime > second.latestEventTime ? a : b
        } else if a.isDeleted != b.isDeleted {
            winner = a.isDeleted ? a : b
        } else {
            winner = lastWriterWins(a, b)
        }
        if winner.isDeleted || (!a.isDeleted && !b.isDeleted && a.payload == b.payload) { return winner }
        let joined = first.merged(with: second)
        guard let payload = try? CloudSyncCoding.encode(joined) else { return nil }
        var result = winner
        result.payload = payload
        return result
    }
}

// A missing record counts as deleted only inside the captured scope.
public enum CloudSyncCaptureScope: Sendable, Hashable {
    case complete(Set<CloudSyncRecordKind>)
    case partial(bookKeys: Set<String>, recordIDs: Set<String>)

    public func covers(_ envelope: CloudSyncEnvelope) -> Bool {
        switch self {
        case let .complete(kinds):
            return kinds.contains(envelope.recordKind)
        case let .partial(bookKeys, recordIDs):
            if recordIDs.contains(envelope.recordID) { return true }
            let kind = envelope.recordKind
            guard kind.isBookScoped || kind == .bookMeta, let key = envelope.bookKey else { return false }
            return bookKeys.contains(key)
        }
    }
}

public struct CloudSyncCaptureResult: Sendable, Hashable {
    public var queued: [String] = []
    public var deletes: [String] = []

    public init() {}
}

public struct CloudSyncDueChanges: Sendable, Hashable {
    public var saves: [String] = []
    public var deletes: [String] = []

    public init() {}

    public var isEmpty: Bool { saves.isEmpty && deletes.isEmpty }
}

public struct CloudSyncJournal: Codable, Sendable, Hashable {
    public struct PendingUpload: Codable, Sendable, Hashable {
        public var envelope: CloudSyncEnvelope
        public var attempts: Int
        public var notBefore: Date?
        public var generation: UInt64
        fileprivate var awaitsHandoff: Bool?

        public init(envelope: CloudSyncEnvelope, attempts: Int, notBefore: Date?, generation: UInt64 = 0) {
            self.envelope = envelope
            self.attempts = attempts
            self.notBefore = notBefore
            self.generation = generation
        }

        private enum CodingKeys: String, CodingKey { case envelope, attempts, notBefore, generation, awaitsHandoff }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            envelope = try values.decode(CloudSyncEnvelope.self, forKey: .envelope)
            attempts = try values.decode(Int.self, forKey: .attempts)
            notBefore = try values.decodeIfPresent(Date.self, forKey: .notBefore)
            generation = try values.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
            awaitsHandoff = try values.decodeIfPresent(Bool.self, forKey: .awaitsHandoff)
        }
    }

    public struct PendingDelete: Codable, Sendable, Hashable {
        public var recordType: String
        public var attempts: Int
        public var notBefore: Date?
        public var generation: UInt64

        public init(recordType: String, attempts: Int, notBefore: Date?, generation: UInt64 = 0) {
            self.recordType = recordType
            self.attempts = attempts
            self.notBefore = notBefore
            self.generation = generation
        }

        private enum CodingKeys: String, CodingKey { case recordType, attempts, notBefore, generation }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            recordType = try values.decode(String.self, forKey: .recordType)
            attempts = try values.decode(Int.self, forKey: .attempts)
            notBefore = try values.decodeIfPresent(Date.self, forKey: .notBefore)
            generation = try values.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
        }
    }

    public struct MirrorEntry: Codable, Sendable, Hashable {
        public var envelope: CloudSyncEnvelope
        // Last captured/applied digest; not necessarily the pending envelope's digest.
        public var localDigest: String?
        public var needsApply: Bool
        public var serverSystemFields: Data?
        public var unresolved: CloudSyncUnresolvedReferences?
        var republishedDuringDeletionCheck: Bool?
    }

    private struct DeferredBookRecord: Codable, Sendable, Hashable {
        var envelope: CloudSyncEnvelope
        var serverSystemFields: Data?
        var predatesDeletionNotice: Bool?
    }

    public static let baseRetryDelay: TimeInterval = 2
    public static let maxRetryDelay: TimeInterval = 15 * 60
    private static let maxRetryExponent = Int(ceil(log2(maxRetryDelay / baseRetryDelay)))

    public private(set) var pending: [String: PendingUpload] = [:]
    public private(set) var pendingDeletes: [String: PendingDelete] = [:]
    public private(set) var pendingDeletionChecks: [String: UInt64] = [:]
    private var locallyWithdrawnRecordIDs: Set<String> = []
    public private(set) var mirror: [String: MirrorEntry] = [:]
    public private(set) var hiddenBookKeys: Set<String> = []
    public private(set) var stoppedBookKeys: Set<String> = []
    private var deferredBookRecords: [String: [DeferredBookRecord]] = [:]
    public private(set) var withdrawnBookKeys: Set<String> = []
    public private(set) var pendingAssetRemovals: Set<String> = []
    public private(set) var operationGeneration: UInt64 = 0
    // Opaque CKSyncEngine.State.Serialization, encoded by the app.
    public var engineState: Data?

    private enum CodingKeys: String, CodingKey {
        case pending, pendingDeletes, pendingDeletionChecks, mirror, hiddenBookKeys, stoppedBookKeys, withdrawnBookKeys
        case pendingAssetRemovals, operationGeneration, engineState, deferredBookRecords, locallyWithdrawnRecordIDs
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pending = try values.decodeIfPresent([String: PendingUpload].self, forKey: .pending) ?? [:]
        pendingDeletes = try values.decodeIfPresent([String: PendingDelete].self, forKey: .pendingDeletes) ?? [:]
        pendingDeletionChecks = try values.decodeIfPresent([String: UInt64].self, forKey: .pendingDeletionChecks) ?? [:]
        mirror = try values.decodeIfPresent([String: MirrorEntry].self, forKey: .mirror) ?? [:]
        // Older journals forgot which live records had been republished after a withdrawal.
        locallyWithdrawnRecordIDs = try values.decodeIfPresent(Set<String>.self, forKey: .locallyWithdrawnRecordIDs)
            ?? Set(mirror.values.filter { $0.envelope.bookKey != nil }.map { $0.envelope.recordID }).union(pendingDeletes.keys)
        hiddenBookKeys = try values.decodeIfPresent(Set<String>.self, forKey: .hiddenBookKeys) ?? []
        stoppedBookKeys = try values.decodeIfPresent(Set<String>.self, forKey: .stoppedBookKeys) ?? []
        withdrawnBookKeys = try values.decodeIfPresent(Set<String>.self, forKey: .withdrawnBookKeys) ?? []
        pendingAssetRemovals = try values.decodeIfPresent(Set<String>.self, forKey: .pendingAssetRemovals) ?? []
        operationGeneration = try values.decodeIfPresent(UInt64.self, forKey: .operationGeneration) ?? 0
        engineState = try values.decodeIfPresent(Data.self, forKey: .engineState)
        deferredBookRecords = try values.decodeIfPresent([String: [DeferredBookRecord]].self, forKey: .deferredBookRecords) ?? [:]
        scrubReadingStats()
    }

    public var pendingChangeCount: Int { pending.count + pendingDeletes.count }

    private mutating func nextGeneration() -> UInt64 {
        operationGeneration &+= 1
        if operationGeneration == 0 { operationGeneration = 1 }
        return operationGeneration
    }

    private func isBlockedFromUpload(_ envelope: CloudSyncEnvelope) -> Bool {
        let kind = envelope.recordKind
        guard kind.isBookScoped || kind == .bookMeta, let key = envelope.bookKey else { return false }
        return hiddenBookKeys.contains(key) || stoppedBookKeys.contains(key)
    }

    public mutating func enqueue(_ envelope: CloudSyncEnvelope, localDigest: String?) {
        guard !isBlockedFromUpload(envelope) else { return }
        if let key = envelope.bookKey, withdrawnBookKeys.contains(key) {
            locallyWithdrawnRecordIDs.insert(envelope.recordID)
        }
        var stored = envelope
        if envelope.recordKind == .readingStats {
            if let known = mirror[envelope.recordID]?.envelope {
                stored = CloudSyncConflictResolver.preferred(known, envelope)
            }
            stored = Self.scrubbingReadingStats(stored, excluding: excludedReadingStatsBookKeys)
        }
        let needsApply = envelope.recordKind == .readingStats
            && (stored != envelope || mirror[envelope.recordID]?.needsApply == true)
        store(stored, localDigest: localDigest, needsApply: needsApply)
        replacePending(stored)
        pendingDeletes[envelope.recordID] = nil
    }

    private mutating func replacePending(_ envelope: CloudSyncEnvelope) {
        let previous = pending[envelope.recordID]
        var upload = PendingUpload(
            envelope: envelope, attempts: previous?.attempts ?? 0, notBefore: previous?.notBefore,
            generation: nextGeneration()
        )
        upload.awaitsHandoff = previous?.awaitsHandoff
        pending[envelope.recordID] = upload
    }

    public func batchEnvelope(for recordID: String, now: Date) -> CloudSyncEnvelope? {
        guard let upload = pending[recordID], !isBlockedFromUpload(upload.envelope),
              upload.notBefore.map({ $0 <= now }) ?? true else { return nil }
        return upload.envelope
    }

    public func pendingUploadGeneration(for recordID: String) -> UInt64? {
        pending[recordID]?.generation
    }

    public func pendingDeleteGeneration(for recordID: String) -> UInt64? {
        pendingDeletes[recordID]?.generation
    }

    public func isDeleteDue(_ recordID: String, now: Date) -> Bool {
        guard let delete = pendingDeletes[recordID] else { return false }
        return delete.notBefore.map { $0 <= now } ?? true
    }

    public mutating func promoteDue(now: Date, includingFresh: Bool = true) -> CloudSyncDueChanges {
        var due = CloudSyncDueChanges()
        for (id, upload) in pending where !isBlockedFromUpload(upload.envelope)
            && (upload.notBefore.map({ $0 <= now }) ?? (includingFresh || upload.awaitsHandoff == true)) {
            pending[id]?.notBefore = nil
            pending[id]?.awaitsHandoff = nil
            due.saves.append(id)
        }
        for (id, delete) in pendingDeletes where delete.notBefore.map({ $0 <= now }) ?? includingFresh {
            pendingDeletes[id]?.notBefore = nil
            due.deletes.append(id)
        }
        due.saves = Self.ordered(due.saves.compactMap { pending[$0]?.envelope })
        due.deletes.sort()
        return due
    }

    // On true, hand a newer save to the engine.
    @discardableResult
    public mutating func acknowledge(_ saved: CloudSyncEnvelope, serverSystemFields: Data?, generation: UInt64? = nil) -> Bool {
        let id = saved.recordID
        let dispatched = pending[id].map { upload in
            upload.envelope == saved && (generation == nil || generation == upload.generation)
        } ?? false
        refreshDeletionCheck(after: saved, serverSystemFields: serverSystemFields, acknowledgedSave: dispatched)
        guard !isBlockedFromUpload(saved) else { return false }
        guard let upload = pending[id] else {
            if mirror[id]?.envelope == saved {
                if let serverSystemFields { mirror[id]?.serverSystemFields = serverSystemFields }
                if saved.recordKind == .bookMeta, !saved.isDeleted, let key = saved.bookKey {
                    withdrawnBookKeys.remove(key)
                }
            }
            return false
        }
        if let generation, upload.generation != generation {
            if let serverSystemFields { mirror[id]?.serverSystemFields = serverSystemFields }
            return true
        }
        if dispatched {
            if let serverSystemFields { mirror[id]?.serverSystemFields = serverSystemFields }
            if saved.recordKind == .bookMeta, !saved.isDeleted, let key = saved.bookKey {
                withdrawnBookKeys.remove(key)
            }
            pending[id] = nil
            return false
        }
        if let serverSystemFields { mirror[id]?.serverSystemFields = serverSystemFields }
        return true
    }

    public mutating func acknowledgeDelete(recordID: String, generation: UInt64? = nil) {
        if let generation, let current = pendingDeletes[recordID], current.generation != generation {
            return
        }
        pendingDeletes[recordID] = nil
    }

    @discardableResult
    public mutating func recordFailure(recordID: String, now: Date, retryAfter: TimeInterval? = nil) -> Date? {
        if var upload = pending[recordID] {
            upload.attempts = Self.nextRetryAttempt(after: upload.attempts)
            let retry = now.addingTimeInterval(Self.delay(attempts: upload.attempts, retryAfter: retryAfter))
            upload.notBefore = retry
            pending[recordID] = upload
            return retry
        }
        if var delete = pendingDeletes[recordID] {
            delete.attempts = Self.nextRetryAttempt(after: delete.attempts)
            let retry = now.addingTimeInterval(Self.delay(attempts: delete.attempts, retryAfter: retryAfter))
            delete.notBefore = retry
            pendingDeletes[recordID] = delete
            return retry
        }
        return nil
    }

    // Resend immediately only on true.
    @discardableResult
    public mutating func recordRecovery(recordID: String, now: Date, retryAfter: TimeInterval? = nil) -> Bool {
        guard var upload = pending[recordID] else { return false }
        guard upload.attempts == 0, upload.notBefore == nil else {
            recordFailure(recordID: recordID, now: now, retryAfter: retryAfter)
            return false
        }
        upload.attempts = 1
        pending[recordID] = upload
        return true
    }

    // Only on true may a resend use the older server record's system fields.
    @discardableResult
    public mutating func resolveForeignVersion(
        recordID: String, serverVersion: Int?, serverSystemFields: Data, now: Date, retryAfter: TimeInterval? = nil
    ) -> Bool {
        guard pending[recordID] != nil else { return false }
        guard let serverVersion, serverVersion < CloudSyncEnvelope.currentVersion else {
            recordFailure(recordID: recordID, now: now, retryAfter: retryAfter)
            return false
        }
        mirror[recordID]?.serverSystemFields = serverSystemFields
        return true
    }

    private static func nextRetryAttempt(after attempts: Int) -> Int {
        min(max(0, attempts), maxRetryExponent) + 1
    }

    public static func retryDelay(afterAttempts attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        let exponent = Double(min(attempts - 1, maxRetryExponent))
        return min(maxRetryDelay, baseRetryDelay * pow(2, exponent))
    }

    private static func delay(attempts: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let server = retryAfter.flatMap { $0.isFinite && $0 > 0 ? min($0, 24 * 60 * 60) : nil } ?? 0
        return max(retryDelay(afterAttempts: attempts), server)
    }

    public var nextRetryDate: Date? {
        (pending.values.compactMap(\.notBefore) + pendingDeletes.values.compactMap(\.notBefore)).min()
    }

    public mutating func clearServerSystemFields(recordID: String) {
        mirror[recordID]?.serverSystemFields = nil
    }

    public mutating func requeueAll(afterZoneReset: Bool = false) {
        if afterZoneReset {
            while let (id, generation) = pendingDeletionChecks.first {
                resolveDeletionCheck(recordID: id, generation: generation, exists: true)
            }
        }
        for (id, entry) in mirror {
            guard !isBlockedFromUpload(entry.envelope) else { continue }
            mirror[id]?.serverSystemFields = nil
            if pending[id] == nil {
                pending[id] = PendingUpload(
                    envelope: entry.envelope, attempts: 0, notBefore: nil, generation: nextGeneration()
                )
            }
        }
    }

    public mutating func reset() {
        self = CloudSyncJournal()
    }

    /// Forgets what this device synced but still finishes taking vault books out of iCloud.
    public mutating func resetKeepingWithdrawals() {
        var next = CloudSyncJournal()
        next.pendingDeletes = pendingDeletes
        next.pendingAssetRemovals = pendingAssetRemovals
        next.hiddenBookKeys = hiddenBookKeys
        next.withdrawnBookKeys = withdrawnBookKeys
        next.locallyWithdrawnRecordIDs = locallyWithdrawnRecordIDs
        next.operationGeneration = operationGeneration
        self = next
    }

    public mutating func clearAssetRemoval(_ name: String) {
        pendingAssetRemovals.remove(name)
    }

    @discardableResult
    public mutating func receive(_ remote: CloudSyncEnvelope, serverSystemFields: Data? = nil) -> CloudSyncMergeDecision {
        guard remote.version == CloudSyncEnvelope.currentVersion else { return .unchanged }
        let id = remote.recordID
        refreshDeletionCheck(after: remote, serverSystemFields: serverSystemFields)
        let deferred: [DeferredBookRecord]
        switch admitBookRecord(remote, serverSystemFields: serverSystemFields) {
        case let .settled(decision): return decision
        case let .admitted(replaying): deferred = replaying
        }
        let kind = remote.recordKind
        let excludedKeys = kind == .readingStats ? excludedReadingStatsBookKeys : hiddenBookKeys.union(withdrawnBookKeys)
        let effectiveRemote = Self.scrubbing(remote, as: kind, excluding: excludedKeys)
        let effectiveLocal = (pending[id]?.envelope ?? mirror[id]?.envelope)
            .map { Self.scrubbing($0, as: kind, excluding: excludedKeys) }
        let decision = CloudSyncConflictResolver.resolve(local: effectiveLocal, remote: effectiveRemote)
        var entry = mirror[id] ?? MirrorEntry(
            envelope: effectiveRemote, localDigest: nil, needsApply: false, serverSystemFields: nil, unresolved: nil
        )
        if let serverSystemFields { entry.serverSystemFields = serverSystemFields }
        let finalDecision = settle(decision, entry: &entry, remote: effectiveRemote, remoteWasScrubbed: effectiveRemote != remote)
        mirror[id] = entry
        replay(deferred)
        return finalDecision
    }

    private enum BookAdmission {
        case admitted(replaying: [DeferredBookRecord])
        case settled(CloudSyncMergeDecision)
    }

    private mutating func admitBookRecord(_ remote: CloudSyncEnvelope, serverSystemFields: Data?) -> BookAdmission {
        let kind = remote.recordKind
        guard kind.isBookScoped || kind == .bookMeta, let key = remote.bookKey else { return .admitted(replaying: []) }
        if hiddenBookKeys.contains(key) { return .settled(revokeHiddenBookRecord(remote)) }
        let checkingMetadata = pendingDeletionChecks[CloudSyncRecordKind.bookMeta.recordName(key: key)] != nil
        if kind != .bookMeta, checkingMetadata || stoppedBookKeys.contains(key) {
            deferBookRecord(remote, key: key, serverSystemFields: serverSystemFields)
            return .settled(.unchanged)
        }
        guard stoppedBookKeys.contains(key) else { return .admitted(replaying: []) }
        guard !remote.isDeleted else { return .settled(.unchanged) }
        stoppedBookKeys.remove(key)
        return .admitted(replaying: deferredBookRecords.removeValue(forKey: key) ?? [])
    }

    private mutating func revokeHiddenBookRecord(_ remote: CloudSyncEnvelope) -> CloudSyncMergeDecision {
        let id = remote.recordID
        locallyWithdrawnRecordIDs.insert(id)
        if remote.recordKind == .bookMeta, !remote.isDeleted,
           let name = (try? remote.decodePayload(CloudBookMetaPayload.self))?.assetFileName {
            pendingAssetRemovals.insert(name)
        }
        mirror[id] = nil
        pending[id] = nil
        if pendingDeletes[id] == nil {
            pendingDeletes[id] = PendingDelete(
                recordType: remote.recordKind.recordType, attempts: 0, notBefore: nil, generation: nextGeneration()
            )
        }
        return .revoked
    }

    private mutating func deferBookRecord(_ remote: CloudSyncEnvelope, key: String, serverSystemFields: Data?) {
        var records = deferredBookRecords[key, default: []]
        if let index = records.lastIndex(where: { $0.envelope.recordID == remote.recordID }), records[index].envelope == remote {
            if let serverSystemFields { records[index].serverSystemFields = serverSystemFields }
            records[index].predatesDeletionNotice = nil
        } else {
            records.append(DeferredBookRecord(envelope: remote, serverSystemFields: serverSystemFields))
        }
        deferredBookRecords[key] = records
    }

    private mutating func settle(
        _ decision: CloudSyncMergeDecision, entry: inout MirrorEntry, remote: CloudSyncEnvelope, remoteWasScrubbed: Bool
    ) -> CloudSyncMergeDecision {
        let id = remote.recordID
        let isStatistics = remote.recordKind == .readingStats
        switch decision {
        case .unchanged, .revoked:
            if isStatistics, entry.envelope != remote { entry.needsApply = true }
            entry.envelope = remote
            if pending[id]?.envelope == remote || isStatistics { pending[id] = nil }
            restoreWithdrawnBook(remote)
            guard remoteWasScrubbed else { return decision }
            replacePending(remote)
            return .merged(remote)
        case let .acceptRemote(winner):
            entry.envelope = winner
            entry.needsApply = true
            restoreWithdrawnBook(winner)
            guard remoteWasScrubbed else {
                pending[id] = nil
                return decision
            }
            replacePending(winner)
            return .merged(winner)
        case let .keepLocal(winner):
            if isStatistics, entry.envelope != winner { entry.needsApply = true }
            entry.envelope = winner
            if pending[id] == nil || pending[id]?.envelope != winner {
                replacePending(winner)
            }
            return decision
        case let .merged(combined):
            entry.envelope = combined
            entry.needsApply = true
            replacePending(combined)
            return .merged(combined)
        }
    }

    private mutating func restoreWithdrawnBook(_ envelope: CloudSyncEnvelope) {
        guard envelope.recordKind == .bookMeta, !envelope.isDeleted, let key = envelope.bookKey else { return }
        withdrawnBookKeys.remove(key)
    }

    private mutating func replay(_ deferred: [DeferredBookRecord]) {
        for record in deferred {
            receive(record.envelope, serverSystemFields: record.serverSystemFields)
            // The caller can only hand off a save for the metadata record from this receive call.
            pending[record.envelope.recordID]?.awaitsHandoff = true
        }
    }

    // Hard deletes signify vault withdrawal; library deletions use tombstones.
    public mutating func receiveServerDeletion(recordID: String) {
        let repeatNotice = pendingDeletionChecks[recordID] != nil && mirror[recordID]?.republishedDuringDeletionCheck != true
        pendingDeletionChecks[recordID] = nil
        let prefix = CloudSyncRecordKind.bookMeta.recordName(key: "")
        let metaKey = recordID.hasPrefix(prefix) ? String(recordID.dropFirst(prefix.count)) : nil
        if let key = pending[recordID]?.envelope.bookKey ?? mirror[recordID]?.envelope.bookKey ?? metaKey,
           hiddenBookKeys.contains(key) || withdrawnBookKeys.contains(key) {
            mirror[recordID]?.serverSystemFields = nil
            return
        }
        if locallyWithdrawnRecordIDs.contains(recordID), mirror[recordID]?.envelope.isDeleted == false {
            if !repeatNotice, let key = metaKey, var children = deferredBookRecords[key] {
                for index in children.indices { children[index].predatesDeletionNotice = true }
                deferredBookRecords[key] = children
            }
            let generation = nextGeneration()
            pendingDeletionChecks[recordID] = generation
            mirror[recordID]?.republishedDuringDeletionCheck = nil
            return
        }
        pending[recordID] = nil
        pendingDeletes[recordID] = nil
        mirror[recordID] = nil
        guard let key = metaKey, !key.isEmpty else {
            for (key, records) in deferredBookRecords {
                let remaining = records.filter { $0.envelope.recordID != recordID }
                deferredBookRecords[key] = remaining.isEmpty ? nil : remaining
            }
            return
        }
        stoppedBookKeys.insert(key)
        deferredBookRecords[key] = nil
        for (id, other) in mirror where other.envelope.bookKey == key
            && (other.envelope.recordKind.isBookScoped || other.envelope.recordKind == .bookMeta) {
            pendingDeletionChecks[id] = nil
            mirror[id] = nil
            pending[id] = nil
        }
        for (id, upload) in pending where upload.envelope.bookKey == key { pending[id] = nil }
        for id in scrubReadingStats() { pending[id]?.awaitsHandoff = true }
    }

    public mutating func resolveDeletionCheck(recordID: String, generation: UInt64, exists: Bool) {
        guard pendingDeletionChecks[recordID] == generation else { return }
        pendingDeletionChecks[recordID] = nil
        mirror[recordID]?.republishedDuringDeletionCheck = nil
        let envelope = mirror[recordID]?.envelope
        let key = envelope?.recordKind == .bookMeta ? envelope?.bookKey : nil
        let children = key.flatMap { deferredBookRecords.removeValue(forKey: $0) } ?? []
        if !exists {
            locallyWithdrawnRecordIDs.remove(recordID)
            receiveServerDeletion(recordID: recordID)
            if let key {
                let fresh = children.filter { $0.predatesDeletionNotice != true }
                if !fresh.isEmpty { deferredBookRecords[key] = fresh }
            }
        } else {
            replay(children)
        }
    }

    private mutating func refreshDeletionCheck(
        after record: CloudSyncEnvelope, serverSystemFields: Data?, acknowledgedSave: Bool = false
    ) {
        let id = record.recordID
        guard pendingDeletionChecks[id] != nil else { return }
        if !record.isDeleted, let entry = mirror[id] {
            let republished: Bool
            if let serverSystemFields, let previousFields = entry.serverSystemFields {
                republished = serverSystemFields != previousFields
            } else {
                republished = record != entry.envelope && CloudSyncConflictResolver.lastWriterWins(entry.envelope, record) == record
            }
            if acknowledgedSave || republished { mirror[id]?.republishedDuringDeletionCheck = true }
        }
        pendingDeletionChecks[id] = nextGeneration()
    }

    private var excludedReadingStatsBookKeys: Set<String> {
        hiddenBookKeys.union(withdrawnBookKeys).union(stoppedBookKeys)
    }

    private static func scrubbing(
        _ envelope: CloudSyncEnvelope, as kind: CloudSyncRecordKind, excluding keys: Set<String>
    ) -> CloudSyncEnvelope {
        switch kind {
        case .readingStats: return scrubbingReadingStats(envelope, excluding: keys)
        case .collection: return scrubbingCollection(envelope, excluding: keys)
        default: return envelope
        }
    }

    private static func scrubbingCollection(_ envelope: CloudSyncEnvelope, excluding keys: Set<String>) -> CloudSyncEnvelope {
        guard !envelope.isDeleted, !keys.isEmpty,
              var collection = try? envelope.decodePayload(CloudCollectionPayload.self) else { return envelope }
        let filtered = collection.bookKeys.filter { !keys.contains($0) }
        guard filtered.count != collection.bookKeys.count else { return envelope }
        collection.bookKeys = filtered
        guard let encoded = try? CloudSyncCoding.encode(collection) else { return envelope }
        var result = envelope
        result.payload = encoded
        return result
    }

    private static func scrubbingReadingStats(_ envelope: CloudSyncEnvelope, excluding keys: Set<String>) -> CloudSyncEnvelope {
        guard !keys.isEmpty, !envelope.isDeleted,
              let contribution = try? envelope.decodePayload(CloudReadingStatsContribution.self) else { return envelope }
        let scrubbed = contribution.excluding(bookKeys: keys)
        guard scrubbed != contribution, let payload = try? CloudSyncCoding.encode(scrubbed) else { return envelope }
        var result = envelope
        result.payload = payload
        return result
    }

    @discardableResult
    private mutating func scrubReadingStats() -> [String] {
        let keys = excludedReadingStatsBookKeys
        guard !keys.isEmpty else { return [] }
        var queued: [String] = []
        for (id, entry) in mirror where entry.envelope.recordKind == .readingStats {
            let scrubbed = Self.scrubbingReadingStats(entry.envelope, excluding: keys)
            if scrubbed != entry.envelope {
                mirror[id]?.envelope = scrubbed
                mirror[id]?.needsApply = true
            }
            let outgoing = pending[id]?.envelope ?? entry.envelope
            let cleaned = Self.scrubbingReadingStats(outgoing, excluding: keys)
            if cleaned != outgoing {
                replacePending(cleaned)
                queued.append(id)
            }
        }
        return queued.sorted()
    }

    @discardableResult
    public mutating func markApplied(_ outcome: CloudSyncApplyOutcome) -> Bool {
        let id = outcome.recordID
        guard var entry = mirror[id], entry.envelope == outcome.appliedEnvelope else { return false }
        entry.needsApply = false
        entry.localDigest = outcome.localDigest
        entry.unresolved = outcome.unresolved
        mirror[id] = entry
        return true
    }

    public func applyRequests(availableBookKeys: Set<String>) -> [CloudSyncApplyRequest] {
        let entries = mirror.values.filter { entry in
            let envelope = entry.envelope
            let kind = envelope.recordKind
            if kind.isBookScoped || kind == .bookMeta {
                guard let key = envelope.bookKey, availableBookKeys.contains(key) else { return false }
            }
            if entry.needsApply { return true }
            guard let unresolved = entry.unresolved, !envelope.isDeleted else { return false }
            return unresolved.bookKeys.contains(where: availableBookKeys.contains)
                || unresolved.entityRecordIDs.contains { mirror[$0]?.localDigest != nil }
        }
        return Self.ordered(entries.map(\.envelope)).compactMap { id in
            mirror[id].map { CloudSyncApplyRequest(envelope: $0.envelope, expectedLocalDigest: $0.localDigest) }
        }
    }

    public func liveEnvelopes(of kind: CloudSyncRecordKind) -> [CloudSyncEnvelope] {
        mirror.values.map(\.envelope).filter { $0.recordKind == kind && !$0.isDeleted }
            .sorted { $0.recordID < $1.recordID }
    }

    // Capture before applying fetched records so local edits participate in conflict resolution.
    @discardableResult
    public mutating func captureLocalChanges(
        _ records: [CloudSyncLocalRecord], scope: CloudSyncCaptureScope, availableBookKeys: Set<String>,
        hiddenBookKeys hidden: Set<String>? = nil, deviceID: String, now: Date
    ) -> CloudSyncCaptureResult {
        captureLocalChanges(records, scope: scope, availableBookKeys: availableBookKeys, hiddenBookKeys: hidden,
                            deviceID: deviceID, now: now, statisticsAreSnapshots: false)
    }

    // Missing statistics at startup are not a deletion.
    @discardableResult
    public mutating func captureLocalChanges(
        _ records: [CloudSyncLocalRecord], scope: CloudSyncCaptureScope, availableBookKeys: Set<String>,
        hiddenBookKeys hidden: Set<String>? = nil, deviceID: String, now: Date, statisticsAreSnapshots: Bool
    ) -> CloudSyncCaptureResult {
        var result = CloudSyncCaptureResult()
        if let hidden {
            withdraw(hidden, into: &result)
        }
        let activeHidden = hiddenBookKeys
        var seen = Set<String>()
        for record in records {
            if let key = record.bookKey, activeHidden.contains(key) || stoppedBookKeys.contains(key) { continue }
            seen.insert(record.recordID)
            if record.kind == .readingStats {
                if captureStatistics(record, deviceID: deviceID, now: now, prepared: statisticsAreSnapshots),
                   !result.queued.contains(record.recordID) { result.queued.append(record.recordID) }
            } else if capture(record, deviceID: deviceID, now: now) {
                result.queued.append(record.recordID)
            }
        }
        for (id, entry) in missingEntries(in: scope, seen: seen, statisticsAreSnapshots: statisticsAreSnapshots) {
            if entry.envelope.recordKind.isBookScoped, !(entry.envelope.bookKey.map(availableBookKeys.contains) ?? true) {
                mirror[id]?.localDigest = nil
                mirror[id]?.needsApply = true
                continue
            }
            let stamp = Self.localTimestamp(now, after: entry)
            if commitLocal(entry.envelope.tombstone(at: stamp, deviceID: deviceID), digest: nil) { result.queued.append(id) }
        }
        return result
    }

    private func missingEntries(
        in scope: CloudSyncCaptureScope, seen: Set<String>, statisticsAreSnapshots: Bool
    ) -> [(id: String, entry: MirrorEntry)] {
        func canBeMissing(_ entry: MirrorEntry) -> Bool {
            entry.localDigest != nil && !entry.envelope.isDeleted
                && !(statisticsAreSnapshots && entry.envelope.recordKind == .readingStats)
        }

        var missing: [(id: String, entry: MirrorEntry)] = []
        switch scope {
        case let .partial(bookKeys, recordIDs) where bookKeys.isEmpty:
            for id in recordIDs where !seen.contains(id) {
                if let entry = mirror[id], canBeMissing(entry) { missing.append((id, entry)) }
            }
        default:
            for (id, entry) in mirror where !seen.contains(id) && canBeMissing(entry) && scope.covers(entry.envelope) {
                missing.append((id, entry))
            }
        }
        missing.sort { $0.id < $1.id }
        return missing
    }

    private mutating func withdraw(_ hidden: Set<String>, into result: inout CloudSyncCaptureResult) {
        let newlyHidden = hidden.subtracting(hiddenBookKeys)
        stoppedBookKeys.subtract(hiddenBookKeys.subtracting(hidden))
        stoppedBookKeys.subtract(hidden)
        hiddenBookKeys = hidden
        guard !newlyHidden.isEmpty else { return }
        withdrawnBookKeys.formUnion(newlyHidden)
        result.queued += scrubReadingStats()
        for key in newlyHidden { deferredBookRecords[key] = nil }
        let scope = CloudSyncCaptureScope.partial(bookKeys: newlyHidden, recordIDs: [])
        var affected: [(id: String, entry: MirrorEntry)] = []
        for (id, entry) in mirror {
            if scope.covers(entry.envelope) {
                affected.append((id, entry))
            } else if entry.envelope.recordKind == .collection {
                var updated = entry
                if var unresolved = entry.unresolved, !unresolved.bookKeys.isEmpty {
                    let filtered = unresolved.bookKeys.filter { !newlyHidden.contains($0) }
                    if filtered.count != unresolved.bookKeys.count {
                        unresolved.bookKeys = filtered
                        updated.unresolved = unresolved.isEmpty ? nil : unresolved
                    }
                }
                if !entry.envelope.isDeleted,
                   var collection = try? entry.envelope.decodePayload(CloudCollectionPayload.self) {
                    let memberCount = collection.bookKeys.count
                    collection.bookKeys.removeAll(where: newlyHidden.contains)
                    if collection.bookKeys.count != memberCount, let scrubbed = try? CloudSyncCoding.encode(collection) {
                        updated.envelope.payload = scrubbed
                    }
                }
                if updated != entry { affected.append((id, updated)) }
            }
        }
        affected.sort { $0.id < $1.id }
        for (id, entry) in affected {
            let kind = entry.envelope.recordKind
            if kind == .collection {
                if entry.envelope.payload != mirror[id]?.envelope.payload {
                    replacePending(entry.envelope)
                    result.queued.append(id)
                }
                mirror[id] = entry
                continue
            }
            locallyWithdrawnRecordIDs.insert(id)
            pendingDeletionChecks[id] = nil
            if kind == .bookMeta, !entry.envelope.isDeleted,
               let meta = try? entry.envelope.decodePayload(CloudBookMetaPayload.self), let name = meta.assetFileName {
                pendingAssetRemovals.insert(name)
            }
            mirror[id] = nil
            pending[id] = nil
            pendingDeletes[id] = PendingDelete(
                recordType: kind.recordType, attempts: 0, notBefore: nil, generation: nextGeneration()
            )
            result.deletes.append(id)
        }
        for (id, upload) in pending where upload.envelope.bookKey.map(newlyHidden.contains) == true { pending[id] = nil }
    }

    private mutating func capture(_ record: CloudSyncLocalRecord, deviceID: String, now: Date) -> Bool {
        let id = record.recordID
        let digest = record.digest
        let entry = mirror[id]
        if let entry, entry.localDigest == digest { return false }
        if record.kind == .readingProgress, let queued = captureProgress(record, digest: digest, deviceID: deviceID) {
            return queued
        }
        let excludedKeys = hiddenBookKeys.union(withdrawnBookKeys)
        let payload = entry.flatMap { Self.patched(record, unresolved: $0.unresolved, excluding: excludedKeys) } ?? record.payload
        if let entry, !entry.envelope.isDeleted, entry.envelope.payload == payload {
            mirror[id]?.localDigest = digest
            mirror[id]?.needsApply = false
            return false
        }
        if let entry, entry.needsApply, entry.localDigest == nil, record.modifiedAt == nil {
            mirror[id]?.localDigest = digest
            return false
        }
        let stamp = Self.localTimestamp(record.modifiedAt ?? (entry?.localDigest == nil ? record.createdAt : now), after: entry)
        let local = CloudSyncEnvelope(
            recordID: id, recordKind: record.kind, updatedAt: stamp, deviceID: deviceID,
            bookKey: record.bookKey, payload: payload
        )
        return commitLocal(local, digest: digest)
    }

    private mutating func captureStatistics(
        _ record: CloudSyncLocalRecord, deviceID: String, now: Date, prepared: Bool
    ) -> Bool {
        let id = record.recordID
        guard let decoded = try? CloudSyncCoding.decode(CloudReadingStatsContribution.self, from: record.payload) else {
            return false
        }
        let snapshot = decoded.excluding(bookKeys: excludedReadingStatsBookKeys)
        let entry = mirror[id]
        let known = entry.flatMap { CloudReadingStatsContribution(envelope: $0.envelope) }
        if prepared, let cutoff = known?.deletionCutoff, snapshot.deletionCutoff.map({ $0 >= cutoff }) != true {
            // The actor received a deletion while the App was preparing this snapshot.
            mirror[id]?.needsApply = true
            return false
        }
        let digest = record.digest
        if entry?.localDigest == digest { return false }
        if !prepared, !snapshot.hasProvenance, let entry {
            let predatesDeletion = known?.deletionCutoff.map { cutoff in
                record.modifiedAt.map { $0 > cutoff } != true
            } ?? false
            if predatesDeletion || (entry.needsApply && entry.localDigest == nil && record.modifiedAt == nil) {
                mirror[id]?.localDigest = digest
                mirror[id]?.needsApply = true
                return false
            }
        }
        let stamp = Self.localTimestamp(record.modifiedAt ?? (entry?.localDigest == nil ? record.createdAt : now), after: entry)
        let contribution: CloudReadingStatsContribution
        if prepared || snapshot.hasProvenance {
            contribution = snapshot
        } else {
            contribution = known?.recordingGrowth(from: snapshot, at: stamp) ?? snapshot.versioned(at: stamp)
        }
        if contribution == known {
            mirror[id]?.localDigest = digest
            return false
        }
        guard let payload = try? CloudSyncCoding.encode(contribution) else { return false }
        var local = CloudSyncEnvelope(
            recordID: id, recordKind: .readingStats, updatedAt: contribution.latestWrite ?? stamp,
            deviceID: deviceID, bookKey: nil, payload: payload
        )
        if contribution.latestWrite == nil, let cutoff = contribution.deletionCutoff {
            local = local.tombstone(at: cutoff, deviceID: deviceID)
        }
        return commitLocal(local, digest: digest)
    }

    private static func localTimestamp(_ stamp: Date, after entry: MirrorEntry?) -> Date {
        guard let entry, !entry.needsApply, entry.localDigest != nil, !entry.envelope.isDeleted else { return stamp }
        let previous = CloudReadingStatsContribution(envelope: entry.envelope)?.latestWrite ?? entry.envelope.updatedAt
        return stamp <= previous ? previous.addingTimeInterval(0.001) : stamp
    }

    private mutating func captureProgress(_ record: CloudSyncLocalRecord, digest: String, deviceID: String) -> Bool? {
        guard let position = try? CloudSyncCoding.decode(CloudReadingProgressPayload.self, from: record.payload),
              let time = record.modifiedAt ?? position.updatedAt else { return nil }
        let id = record.recordID
        let candidate = CloudReadingProgressCandidate(
            deviceID: deviceID, updatedAt: time, byteOffset: position.byteOffset, fraction: position.fraction
        )
        let known = pending[id]?.envelope ?? mirror[id]?.envelope
        let base = known.flatMap { $0.isDeleted ? nil : try? $0.decodePayload(CloudReadingProgressPayload.self) }
        var prior: [CloudReadingProgressCandidate] = []
        if let known, let base { prior = base.candidates(recordedIn: known) }
        guard let joined = CloudReadingProgressMerge.state(
            bookKey: record.bookKey ?? position.bookKey, candidates: prior + [candidate],
            deletedThrough: known?.isDeleted == true ? known?.updatedAt : base?.deletedThrough
        ) else { return nil }
        let localWins = joined.byteOffset == position.byteOffset && joined.fraction == position.fraction
        if let base, joined == base {
            mirror[id]?.localDigest = digest
            mirror[id]?.needsApply = !localWins
            return false
        }
        guard let envelope = try? CloudReadingProgressMerge.envelope(recordID: id, state: joined) else { return nil }
        guard base != nil else { return commitLocal(envelope, digest: digest) }
        enqueue(envelope, localDigest: digest)
        mirror[id]?.needsApply = !localWins
        return true
    }

    private static func patched(
        _ record: CloudSyncLocalRecord, unresolved: CloudSyncUnresolvedReferences?, excluding excludedBookKeys: Set<String>
    ) -> Data? {
        guard let unresolved, !unresolved.isEmpty else { return nil }
        switch record.kind {
        case .collection:
            guard !unresolved.bookKeys.isEmpty,
                  var collection = try? CloudSyncCoding.decode(CloudCollectionPayload.self, from: record.payload) else { return nil }
            var seen = Set(collection.bookKeys)
            for key in unresolved.bookKeys where !excludedBookKeys.contains(key) && seen.insert(key).inserted {
                collection.bookKeys.append(key)
            }
            return try? CloudSyncCoding.encode(collection)
        case .bookMeta:
            guard var meta = try? CloudSyncCoding.decode(CloudBookMetaPayload.self, from: record.payload) else { return nil }
            if meta.folderID == nil, let folder = unresolved.folderID { meta.folderID = folder }
            for tag in unresolved.tagIDs where !meta.tagIDs.contains(tag) { meta.tagIDs.append(tag) }
            return try? CloudSyncCoding.encode(meta)
        case .readingProgress, .bookmark, .annotation, .folder, .tag, .readingStats, .viewerSettings:
            return nil
        }
    }

    private mutating func commitLocal(_ local: CloudSyncEnvelope, digest: String?) -> Bool {
        let id = local.recordID
        guard let entry = mirror[id], entry.needsApply || entry.envelope.isDeleted || local.recordKind == .readingStats else {
            enqueue(local, localDigest: digest)
            return true
        }
        let known = local.recordKind == .readingStats
            ? Self.scrubbingReadingStats(entry.envelope, excluding: excludedReadingStatsBookKeys) : entry.envelope
        switch CloudSyncConflictResolver.resolve(local: local, remote: known) {
        case .unchanged:
            if known != entry.envelope {
                enqueue(local, localDigest: digest)
                return true
            }
            mirror[id]?.needsApply = false
            mirror[id]?.localDigest = digest
            return false
        case .acceptRemote, .revoked:
            mirror[id]?.localDigest = digest
            mirror[id]?.needsApply = true
            return false
        case let .keepLocal(winner):
            enqueue(winner, localDigest: digest)
            return true
        case let .merged(combined):
            enqueue(combined, localDigest: digest)
            mirror[id]?.needsApply = true
            return true
        }
    }

    private mutating func store(_ envelope: CloudSyncEnvelope, localDigest: String?, needsApply: Bool) {
        let previous = mirror[envelope.recordID]
        mirror[envelope.recordID] = MirrorEntry(
            envelope: envelope, localDigest: localDigest, needsApply: needsApply,
            serverSystemFields: previous?.serverSystemFields, unresolved: previous?.unresolved,
            republishedDuringDeletionCheck: previous?.republishedDuringDeletionCheck
        )
    }

    private static func ordered(_ envelopes: [CloudSyncEnvelope]) -> [String] {
        envelopes.sorted { lhs, rhs in
            lhs.recordKind.applyOrder != rhs.recordKind.applyOrder
                ? lhs.recordKind.applyOrder < rhs.recordKind.applyOrder
                : lhs.recordID < rhs.recordID
        }.map(\.recordID)
    }
}
