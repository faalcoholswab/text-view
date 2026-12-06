import CloudKit
import Foundation
import OSLog
import ReaderCore

enum CloudSyncServiceEvent: Sendable {
    case inboundChanges
    case sendAcknowledged
    case queueChanged
    case accountChanged
    case cloudDataDeleted
    case quotaExceeded
}

// Create only after the entitlement probe succeeds. All fields use `encryptedValues`.
actor CloudKitMetaSyncService: CKSyncEngineDelegate {
    static let zoneName = "ReadingSync"

    private static let logger = Logger(subsystem: "com.local.textview", category: "cloud-sync")
    private static let saveDelay: Duration = .seconds(3)

    private let container: CKContainer
    private let zoneID = CKRecordZone.ID(zoneName: CloudKitMetaSyncService.zoneName)
    private let visibility: CloudSyncVisibility
    private var engine: CKSyncEngine?
    private var state: CloudSyncLocalState
    private var events: (@Sendable (CloudSyncServiceEvent) -> Void)?
    private var isActive = false
    private var saveTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var deletionCheckTask: Task<Void, Never>?
    private var inFlightSaveGenerations: [String: UInt64] = [:]
    private var inFlightDeleteGenerations: [String: UInt64] = [:]
    private var zoneRetryTask: Task<Void, Never>?
    private var zoneFailures = 0
    private var withheld = Set<String>()

    init(containerIdentifier: String, state: CloudSyncLocalState, visibility: CloudSyncVisibility) {
        container = CKContainer(identifier: containerIdentifier)
        self.state = state
        self.visibility = visibility
    }

    var deviceID: String { state.deviceID }
    var pendingUploadCount: Int { state.journal.pendingChangeCount }
    var hasEngineState: Bool { state.journal.engineState != nil }
    var pendingAssetRemovals: Set<String> { state.journal.pendingAssetRemovals }

    var cloudBooks: [CloudBookMetaPayload] {
        state.journal.liveEnvelopes(of: .bookMeta).compactMap { try? $0.decodePayload(CloudBookMetaPayload.self) }
    }

    func statsContribution(of deviceID: String) -> CloudReadingStatsContribution? {
        let id = CloudSyncRecordKind.readingStats.recordName(key: deviceID)
        guard let envelope = state.journal.mirror[id]?.envelope else { return nil }
        return CloudReadingStatsContribution(envelope: envelope)
    }

    func start(events: @escaping @Sendable (CloudSyncServiceEvent) -> Void) {
        guard engine == nil, !isActive else { return }
        isActive = true
        self.events = events
        let serialization = state.journal.engineState.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase, stateSerialization: serialization, delegate: self
        )
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        if serialization == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
        hand(state.journal.promoteDue(now: Date()), to: engine)
        scheduleDeletionChecks(using: engine)
        scheduleRetry()
        scheduleSave()
    }

    func shutdown() async {
        guard isActive else { return }
        isActive = false
        events = nil
        retryTask?.cancel()
        retryTask = nil
        deletionCheckTask?.cancel()
        deletionCheckTask = nil
        zoneRetryTask?.cancel()
        zoneRetryTask = nil
        saveTask?.cancel()
        saveTask = nil
        inFlightSaveGenerations.removeAll()
        inFlightDeleteGenerations.removeAll()
        writeState()
        let engine = self.engine
        self.engine = nil
        await engine?.cancelOperations()
    }

    func capture(
        _ records: [CloudSyncLocalRecord], scope: CloudSyncCaptureScope, availableBookKeys: Set<String>,
        hiddenBookKeys: Set<String>
    ) throws -> [CloudSyncApplyRequest] {
        let engine = try activeEngine()
        let result = state.journal.captureLocalChanges(
            records, scope: scope, availableBookKeys: availableBookKeys, hiddenBookKeys: hiddenBookKeys,
            deviceID: state.deviceID, now: Date(), statisticsAreSnapshots: true
        )
        var due = CloudSyncDueChanges()
        due.saves = result.queued + withheld.filter { state.journal.pending[$0] != nil }
        due.deletes = result.deletes
        withheld.removeAll()
        hand(due, to: engine)
        if !due.isEmpty || !result.queued.isEmpty {
            scheduleSave()
            events?(.queueChanged)
        }
        return state.journal.applyRequests(availableBookKeys: availableBookKeys)
    }

    func markApplied(_ outcomes: [CloudSyncApplyOutcome]) throws {
        _ = try activeEngine()
        guard !outcomes.isEmpty else { return }
        var superseded = false
        for outcome in outcomes where !state.journal.markApplied(outcome) { superseded = true }
        scheduleSave()
        if superseded { events?(.inboundChanges) }
    }

    func clearAssetRemoval(_ name: String) {
        guard isActive else { return }
        state.journal.clearAssetRemoval(name)
        scheduleSave()
    }

    func syncNow() async throws {
        let engine = try activeEngine()
        hand(state.journal.promoteDue(now: Date(), includingFresh: false), to: engine)
        try await engine.fetchChanges()
        _ = try activeEngine()
        try await engine.sendChanges()
        _ = try activeEngine()
    }

    func fetch() async throws {
        let engine = try activeEngine()
        try await engine.fetchChanges()
        _ = try activeEngine()
    }

    func flush() {
        guard isActive else { return }
        saveTask?.cancel()
        saveTask = nil
        writeState()
    }

    private func activeEngine() throws -> CKSyncEngine {
        guard isActive, let engine else { throw CancellationError() }
        return engine
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard isActive, syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            state.journal.engineState = try? JSONEncoder().encode(update.stateSerialization)
            scheduleSave()
        case .accountChange(let change):
            handleAccountChange(change, engine: syncEngine)
        case .fetchedDatabaseChanges(let changes):
            handleDatabaseChanges(changes, engine: syncEngine)
        case .fetchedRecordZoneChanges(let changes):
            handleFetchedRecords(changes, engine: syncEngine)
        case .sentDatabaseChanges(let sent):
            handleSentDatabaseChanges(sent, engine: syncEngine)
        case .sentRecordZoneChanges(let sent):
            handleSentRecords(sent, engine: syncEngine)
        default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard isActive, syncEngine === engine else { return nil }
        let power = ReaderPowerPolicy.current
        if power.critical, context.reason == .scheduled { return nil }
        let limit = power.reduced ? 50 : 200
        let scope = context.options.scope
        let now = Date()
        var saves: [CKRecord] = []
        var deletes: [CKRecord.ID] = []
        var dropped: [CKSyncEngine.PendingRecordZoneChange] = []
        for change in syncEngine.state.pendingRecordZoneChanges where scope.contains(change) {
            guard saves.count + deletes.count < limit else { break }
            switch change {
            case .saveRecord(let recordID):
                let name = recordID.recordName
                guard recordID.zoneID == zoneID, let envelope = state.journal.batchEnvelope(for: name, now: now) else {
                    dropped.append(change)
                    continue
                }
                let finishes = envelope.recordKind == .readingStats
                    ? CloudReadingStatsContribution(envelope: envelope)?.finishedDayByBook.keys : nil
                if state.journal.pendingDeletionChecks[name] != nil || envelope.bookKey.map(withheldBook) == true
                    || finishes?.contains(where: withheldBook) == true {
                    withheld.insert(name)
                    dropped.append(change)
                    continue
                }
                if let gen = state.journal.pendingUploadGeneration(for: name) {
                    inFlightSaveGenerations[name] = gen
                }
                saves.append(makeRecord(envelope, systemFields: state.journal.mirror[name]?.serverSystemFields))
            case .deleteRecord(let recordID):
                guard recordID.zoneID == zoneID, state.journal.isDeleteDue(recordID.recordName, now: now) else {
                    dropped.append(change)
                    continue
                }
                if let gen = state.journal.pendingDeleteGeneration(for: recordID.recordName) {
                    inFlightDeleteGenerations[recordID.recordName] = gen
                }
                deletes.append(recordID)
            @unknown default:
                dropped.append(change)
            }
        }
        if !dropped.isEmpty { syncEngine.state.remove(pendingRecordZoneChanges: dropped) }
        guard !saves.isEmpty || !deletes.isEmpty else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: saves, recordIDsToDelete: deletes, atomicByZone: false)
    }

    private func withheldBook(_ key: String) -> Bool {
        visibility.isHidden(key) || state.journal.pendingDeletionChecks[CloudSyncRecordKind.bookMeta.recordName(key: key)] != nil
    }

    private func handleFetchedRecords(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges, engine: CKSyncEngine) {
        var due = CloudSyncDueChanges()
        var received = false
        for modification in changes.modifications {
            let record = modification.record
            guard record.recordID.zoneID == zoneID, let envelope = Self.envelope(from: record) else { continue }
            received = true
            switch state.journal.receive(envelope, serverSystemFields: Self.systemFields(of: record)) {
            case .keepLocal, .merged: due.saves.append(record.recordID.recordName)
            case .revoked: due.deletes.append(record.recordID.recordName)
            case .unchanged, .acceptRemote: break
            }
        }
        for deletion in changes.deletions where deletion.recordID.zoneID == zoneID {
            received = true
            state.journal.receiveServerDeletion(recordID: deletion.recordID.recordName)
        }
        scheduleDeletionChecks(using: engine)
        hand(due, to: engine)
        hand(state.journal.promoteDue(now: Date(), includingFresh: false), to: engine)
        if received {
            scheduleSave()
            events?(.inboundChanges)
        }
    }

    private func scheduleDeletionChecks(using engine: CKSyncEngine) {
        guard deletionCheckTask == nil, !state.journal.pendingDeletionChecks.isEmpty else { return }
        deletionCheckTask = Task { [weak self] in await self?.checkDeletions(using: engine) }
    }

    private func checkDeletions(using engine: CKSyncEngine) async {
        defer { if engine === self.engine { deletionCheckTask = nil } }
        var failures = 0
        while !state.journal.pendingDeletionChecks.isEmpty {
            var retryAfter: TimeInterval?
            for (name, generation) in state.journal.pendingDeletionChecks {
                guard isActive, engine === self.engine, !Task.isCancelled else { return }
                let id = CKRecord.ID(recordName: name, zoneID: zoneID)
                let exists: Bool
                do {
                    _ = try await container.privateCloudDatabase.record(for: id)
                    exists = true
                } catch let error as CKError where error.code == .unknownItem {
                    exists = false
                } catch {
                    retryAfter = max(retryAfter ?? 0, (error as? CKError)?.retryAfterSeconds ?? 0)
                    continue
                }
                guard isActive, engine === self.engine, !Task.isCancelled else { return }
                guard state.journal.pendingDeletionChecks[name] == generation else { continue }
                state.journal.resolveDeletionCheck(recordID: name, generation: generation, exists: exists)
                hand(state.journal.promoteDue(now: Date(), includingFresh: false), to: engine)
                scheduleSave()
                events?(.inboundChanges)
            }
            if let retryAfter, !state.journal.pendingDeletionChecks.isEmpty {
                failures += 1
                let delay = max(CloudSyncJournal.retryDelay(afterAttempts: failures), retryAfter)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            } else {
                failures = 0
            }
        }
    }

    private func handleSentRecords(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, engine: CKSyncEngine) {
        var due = CloudSyncDueChanges()
        var acknowledged = false
        for saved in sent.savedRecords where saved.recordID.zoneID == zoneID {
            guard let envelope = Self.envelope(from: saved) else { continue }
            acknowledged = true
            let gen = inFlightSaveGenerations.removeValue(forKey: saved.recordID.recordName)
            if state.journal.acknowledge(envelope, serverSystemFields: Self.systemFields(of: saved), generation: gen) {
                due.saves.append(saved.recordID.recordName)
            }
        }
        for recordID in sent.deletedRecordIDs where recordID.zoneID == zoneID {
            acknowledged = true
            if let gen = inFlightDeleteGenerations.removeValue(forKey: recordID.recordName) {
                state.journal.acknowledgeDelete(recordID: recordID.recordName, generation: gen)
            }
        }
        var needsZone = false
        var conflicts = false
        let now = Date()
        for failure in sent.failedRecordSaves {
            let recordID = failure.record.recordID
            let name = recordID.recordName
            inFlightSaveGenerations.removeValue(forKey: name)
            switch failure.error.code {
            case .serverRecordChanged:
                guard let server = failure.error.serverRecord else {
                    state.journal.clearServerSystemFields(recordID: name)
                    state.journal.recordFailure(recordID: name, now: now, retryAfter: failure.error.retryAfterSeconds)
                    continue
                }
                guard let envelope = Self.envelope(from: server), envelope.version == CloudSyncEnvelope.currentVersion else {
                    if state.journal.resolveForeignVersion(
                        recordID: name, serverVersion: Self.schemaVersion(of: server),
                        serverSystemFields: Self.systemFields(of: server), now: now,
                        retryAfter: failure.error.retryAfterSeconds
                    ) {
                        due.saves.append(name)
                    }
                    continue
                }
                conflicts = true
                switch state.journal.receive(envelope, serverSystemFields: Self.systemFields(of: server)) {
                case .keepLocal, .merged: due.saves.append(name)
                case .revoked: due.deletes.append(name)
                case .unchanged, .acceptRemote: break
                }
            case .zoneNotFound, .unknownItem:
                if failure.error.code == .zoneNotFound { needsZone = true }
                state.journal.clearServerSystemFields(recordID: name)
                if state.journal.recordRecovery(recordID: name, now: now, retryAfter: failure.error.retryAfterSeconds) {
                    due.saves.append(name)
                }
            case .quotaExceeded:
                state.journal.recordFailure(recordID: name, now: now, retryAfter: failure.error.retryAfterSeconds)
                events?(.quotaExceeded)
            default:
                state.journal.recordFailure(recordID: name, now: now, retryAfter: failure.error.retryAfterSeconds)
                Self.logger.error("iCloud save failed (\(failure.error.code.rawValue, privacy: .public)).")
            }
        }
        for (recordID, error) in sent.failedRecordDeletes {
            let gen = inFlightDeleteGenerations.removeValue(forKey: recordID.recordName)
            switch error.code {
            case .unknownItem, .zoneNotFound:
                if let gen {
                    state.journal.acknowledgeDelete(recordID: recordID.recordName, generation: gen)
                }
            default:
                state.journal.recordFailure(recordID: recordID.recordName, now: now, retryAfter: error.retryAfterSeconds)
            }
        }
        if needsZone { engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))]) }
        hand(due, to: engine)
        scheduleRetry()
        scheduleSave()
        if acknowledged { events?(.sendAcknowledged) }
        if conflicts { events?(.inboundChanges) }
    }

    private func handleSentDatabaseChanges(_ sent: CKSyncEngine.Event.SentDatabaseChanges, engine: CKSyncEngine) {
        if sent.savedZones.contains(where: { $0.zoneID == zoneID }) {
            zoneFailures = 0
            zoneRetryTask?.cancel()
            zoneRetryTask = nil
        }
        for failure in sent.failedZoneSaves where failure.zone.zoneID == zoneID {
            zoneFailures += 1
            engine.state.remove(pendingDatabaseChanges: [.saveZone(failure.zone)])
            if failure.error.code == .quotaExceeded { events?(.quotaExceeded) }
            let delay = max(CloudSyncJournal.retryDelay(afterAttempts: zoneFailures), failure.error.retryAfterSeconds ?? 0)
            Self.logger.error("iCloud zone save failed (\(failure.error.code.rawValue, privacy: .public)).")
            zoneRetryTask?.cancel()
            zoneRetryTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                await self?.retryZone()
            }
        }
    }

    private func retryZone() {
        zoneRetryTask = nil
        guard isActive, let engine else { return }
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
    }

    private func handleDatabaseChanges(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges, engine: CKSyncEngine) {
        for deletion in changes.deletions where deletion.zoneID == zoneID {
            switch deletion.reason {
            case .encryptedDataReset:
                state.journal.requeueAll(afterZoneReset: true)
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                hand(state.journal.promoteDue(now: Date()), to: engine)
                scheduleSave()
            default:
                state.journal.reset()
                deactivate(with: .cloudDataDeleted)
                return
            }
        }
    }

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange, engine: CKSyncEngine) {
        switch change.changeType {
        case .signIn:
            deactivate(with: .accountChanged)
        case .signOut, .switchAccounts:
            // Another account must never receive this account's queue or tombstones.
            state.journal.reset()
            state.accountRecordName = nil
            deactivate(with: .accountChanged)
        @unknown default:
            deactivate(with: .accountChanged)
        }
    }

    private func deactivate(with event: CloudSyncServiceEvent) {
        let notify = events
        isActive = false
        events = nil
        retryTask?.cancel()
        retryTask = nil
        deletionCheckTask?.cancel()
        deletionCheckTask = nil
        zoneRetryTask?.cancel()
        zoneRetryTask = nil
        saveTask?.cancel()
        saveTask = nil
        inFlightSaveGenerations.removeAll()
        inFlightDeleteGenerations.removeAll()
        writeState()
        let engine = self.engine
        self.engine = nil
        Task { await engine?.cancelOperations() }
        notify?(event)
    }

    private func hand(_ due: CloudSyncDueChanges, to engine: CKSyncEngine) {
        var changes: [CKSyncEngine.PendingRecordZoneChange] = due.saves.map {
            .saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
        }
        changes += due.deletes.map { .deleteRecord(CKRecord.ID(recordName: $0, zoneID: zoneID)) }
        if !changes.isEmpty { engine.state.add(pendingRecordZoneChanges: changes) }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = nil
        guard isActive, let engine else { return }
        let expired = state.journal.promoteDue(now: Date(), includingFresh: false)
        if !expired.isEmpty {
            hand(expired, to: engine)
            scheduleSave()
        }
        guard let next = state.journal.nextRetryDate else { return }
        let delay = max(0.1, next.timeIntervalSinceNow)
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.scheduleRetry()
        }
    }

    private func scheduleSave() {
        guard isActive, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: CloudKitMetaSyncService.saveDelay) } catch { return }
            await self?.finishScheduledSave()
        }
    }

    private func finishScheduledSave() {
        saveTask = nil
        guard isActive else { return }
        writeState()
    }

    private func writeState() {
        do { try CloudSyncStateFile.save(state) } catch {
            Self.logger.error("iCloud sync state could not be saved; it is retried with the next change.")
        }
    }

    private func makeRecord(_ envelope: CloudSyncEnvelope, systemFields: Data?) -> CKRecord {
        let recordID = CKRecord.ID(recordName: envelope.recordID, zoneID: zoneID)
        let record: CKRecord
        if let systemFields, let known = Self.record(fromSystemFields: systemFields), known.recordID == recordID {
            record = known
        } else {
            record = CKRecord(recordType: envelope.recordKind.recordType, recordID: recordID)
        }
        let deleted: Int = envelope.isDeleted ? 1 : 0
        let payload: Data? = envelope.payload.isEmpty ? nil : envelope.payload
        record.encryptedValues["version"] = envelope.version
        record.encryptedValues["updatedAt"] = envelope.updatedAt.timeIntervalSinceReferenceDate
        record.encryptedValues["deviceID"] = envelope.deviceID
        record.encryptedValues["deleted"] = deleted
        record.encryptedValues["bookKey"] = envelope.bookKey
        record.encryptedValues["payload"] = payload
        return record
    }

    private static func envelope(from record: CKRecord) -> CloudSyncEnvelope? {
        let values = record.encryptedValues
        guard let kind = CloudSyncRecordKind(recordType: record.recordType),
              record.recordID.recordName.hasPrefix(kind.rawValue + "."),
              let version = Self.schemaVersion(of: record),
              let updatedAt = values["updatedAt"] as? Double,
              let deviceID = values["deviceID"] as? String,
              let deleted = values["deleted"] as? Int else { return nil }
        let bookKey = values["bookKey"] as? String
        let payload = values["payload"] as? Data
        return CloudSyncEnvelope(
            version: version, recordID: record.recordID.recordName, recordKind: kind,
            updatedAt: Date(timeIntervalSinceReferenceDate: updatedAt), deviceID: deviceID,
            isDeleted: deleted != 0, bookKey: bookKey, payload: payload ?? Data()
        )
    }

    private static func schemaVersion(of record: CKRecord) -> Int? {
        record.encryptedValues["version"] as? Int
    }

    private static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    private static func record(fromSystemFields data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }
}
