import Foundation

// MARK: Conflict resolution

public enum CloudSyncMergeDecision: Sendable, Hashable {
    /// Both sides already hold the same record.
    case unchanged
    /// The remote record wins and must be applied locally.
    case acceptRemote(CloudSyncEnvelope)
    /// The local record wins; it is uploaded again so the server converges.
    case keepLocal(CloudSyncEnvelope)
    /// A combination of both (progress, reading statistics): applied locally and uploaded.
    case merged(CloudSyncEnvelope)
    /// The record belongs to a book this device withdrew from sync; it is deleted on the server.
    case revoked
}

/// Deterministic merge rules: `preferred(a, b) == preferred(b, a)` for every pair, and the
/// combining kinds (progress, statistics) join commutatively and idempotently, so every device
/// picks the same winner whatever order records arrive in.
public enum CloudSyncConflictResolver {
    public static let progressTieWindow: TimeInterval = CloudReadingProgressMerge.window

    public static func resolve(local: CloudSyncEnvelope?, remote: CloudSyncEnvelope) -> CloudSyncMergeDecision {
        guard let local else { return .acceptRemote(remote) }
        if local == remote { return .unchanged }
        if let combined = combined(local, remote) {
            if combined.payload == remote.payload { return .acceptRemote(remote) }
            if combined.payload == local.payload { return .keepLocal(local) }
            return .merged(combined)
        }
        return lastWriterWins(local, remote) == local ? .keepLocal(local) : .acceptRemote(remote)
    }

    /// The winner of two versions of one record.
    public static func preferred(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope {
        combined(a, b) ?? lastWriterWins(a, b)
    }

    /// Latest `updatedAt`; on a tie a tombstone, then the larger device ID, then the larger payload.
    public static func lastWriterWins(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt ? a : b }
        if a.isDeleted != b.isDeleted { return a.isDeleted ? a : b }
        if a.deviceID != b.deviceID { return a.deviceID > b.deviceID ? a : b }
        if a.payload != b.payload {
            return b.payload.lexicographicallyPrecedes(a.payload) ? a : b
        }
        if a.version != b.version { return a.version > b.version ? a : b }
        return (a.bookKey ?? "") >= (b.bookKey ?? "") ? a : b
    }

    /// Two live versions of a combining record, joined; nil for other kinds or a tombstone.
    public static func combined(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        mergedProgress(a, b) ?? mergedStats(a, b)
    }

    public static func mergedProgress(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        guard a.recordKind == .readingProgress, b.recordKind == .readingProgress, !a.isDeleted, !b.isDeleted,
              let first = try? a.decodePayload(CloudReadingProgressPayload.self),
              let second = try? b.decodePayload(CloudReadingProgressPayload.self),
              let joined = CloudReadingProgressMerge.join(first, second) else { return nil }
        return try? CloudReadingProgressMerge.envelope(recordID: a.recordID, state: joined)
    }

    /// Two live copies of one device's statistics, combined. The result carries the last writer's
    /// metadata, so both sides compute identical bytes.
    public static func mergedStats(_ a: CloudSyncEnvelope, _ b: CloudSyncEnvelope) -> CloudSyncEnvelope? {
        guard a.recordKind == .readingStats, b.recordKind == .readingStats, !a.isDeleted, !b.isDeleted,
              let first = try? a.decodePayload(CloudReadingStatsContribution.self),
              let second = try? b.decodePayload(CloudReadingStatsContribution.self),
              let payload = try? CloudSyncCoding.encode(first.merged(with: second)) else { return nil }
        var result = lastWriterWins(a, b)
        result.payload = payload
        return result
    }
}

// MARK: Capture scope

/// Which local records a capture covers, so a known record missing from it reads as deleted.
public enum CloudSyncCaptureScope: Sendable, Hashable {
    /// Every local record of these kinds.
    case complete(Set<CloudSyncRecordKind>)
    /// Every record of these books, and these record names.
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
    /// Records queued for saving.
    public var queued: [String] = []
    /// Records queued for deletion on the server (books moved into the secret vault).
    public var deletes: [String] = []

    public init() {}
}

/// Changes whose backoff ended, to hand to the sync engine again.
public struct CloudSyncDueChanges: Sendable, Hashable {
    public var saves: [String] = []
    public var deletes: [String] = []

    public init() {}

    public var isEmpty: Bool { saves.isEmpty && deletes.isEmpty }
}

// MARK: Journal

/// Local sync state: the outbound queue, the last known version of every record (tombstones
/// included), withdrawn books and the opaque `CKSyncEngine` state serialization.
public struct CloudSyncJournal: Codable, Sendable, Hashable {
    public struct PendingUpload: Codable, Sendable, Hashable {
        public var envelope: CloudSyncEnvelope
        public var attempts: Int
        /// Earliest next send after a failure; consumed when the change is handed to the engine again.
        public var notBefore: Date?
        public var generation: UInt64

        public init(envelope: CloudSyncEnvelope, attempts: Int, notBefore: Date?, generation: UInt64 = 0) {
            self.envelope = envelope
            self.attempts = attempts
            self.notBefore = notBefore
            self.generation = generation
        }

        private enum CodingKeys: String, CodingKey { case envelope, attempts, notBefore, generation }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            envelope = try values.decode(CloudSyncEnvelope.self, forKey: .envelope)
            attempts = try values.decode(Int.self, forKey: .attempts)
            notBefore = try values.decodeIfPresent(Date.self, forKey: .notBefore)
            generation = try values.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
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
        /// The winning version as far as this device knows.
        public var envelope: CloudSyncEnvelope
        /// Digest of the local record when it was last captured or applied; nil when it does not
        /// exist locally.
        public var localDigest: String?
        /// The envelope differs from local data and still has to be applied.
        public var needsApply: Bool
        /// Opaque server metadata (CloudKit system fields) for the next save.
        public var serverSystemFields: Data?
        /// What the last apply could not resolve here.
        public var unresolved: CloudSyncUnresolvedReferences?
    }

    public static let baseRetryDelay: TimeInterval = 2
    public static let maxRetryDelay: TimeInterval = 15 * 60

    public private(set) var pending: [String: PendingUpload] = [:]
    public private(set) var pendingDeletes: [String: PendingDelete] = [:]
    public private(set) var mirror: [String: MirrorEntry] = [:]
    /// Books this device keeps out of sync (secret vault); their records are withdrawn.
    public private(set) var hiddenBookKeys: Set<String> = []
    /// Books another device withdrew (server deletion): not synced from here until re-published.
    public private(set) var stoppedBookKeys: Set<String> = []
    /// Books this device withdrew, until it publishes them again: the server deletions of their
    /// records are this device's own and never stop them here.
    public private(set) var withdrawnBookKeys: Set<String> = []
    /// iCloud Drive files of withdrawn books still to remove.
    public private(set) var pendingAssetRemovals: Set<String> = []
    /// Monotonic counter tagging outbound saves and deletes so stale acknowledgements cannot clear newer operations.
    public private(set) var operationGeneration: UInt64 = 0
    /// `CKSyncEngine.State.Serialization`, encoded by the app.
    public var engineState: Data?

    private enum CodingKeys: String, CodingKey {
        case pending, pendingDeletes, mirror, hiddenBookKeys, stoppedBookKeys, withdrawnBookKeys
        case pendingAssetRemovals, operationGeneration, engineState
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pending = try values.decodeIfPresent([String: PendingUpload].self, forKey: .pending) ?? [:]
        pendingDeletes = try values.decodeIfPresent([String: PendingDelete].self, forKey: .pendingDeletes) ?? [:]
        mirror = try values.decodeIfPresent([String: MirrorEntry].self, forKey: .mirror) ?? [:]
        hiddenBookKeys = try values.decodeIfPresent(Set<String>.self, forKey: .hiddenBookKeys) ?? []
        stoppedBookKeys = try values.decodeIfPresent(Set<String>.self, forKey: .stoppedBookKeys) ?? []
        withdrawnBookKeys = try values.decodeIfPresent(Set<String>.self, forKey: .withdrawnBookKeys) ?? []
        pendingAssetRemovals = try values.decodeIfPresent(Set<String>.self, forKey: .pendingAssetRemovals) ?? []
        operationGeneration = try values.decodeIfPresent(UInt64.self, forKey: .operationGeneration) ?? 0
        engineState = try values.decodeIfPresent(Data.self, forKey: .engineState)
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

    // MARK: Outbound

    /// Queues `envelope` for upload, replacing any queued older version of the same record. A
    /// running backoff carries over: a newer version does not jump the retry deadline.
    public mutating func enqueue(_ envelope: CloudSyncEnvelope, localDigest: String?) {
        guard !isBlockedFromUpload(envelope) else { return }
        store(envelope, localDigest: localDigest, needsApply: false)
        replacePending(envelope)
        pendingDeletes[envelope.recordID] = nil
    }

    private mutating func replacePending(_ envelope: CloudSyncEnvelope) {
        let previous = pending[envelope.recordID]
        pending[envelope.recordID] = PendingUpload(
            envelope: envelope, attempts: previous?.attempts ?? 0, notBefore: previous?.notBefore,
            generation: nextGeneration()
        )
    }

    /// The version to send now: the queued one, only while its backoff is not running.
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

    /// Changes whose backoff ended (and, with `includingFresh`, those that never failed), in apply
    /// order. Consumes their deadlines; attempt counts stay so the next failure waits longer.
    public mutating func promoteDue(now: Date, includingFresh: Bool = true) -> CloudSyncDueChanges {
        var due = CloudSyncDueChanges()
        for (id, upload) in pending where !isBlockedFromUpload(upload.envelope) && (upload.notBefore.map({ $0 <= now }) ?? includingFresh) {
            pending[id]?.notBefore = nil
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

    /// The server saved `saved`. Returns true when a newer version was queued meanwhile and
    /// must be handed to the engine again.
    @discardableResult
    public mutating func acknowledge(_ saved: CloudSyncEnvelope, serverSystemFields: Data?, generation: UInt64? = nil) -> Bool {
        let id = saved.recordID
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
        if upload.envelope == saved {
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

    /// Records a failed send and returns when it may be retried: exponential and capped, but
    /// never sooner than the server asked for.
    @discardableResult
    public mutating func recordFailure(recordID: String, now: Date, retryAfter: TimeInterval? = nil) -> Date? {
        if var upload = pending[recordID] {
            upload.attempts += 1
            let retry = now.addingTimeInterval(Self.delay(attempts: upload.attempts, retryAfter: retryAfter))
            upload.notBefore = retry
            pending[recordID] = upload
            return retry
        }
        if var delete = pendingDeletes[recordID] {
            delete.attempts += 1
            let retry = now.addingTimeInterval(Self.delay(attempts: delete.attempts, retryAfter: retryAfter))
            delete.notBefore = retry
            pendingDeletes[recordID] = delete
            return retry
        }
        return nil
    }

    /// A save failed because the server no longer has the record or its zone; the caller cleared
    /// the server metadata so the next attempt is a fresh save. Returns true when it may be resent
    /// at once (the first recovery); a repeated one backs off like any failure, so a zone that
    /// cannot be recreated never turns into a resend loop.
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

    /// The server holds a record of another schema version under this name. An older one is
    /// replaced: its server metadata is adopted and the queued version is resent at once (true).
    /// A newer or unknown one is never overwritten; the upload backs off instead.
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

    public static func retryDelay(afterAttempts attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        let exponent = Double(min(attempts - 1, 30))
        return min(maxRetryDelay, baseRetryDelay * pow(2, exponent))
    }

    private static func delay(attempts: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let server = retryAfter.flatMap { $0.isFinite && $0 > 0 ? min($0, 24 * 60 * 60) : nil } ?? 0
        return max(retryDelay(afterAttempts: attempts), server)
    }

    /// The earliest backoff deadline still running.
    public var nextRetryDate: Date? {
        (pending.values.compactMap(\.notBefore) + pendingDeletes.values.compactMap(\.notBefore)).min()
    }

    /// Forgets the server metadata of one record (zone or record missing on the server).
    public mutating func clearServerSystemFields(recordID: String) {
        mirror[recordID]?.serverSystemFields = nil
    }

    /// Queues every known record again, e.g. after the server zone had to be recreated.
    public mutating func requeueAll() {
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

    /// Drops everything, e.g. when the iCloud account changed.
    public mutating func reset() {
        self = CloudSyncJournal()
    }

    public mutating func clearAssetRemoval(_ name: String) {
        pendingAssetRemovals.remove(name)
    }

    // MARK: Inbound

    /// Merges a record fetched from the server into the journal.
    @discardableResult
    public mutating func receive(_ remote: CloudSyncEnvelope, serverSystemFields: Data? = nil) -> CloudSyncMergeDecision {
        // Another schema version is neither applied nor merged into what this device exports.
        guard remote.version == CloudSyncEnvelope.currentVersion else { return .unchanged }
        let id = remote.recordID
        let kind = remote.recordKind
        if kind.isBookScoped || kind == .bookMeta, let key = remote.bookKey {
            if hiddenBookKeys.contains(key) {
                // Another device has not seen the withdrawal yet; delete its copy again, and its
                // iCloud Drive file with it.
                if kind == .bookMeta, !remote.isDeleted,
                   let name = (try? remote.decodePayload(CloudBookMetaPayload.self))?.assetFileName {
                    pendingAssetRemovals.insert(name)
                }
                mirror[id] = nil
                pending[id] = nil
                if pendingDeletes[id] == nil {
                    pendingDeletes[id] = PendingDelete(
                        recordType: kind.recordType, attempts: 0, notBefore: nil, generation: nextGeneration()
                    )
                }
                return .revoked
            }
            if stoppedBookKeys.contains(key) {
                // Re-published by its owner: sync it again.
                guard kind == .bookMeta, !remote.isDeleted else { return .unchanged }
                stoppedBookKeys.remove(key)
            }
        }
        let excludedKeys = hiddenBookKeys.union(withdrawnBookKeys)
        var effectiveRemote = remote
        var remoteWasScrubbed = false
        if kind == .readingStats, !remote.isDeleted, !excludedKeys.isEmpty,
           let decoded = try? remote.decodePayload(CloudReadingStatsContribution.self) {
            let scrubbed = decoded.excluding(bookKeys: excludedKeys)
            if scrubbed != decoded, let encoded = try? CloudSyncCoding.encode(scrubbed) {
                effectiveRemote.payload = encoded
                remoteWasScrubbed = true
            }
        } else if kind == .collection, !remote.isDeleted, !excludedKeys.isEmpty,
                  var collection = try? remote.decodePayload(CloudCollectionPayload.self) {
            let filtered = collection.bookKeys.filter { !excludedKeys.contains($0) }
            if filtered.count != collection.bookKeys.count {
                collection.bookKeys = filtered
                if let encoded = try? CloudSyncCoding.encode(collection) {
                    effectiveRemote.payload = encoded
                    remoteWasScrubbed = true
                }
            }
        }
        var effectiveLocal = pending[id]?.envelope ?? mirror[id]?.envelope
        if kind == .readingStats, var localEnv = effectiveLocal, !localEnv.isDeleted, !excludedKeys.isEmpty,
           let decoded = try? localEnv.decodePayload(CloudReadingStatsContribution.self) {
            let scrubbed = decoded.excluding(bookKeys: excludedKeys)
            if scrubbed != decoded, let encoded = try? CloudSyncCoding.encode(scrubbed) {
                localEnv.payload = encoded
                effectiveLocal = localEnv
            }
        } else if kind == .collection, var localEnv = effectiveLocal, !localEnv.isDeleted, !excludedKeys.isEmpty,
                  var collection = try? localEnv.decodePayload(CloudCollectionPayload.self) {
            let filtered = collection.bookKeys.filter { !excludedKeys.contains($0) }
            if filtered.count != collection.bookKeys.count {
                collection.bookKeys = filtered
                if let encoded = try? CloudSyncCoding.encode(collection) {
                    localEnv.payload = encoded
                    effectiveLocal = localEnv
                }
            }
        }
        let decision = CloudSyncConflictResolver.resolve(local: effectiveLocal, remote: effectiveRemote)
        var entry = mirror[id] ?? MirrorEntry(
            envelope: effectiveRemote, localDigest: nil, needsApply: false, serverSystemFields: nil, unresolved: nil
        )
        if let serverSystemFields { entry.serverSystemFields = serverSystemFields }
        let finalDecision: CloudSyncMergeDecision
        switch decision {
        case .unchanged, .revoked:
            entry.envelope = effectiveRemote
            if pending[id]?.envelope == effectiveRemote { pending[id] = nil }
            if effectiveRemote.recordKind == .bookMeta, !effectiveRemote.isDeleted, let key = effectiveRemote.bookKey {
                withdrawnBookKeys.remove(key)
            }
            if remoteWasScrubbed {
                replacePending(effectiveRemote)
                finalDecision = .merged(effectiveRemote)
            } else {
                finalDecision = decision
            }
        case let .acceptRemote(winner):
            entry.envelope = winner
            entry.needsApply = true
            if winner.recordKind == .bookMeta, !winner.isDeleted, let key = winner.bookKey {
                withdrawnBookKeys.remove(key)
            }
            if remoteWasScrubbed {
                replacePending(winner)
                finalDecision = .merged(winner)
            } else {
                pending[id] = nil
                finalDecision = decision
            }
        case let .keepLocal(winner):
            entry.envelope = winner
            if pending[id] == nil || pending[id]?.envelope != winner {
                replacePending(winner)
            }
            finalDecision = decision
        case var .merged(combined):
            if kind == .readingStats, !excludedKeys.isEmpty,
               let decoded = try? combined.decodePayload(CloudReadingStatsContribution.self),
               let encoded = try? CloudSyncCoding.encode(decoded.excluding(bookKeys: excludedKeys)) {
                combined.payload = encoded
            }
            entry.envelope = combined
            entry.needsApply = true
            replacePending(combined)
            finalDecision = .merged(combined)
        }
        mirror[id] = entry
        return finalDecision
    }

    /// A record was deleted on the server. This app deletes only records of books withdrawn into
    /// the secret vault, so a deleted book stops syncing here; nothing is deleted locally.
    public mutating func receiveServerDeletion(recordID: String) {
        // A book record's name names the book, so a book never fetched here is known as well.
        let prefix = CloudSyncRecordKind.bookMeta.recordName(key: "")
        let metaKey = recordID.hasPrefix(prefix) ? String(recordID.dropFirst(prefix.count)) : nil
        if let key = pending[recordID]?.envelope.bookKey ?? mirror[recordID]?.envelope.bookKey ?? metaKey,
           hiddenBookKeys.contains(key) || withdrawnBookKeys.contains(key) {
            // This device's own withdrawal coming back: what it queued since stays queued, now as
            // a new server record.
            mirror[recordID]?.serverSystemFields = nil
            return
        }
        pending[recordID] = nil
        pendingDeletes[recordID] = nil
        mirror[recordID] = nil
        // A stopped book is never published again by a later capture, fetched here or not.
        guard let key = metaKey, !key.isEmpty else { return }
        stoppedBookKeys.insert(key)
        for (id, other) in mirror where other.envelope.bookKey == key
            && (other.envelope.recordKind.isBookScoped || other.envelope.recordKind == .bookMeta) {
            mirror[id] = nil
            pending[id] = nil
        }
        for (id, upload) in pending where upload.envelope.bookKey == key { pending[id] = nil }
    }

    /// Records that local data now reflects `outcome.appliedEnvelope`. Ignored (and left to apply
    /// again) when a newer version replaced it in the meantime.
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

    /// Records to apply, in apply order. Book records wait until their book is available; records
    /// with unresolved references are offered again once one of them can be resolved.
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

    /// Live (not deleted) winning records of one kind.
    public func liveEnvelopes(of kind: CloudSyncRecordKind) -> [CloudSyncEnvelope] {
        mirror.values.map(\.envelope).filter { $0.recordKind == kind && !$0.isDeleted }
            .sorted { $0.recordID < $1.recordID }
    }

    // MARK: Local capture

    /// Compares local records with the journal and queues what changed. Runs before fetched
    /// records are applied, so an unapplied local edit is resolved against them rather than lost.
    ///
    /// - Parameters:
    ///   - records: The local records `scope` covers.
    ///   - availableBookKeys: Every book available locally; records of other books are parked.
    ///   - hiddenBookKeys: Every book kept out of sync here (only in the secret vault). Their
    ///     records are withdrawn: queued versions dropped, server copies deleted.
    @discardableResult
    public mutating func captureLocalChanges(
        _ records: [CloudSyncLocalRecord], scope: CloudSyncCaptureScope, availableBookKeys: Set<String>,
        hiddenBookKeys hidden: Set<String>? = nil, deviceID: String, now: Date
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
            if capture(record, deviceID: deviceID, now: now) { result.queued.append(record.recordID) }
        }
        for (id, entry) in mirror.sorted(by: { $0.key < $1.key }) where !seen.contains(id) && scope.covers(entry.envelope) {
            let kind = entry.envelope.recordKind
            guard entry.localDigest != nil, !entry.envelope.isDeleted else { continue }
            if kind.isBookScoped, !(entry.envelope.bookKey.map(availableBookKeys.contains) ?? true) {
                // The book is gone here; its records stay in the cloud for other devices.
                mirror[id]?.localDigest = nil
                mirror[id]?.needsApply = true
                continue
            }
            if commitLocal(entry.envelope.tombstone(at: now, deviceID: deviceID), digest: nil) { result.queued.append(id) }
        }
        return result
    }

    /// Withdraws every record of books that became hidden here, and resumes books that left it.
    private mutating func withdraw(_ hidden: Set<String>, into result: inout CloudSyncCaptureResult) {
        let newlyHidden = hidden.subtracting(hiddenBookKeys)
        stoppedBookKeys.subtract(hiddenBookKeys.subtracting(hidden))
        stoppedBookKeys.subtract(hidden)
        hiddenBookKeys = hidden
        // Records of an already hidden book never re-enter the mirror (capture and receive skip them).
        guard !newlyHidden.isEmpty else { return }
        withdrawnBookKeys.formUnion(newlyHidden)
        for (id, entry) in mirror.sorted(by: { $0.key < $1.key }) {
            let kind = entry.envelope.recordKind
            if kind == .collection {
                if var unresolved = entry.unresolved, !unresolved.bookKeys.isEmpty {
                    let filtered = unresolved.bookKeys.filter { !newlyHidden.contains($0) }
                    if filtered.count != unresolved.bookKeys.count {
                        unresolved.bookKeys = filtered
                        mirror[id]?.unresolved = unresolved.isEmpty ? nil : unresolved
                    }
                }
                if !entry.envelope.isDeleted,
                   var collection = try? entry.envelope.decodePayload(CloudCollectionPayload.self) {
                    let filteredMembers = collection.bookKeys.filter { !newlyHidden.contains($0) }
                    if filteredMembers.count != collection.bookKeys.count,
                       let scrubbed = try? CloudSyncCoding.encode({
                           collection.bookKeys = filteredMembers
                           return collection
                       }()) {
                        var updatedEnvelope = entry.envelope
                        updatedEnvelope.payload = scrubbed
                        mirror[id]?.envelope = updatedEnvelope
                        replacePending(updatedEnvelope)
                        result.queued.append(id)
                    }
                }
            }
            guard kind.isBookScoped || kind == .bookMeta, let key = entry.envelope.bookKey,
                  newlyHidden.contains(key) else { continue }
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

    /// Returns whether the record was queued.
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
        // First sighting of a record the cloud already knows (e.g. a book downloaded from
        // iCloud Drive): without its own timestamp, the cloud version wins.
        if let entry, entry.needsApply, entry.localDigest == nil, record.modifiedAt == nil {
            mirror[id]?.localDigest = digest
            return false
        }
        let stamp = record.modifiedAt ?? (entry?.localDigest == nil ? record.createdAt : now)
        var local = CloudSyncEnvelope(
            recordID: id, recordKind: record.kind, updatedAt: stamp, deviceID: deviceID,
            bookKey: record.bookKey, payload: payload
        )
        // A device's statistics only grow in the cloud, even if local counters were reset,
        // except withdrawn/hidden book keys which are always scrubbed.
        if let entry, let merged = CloudSyncConflictResolver.mergedStats(local, entry.envelope) {
            let finalPayload: Data
            if !excludedKeys.isEmpty,
               let decoded = try? merged.decodePayload(CloudReadingStatsContribution.self),
               let scrubbed = try? CloudSyncCoding.encode(decoded.excluding(bookKeys: excludedKeys)) {
                finalPayload = scrubbed
            } else {
                finalPayload = merged.payload
            }
            if finalPayload == entry.envelope.payload {
                mirror[id]?.localDigest = digest
                return false
            }
            local.payload = finalPayload
            local.updatedAt = max(stamp, entry.envelope.updatedAt)
        }
        return commitLocal(local, digest: digest)
    }

    /// Adds this device's position to the record's merge state. The local position is applied
    /// over when another device's position wins. Nil when the record is not a readable position.
    private mutating func captureProgress(_ record: CloudSyncLocalRecord, digest: String, deviceID: String) -> Bool? {
        guard let position = try? CloudSyncCoding.decode(CloudReadingProgressPayload.self, from: record.payload),
              let time = record.modifiedAt ?? position.updatedAt else { return nil }
        let id = record.recordID
        let candidate = CloudReadingProgressCandidate(
            deviceID: deviceID, updatedAt: time, byteOffset: position.byteOffset, fraction: position.fraction
        )
        let known = pending[id]?.envelope ?? mirror[id]?.envelope
        let base = known.flatMap { $0.isDeleted ? nil : try? $0.decodePayload(CloudReadingProgressPayload.self) }
        guard let joined = CloudReadingProgressMerge.state(
            bookKey: record.bookKey ?? position.bookKey, candidates: (base?.candidates ?? []) + [candidate]
        ) else { return nil }
        let localWins = joined.byteOffset == position.byteOffset && joined.fraction == position.fraction
        if let base, joined == base {
            mirror[id]?.localDigest = digest
            mirror[id]?.needsApply = !localWins
            return false
        }
        guard let envelope = try? CloudReadingProgressMerge.envelope(recordID: id, state: joined) else { return nil }
        // No live state to join (first position, or a tombstone): resolved like any other record.
        guard base != nil else { return commitLocal(envelope, digest: digest) }
        enqueue(envelope, localDigest: digest)
        mirror[id]?.needsApply = !localWins
        return true
    }

    /// A local collection or book keeps the references its last applied cloud version could not
    /// resolve here, so editing it does not drop members, folders or tags that have not arrived.
    private static func patched(
        _ record: CloudSyncLocalRecord, unresolved: CloudSyncUnresolvedReferences?, excluding excludedBookKeys: Set<String>
    ) -> Data? {
        guard let unresolved, !unresolved.isEmpty else { return nil }
        switch record.kind {
        case .collection:
            guard !unresolved.bookKeys.isEmpty,
                  var collection = try? CloudSyncCoding.decode(CloudCollectionPayload.self, from: record.payload) else { return nil }
            for key in unresolved.bookKeys where !excludedBookKeys.contains(key) && !collection.bookKeys.contains(key) {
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

    /// Queues a local version, resolving it first against a fetched version still waiting to be applied.
    private mutating func commitLocal(_ local: CloudSyncEnvelope, digest: String?) -> Bool {
        let id = local.recordID
        guard let entry = mirror[id], entry.needsApply else {
            enqueue(local, localDigest: digest)
            return true
        }
        switch CloudSyncConflictResolver.resolve(local: local, remote: entry.envelope) {
        case .unchanged:
            mirror[id]?.needsApply = false
            mirror[id]?.localDigest = digest
            return false
        case .acceptRemote, .revoked:
            // The fetched version still wins; it is applied over this local state.
            mirror[id]?.localDigest = digest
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
            serverSystemFields: previous?.serverSystemFields, unresolved: previous?.unresolved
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
