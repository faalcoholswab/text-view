import CloudKit
import Foundation
import Network
import Observation
import ReaderCore
import UIKit

/// A book file in iCloud Drive, as listed in settings.
struct CloudBookAssetRow: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let format: BookFormat
    let fileSizeBytes: UInt64
    let state: BookCloudAssetState
    let isInLibrary: Bool
    let isImportRequested: Bool
}

/// One sync session: a started service bound to one verified account, and what it learned.
/// Replaced as a whole when sync is switched off or the account changes.
@MainActor
private final class CloudSyncSession {
    let generation: UInt64
    let capabilities: CloudSyncCapabilities
    let service: CloudKitMetaSyncService
    let store: LibraryStoreActor
    let visibility: CloudSyncVisibility
    let drive: ICloudDriveAssetService?
    var needsFullCapture = true
    /// iCloud Drive upload candidates still to look at (session start, new books, Drive enabled).
    var uploadsPending = true
    var knownUploads = Set<String>()
    var requestedImports = Set<String>()
    /// Keys hidden at the last capture; one leaving the vault is offered to iCloud Drive again.
    var hiddenKeys = Set<String>()
    /// Consecutive Drive upload passes that left something for later.
    var uploadRetryAttempts = 0
    var cycleTask: Task<Void, Never>?
    var driveTask: Task<Void, Never>?
    var driveRetryTask: Task<Void, Never>?
    /// Standalone iCloud Drive work (download requests, evictions); drained when the session retires.
    var auxiliaryTasks: [UUID: Task<Void, Never>] = [:]

    init(
        generation: UInt64, capabilities: CloudSyncCapabilities, service: CloudKitMetaSyncService,
        store: LibraryStoreActor, visibility: CloudSyncVisibility, drive: ICloudDriveAssetService?
    ) {
        self.generation = generation
        self.capabilities = capabilities
        self.service = service
        self.store = store
        self.visibility = visibility
        self.drive = drive
    }
}

/// Owns iCloud sync for the app: runs the entitlement probe, starts a session (CloudKit and
/// iCloud Drive services bound to the verified account) only when it passes, and runs sync
/// cycles — capture local changes, apply fetched records compare-and-set, send.
///
/// Every session has a generation. Switching sync off or an account change invalidates the
/// session synchronously; its cycle is cancelled and drained and its engine shut down before a
/// new session can start, and every result arriving after an `await` is checked against the
/// current generation, so nothing from an old session or account is written afterwards.
@MainActor
@Observable
final class CloudSyncCoordinator {
    private(set) var availability: CloudSyncAvailability = .checking
    private(set) var isServiceRunning = false
    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastErrorMessage: String?
    private(set) var notice: String?
    private(set) var pendingUploadCount = 0
    private(set) var metaSyncEnabled = CloudSyncPreferences.metaEnabled
    private(set) var driveSyncEnabled = CloudSyncPreferences.driveEnabled
    private(set) var wifiOnlyDownloads = CloudSyncPreferences.wifiOnlyDownloads
    private(set) var cloudBooks: [CloudBookAssetRow] = []
    /// A satisfied path over Wi-Fi is known; unknown counts as not on Wi-Fi.
    private(set) var isOnWiFi = false
    /// The sync state file exists but cannot be read; sync stays paused until the user starts over.
    private(set) var isStateUnreadable = false

    /// Timestamp for the first upload of records that keep no modification time of their own.
    private static let baseline = Date(timeIntervalSinceReferenceDate: 0)
    private static let settingsKey = "default"

    @ObservationIgnored private weak var library: LibrarySession?
    @ObservationIgnored private weak var settings: ViewerSettingsStore?
    @ObservationIgnored private weak var readingStats: ReadingStatsStore?
    @ObservationIgnored private weak var incoming: IncomingDocuments?
    @ObservationIgnored private var session: CloudSyncSession?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var attached = false
    @ObservationIgnored private var registeredForPush = false
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var cycleAgain = false
    @ObservationIgnored private var pendingFetch = false
    @ObservationIgnored private var pendingManual = false
    @ObservationIgnored private var manualWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var driveAgain = false
    @ObservationIgnored private var drivePoll: Task<Void, Never>?
    @ObservationIgnored private var isShowingCloudBooks = false
    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Staging copies created before this are an earlier process's leftovers (e.g. an import queue
    /// that ended with the process before reporting back).
    @ObservationIgnored private let processStart = Date()

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            DispatchQueue.main.async { [weak self] in
                if let self, self.isOnWiFi != wifi { self.isOnWiFi = wifi }
            }
        }
        pathMonitor = monitor
        // Install the handler before starting: the monitor delivers the initial path as well as changes.
        monitor.start(queue: DispatchQueue(label: "com.local.textview.cloud-sync.path", qos: .utility))
    }

    /// Connects the local stores once and runs the probe. Nothing touches CloudKit before it passes.
    func attach(
        library: LibrarySession, settings: ViewerSettingsStore, readingStats: ReadingStatsStore,
        incoming: IncomingDocuments
    ) {
        self.library = library
        self.settings = settings
        self.readingStats = readingStats
        self.incoming = incoming
        guard !attached else { return }
        attached = true
        startPathMonitor()
        let processStart = self.processStart
        Task.detached(priority: .utility) { ICloudDriveAssetService.removeLeftovers(createdBefore: processStart) }
        settings.onPersist = { [weak self] in self?.noteLocalChange() }
        readingStats.onLocalChange = { [weak self] in self?.noteLocalChange(statistics: true) }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.enterBackground() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        })
        observers.append(center.addObserver(
            forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.accountMayHaveChanged() }
        })
        refreshAvailability()
    }

    // MARK: Settings actions

    func refreshAvailability() {
        probeTask?.cancel()
        availability = .checking
        probeTask = Task { [weak self] in
            let result = await CloudSyncEntitlementProbe.run()
            guard let self, !Task.isCancelled else { return }
            self.availability = result
            self.reconcile()
        }
    }

    func setMetaSyncEnabled(_ enabled: Bool) {
        guard enabled != metaSyncEnabled else { return }
        metaSyncEnabled = enabled
        CloudSyncPreferences.metaEnabled = enabled
        if enabled {
            notice = nil
            reconcile()
        } else {
            reconcile(retiring: invalidateSession())
        }
    }

    func setDriveSyncEnabled(_ enabled: Bool) {
        guard enabled != driveSyncEnabled else { return }
        driveSyncEnabled = enabled
        CloudSyncPreferences.driveEnabled = enabled
        if enabled {
            session?.uploadsPending = true
            triggerDrive()
        } else {
            drivePoll?.cancel()
            drivePoll = nil
            cloudBooks = []
            session?.requestedImports.removeAll()
        }
    }

    func setWifiOnlyDownloads(_ enabled: Bool) {
        wifiOnlyDownloads = enabled
        CloudSyncPreferences.wifiOnlyDownloads = enabled
    }

    /// "지금 동기화": runs a full cycle (fetch, apply, send) and returns once it finished.
    func syncNow() async {
        guard session != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            manualWaiters.append(continuation)
            scheduleCycle(fetch: true, delay: .zero, manual: true)
        }
    }

    /// Moves an unreadable sync state file aside and starts sync over from this device's data.
    func discardUnreadableState() {
        Task {
            do {
                try await Task.detached(priority: .utility) { try CloudSyncStateFile.discardUnreadable() }.value
            } catch {
                self.lastErrorMessage = String(localized: "동기화 기록 파일을 정리하지 못했어요. 잠시 후 다시 시도해 주세요.")
                return
            }
            self.isStateUnreadable = false
            self.reconcile()
        }
    }

    /// The iCloud Drive book list is on screen; it is kept current only then (or while importing).
    func setCloudBooksVisible(_ visible: Bool) {
        isShowingCloudBooks = visible
        if visible { triggerDrive() }
    }

    /// Downloads a book file from iCloud Drive and imports it into the library once it arrives.
    func download(_ row: CloudBookAssetRow) {
        guard let session, let drive = session.drive else { return }
        if wifiOnlyDownloads && !isOnWiFi {
            lastErrorMessage = String(localized: "Wi-Fi 전용 다운로드가 켜져 있어요. Wi-Fi에 연결되면 내려받을 수 있어요.")
            return
        }
        session.requestedImports.insert(row.id)
        track(session) {
            do { try await drive.startDownload(row.id) } catch {
                guard self.isCurrent(session) else { return }
                session.requestedImports.remove(row.id)
                self.lastErrorMessage = Self.message(for: error)
                return
            }
            self.triggerDrive()
        }
    }

    /// Frees the downloaded iCloud copy of a book that is not in the library; it stays in iCloud.
    func evict(_ row: CloudBookAssetRow) {
        guard let session, let drive = session.drive else { return }
        session.requestedImports.remove(row.id)
        track(session) {
            do { try await drive.evict(row.id) } catch {
                if self.isCurrent(session) { self.lastErrorMessage = String(localized: "이 기기의 iCloud 사본을 지우지 못했어요.") }
                return
            }
            self.triggerDrive()
        }
    }

    /// Runs standalone Drive work as part of `session`, so retiring the session waits for it.
    private func track(_ session: CloudSyncSession, _ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        session.auxiliaryTasks[id] = Task {
            await work()
            session.auxiliaryTasks[id] = nil
        }
    }

    // MARK: Triggers

    func noteLocalChange(statistics: Bool = false) {
        guard session != nil else { return }
        let delay: Duration = ReaderPowerPolicy.current.reduced ? .seconds(120) : (statistics ? .seconds(60) : .seconds(8))
        scheduleCycle(fetch: false, delay: delay)
    }

    private func handle(_ event: CloudSyncServiceEvent, generation: UInt64) {
        guard generation == self.generation, let session else { return }
        switch event {
        case .inboundChanges:
            scheduleCycle(fetch: false, delay: .seconds(1))
        case .sendAcknowledged:
            lastSyncedAt = Date()
            refreshCount(session)
        case .queueChanged:
            refreshCount(session)
        case .accountChanged:
            accountMayHaveChanged()
        case .cloudDataDeleted:
            notice = String(localized: "iCloud에서 동기화 데이터가 삭제되어 동기화를 껐어요. 다시 켜면 이 기기의 데이터를 새로 올려요.")
            setMetaSyncEnabled(false)
        case .quotaExceeded:
            lastErrorMessage = String(localized: "iCloud 저장 공간이 부족해 일부 항목을 올리지 못했어요. 공간을 확보하면 자동으로 다시 시도해요.")
        }
    }

    private func becameActive() {
        switch availability {
        case .notSignedIn, .temporarilyUnavailable, .couldNotDetermine:
            refreshAvailability()
        default:
            if session != nil {
                scheduleCycle(fetch: true, delay: .seconds(1))
            } else if metaSyncEnabled, availability.isAvailable {
                // The library may not have been writable when the session was first wanted.
                reconcile()
            }
        }
    }

    /// The iCloud identity may be another account now: stop at once, then verify again.
    private func accountMayHaveChanged() {
        reconcile(retiring: invalidateSession())
        refreshAvailability()
    }

    private func enterBackground() {
        guard let service = session?.service else { return }
        Task { await service.flush() }
    }

    // MARK: Session lifecycle

    private func isCurrent(_ session: CloudSyncSession) -> Bool {
        self.session === session && session.generation == generation
    }

    private func ensureCurrent(_ session: CloudSyncSession) throws {
        guard isCurrent(session) else { throw CancellationError() }
    }

    /// Ends the current session synchronously: from here on none of its work is published. The
    /// returned session still has to be retired (drained and shut down).
    private func invalidateSession() -> CloudSyncSession? {
        generation &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        scheduledDeadline = nil
        periodicTask?.cancel()
        periodicTask = nil
        drivePoll?.cancel()
        drivePoll = nil
        cycleAgain = false
        driveAgain = false
        pendingFetch = false
        pendingManual = false
        let waiters = manualWaiters
        manualWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        isServiceRunning = false
        isSyncing = false
        pendingUploadCount = 0
        cloudBooks = []
        guard let old = session else { return nil }
        session = nil
        old.cycleTask?.cancel()
        old.driveTask?.cancel()
        old.driveRetryTask?.cancel()
        for task in old.auxiliaryTasks.values { task.cancel() }
        return old
    }

    /// Lifecycle changes run one after another, so a new session never starts before the old
    /// one is fully stopped.
    private func reconcile(retiring retired: CloudSyncSession? = nil) {
        let previous = transition
        transition = Task { [weak self] in
            await previous?.value
            if let retired { await Self.retire(retired) }
            await self?.applyDesiredState()
        }
    }

    /// Stops the session's committers first — the automatic engine (delegate disarmed, operations
    /// cancelled), iCloud Drive and library tracking — so nothing the old session still has in
    /// flight can commit, then drains its cycle and every Drive task.
    private static func retire(_ retired: CloudSyncSession) async {
        await retired.service.shutdown()
        await retired.drive?.invalidate()
        await retired.store.stopCloudTracking(token: retired.generation)
        await retired.cycleTask?.value
        await retired.driveTask?.value
        await retired.driveRetryTask?.value
        // Tasks only start while the session is current, so this set no longer grows.
        for task in Array(retired.auxiliaryTasks.values) { await task.value }
    }

    private func applyDesiredState() async {
        guard availability != .checking else { return }
        let wanted = metaSyncEnabled ? availability.capabilities : nil
        if let current = session {
            if current.capabilities == wanted { return }
            if let retired = invalidateSession() { await Self.retire(retired) }
        }
        guard let wanted, let library else { return }
        await startSession(wanted, library: library)
    }

    private func startSession(_ capabilities: CloudSyncCapabilities, library: LibrarySession) async {
        let generation = self.generation
        guard let store = try? await library.store() else { return }
        let loaded = await Task.detached(priority: .utility) { CloudSyncStateFile.load() }.value
        guard generation == self.generation, metaSyncEnabled, availability.capabilities == capabilities else { return }
        guard case var .loaded(state) = loaded else {
            isStateUnreadable = true
            return
        }
        isStateUnreadable = false
        if state.bind(toAccount: capabilities.accountRecordName) {
            notice = String(localized: "이전 iCloud 계정의 동기화 기록은 지우고, 이 계정으로 새로 동기화해요.")
        }
        let visibility = CloudSyncVisibility()
        do {
            try await store.startCloudTracking(token: generation, handler: { [weak self] in
                Task { @MainActor [weak self] in self?.noteLocalChange() }
            }, visibility: visibility)
        } catch {
            lastErrorMessage = String(localized: "서재를 읽지 못해 iCloud 동기화를 시작하지 못했어요.")
            return
        }
        guard generation == self.generation else {
            await store.stopCloudTracking(token: generation)
            return
        }
        let drive = capabilities.ubiquityToken.map {
            ICloudDriveAssetService(
                containerIdentifier: capabilities.containerIdentifier, accountToken: $0, visibility: visibility
            )
        }
        let service = CloudKitMetaSyncService(
            containerIdentifier: capabilities.containerIdentifier, state: state, visibility: visibility
        )
        let session = CloudSyncSession(
            generation: generation, capabilities: capabilities, service: service, store: store,
            visibility: visibility, drive: drive
        )
        self.session = session
        isServiceRunning = true
        await service.start(events: { [weak self] event in
            Task { @MainActor [weak self] in self?.handle(event, generation: generation) }
        })
        guard isCurrent(session) else { return }
        if !registeredForPush {
            // CloudKit change pushes wake the sync engine; safe now that `aps-environment` is verified.
            registeredForPush = true
            UIApplication.shared.registerForRemoteNotifications()
        }
        startPeriodicFetch()
        scheduleCycle(fetch: true, delay: .zero)
    }

    private func startPeriodicFetch() {
        periodicTask?.cancel()
        let generation = self.generation
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
                guard let self, self.generation == generation else { return }
                // A backstop for missed pushes, only while the app is in use.
                if !ReaderPowerPolicy.current.reduced, UIApplication.shared.applicationState == .active {
                    self.scheduleCycle(fetch: true, delay: .zero)
                }
            }
        }
    }

    private func refreshCount(_ session: CloudSyncSession) {
        Task {
            let count = await session.service.pendingUploadCount
            if self.isCurrent(session) { self.pendingUploadCount = count }
        }
    }

    // MARK: Cycle

    /// Coalesces triggers; an earlier deadline already scheduled is kept.
    private func scheduleCycle(fetch: Bool, delay: Duration, manual: Bool = false) {
        guard session != nil else { return }
        pendingFetch = pendingFetch || fetch
        pendingManual = pendingManual || manual
        let deadline = ContinuousClock.now + delay
        if debounceTask != nil, let scheduledDeadline, scheduledDeadline <= deadline { return }
        scheduledDeadline = deadline
        debounceTask?.cancel()
        let generation = self.generation
        debounceTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.generation == generation else { return }
            self.debounceTask = nil
            self.scheduledDeadline = nil
            self.startCycle()
        }
    }

    private func startCycle() {
        guard let session else { return }
        guard session.cycleTask == nil else {
            cycleAgain = true
            return
        }
        let fetch = pendingFetch
        let manual = pendingManual
        pendingFetch = false
        pendingManual = false
        let waiters = manual ? manualWaiters : []
        if manual { manualWaiters.removeAll() }
        session.cycleTask = Task { [weak self] in
            await self?.runCycle(session, fetch: fetch, manual: manual)
            for waiter in waiters { waiter.resume() }
            guard let self, self.isCurrent(session) else { return }
            session.cycleTask = nil
            if self.cycleAgain {
                self.cycleAgain = false
                self.startCycle()
            }
        }
    }

    private func runCycle(_ session: CloudSyncSession, fetch: Bool, manual: Bool) async {
        guard isCurrent(session) else { return }
        isSyncing = true
        do {
            // A device's first sync learns the cloud state before offering its own as edits.
            if fetch, !(await session.service.hasEngineState) {
                try await session.service.fetch()
                try ensureCurrent(session)
            }
            try await captureAndApply(session)
            if fetch {
                if manual { try await session.service.syncNow() } else { try await session.service.fetch() }
                try ensureCurrent(session)
                lastSyncedAt = Date()
            }
            lastErrorMessage = nil
            triggerDrive()
        } catch is CancellationError {
        } catch {
            if isCurrent(session) { lastErrorMessage = Self.message(for: error) }
        }
        guard isCurrent(session) else { return }
        isSyncing = false
        let count = await session.service.pendingUploadCount
        if isCurrent(session) { pendingUploadCount = count }
    }

    /// Captures local changes, then applies what the journal resolved. A record that changed
    /// locally in between comes back stale and is resolved again against a fresh snapshot.
    private func captureAndApply(_ session: CloudSyncSession) async throws {
        let token = session.generation
        let export = session.needsFullCapture
            ? try await session.store.cloudSyncFullExport(token: token) : try await session.store.cloudSyncChanges(token: token)
        try ensureCurrent(session)
        session.needsFullCapture = false
        // A book leaving the vault is published to iCloud Drive again.
        let revealed = !session.hiddenKeys.subtracting(export.hiddenBookKeys).isEmpty
        session.hiddenKeys = export.hiddenBookKeys
        if export.hasNewBooks || revealed { session.uploadsPending = true }
        let deviceID = await session.service.deviceID
        var records = export.records
        if let stats = await ownStatsRecord(session, deviceID: deviceID) { records.append(stats) }
        if let settings = localSettingsRecord() { records.append(settings) }
        try ensureCurrent(session)
        var requests = try await session.service.capture(
            records, scope: export.scope, availableBookKeys: export.availableBookKeys, hiddenBookKeys: export.hiddenBookKeys
        )
        try ensureCurrent(session)
        await noteOwnStats(session, deviceID: deviceID)
        for _ in 0..<3 where !requests.isEmpty {
            let stale = try await apply(requests, session: session, deviceID: deviceID)
            guard !stale.isEmpty else { break }
            var fresh = try await session.store.cloudRecords(
                for: stale.filter { CloudLibraryExport.kinds.contains($0.recordKind) }, token: token
            )
            try ensureCurrent(session)
            if stale.contains(where: { $0.recordKind == .viewerSettings }), let settings = localSettingsRecord() {
                fresh.records.append(settings)
            }
            requests = try await session.service.capture(
                fresh.records, scope: fresh.scope, availableBookKeys: fresh.availableBookKeys,
                hiddenBookKeys: fresh.hiddenBookKeys
            )
            try ensureCurrent(session)
        }
        await resolveFinishedBooks(session, deviceID: deviceID)
    }

    /// Returns the records that turned out stale.
    private func apply(
        _ requests: [CloudSyncApplyRequest], session: CloudSyncSession, deviceID: String
    ) async throws -> [CloudSyncEnvelope] {
        // Statistics and settings below commit on this actor right after this check.
        try ensureCurrent(session)
        var outcomes: [CloudSyncApplyOutcome] = []
        var stale: [CloudSyncEnvelope] = []
        let envelopes = Dictionary(requests.map { ($0.envelope.recordID, $0.envelope) }, uniquingKeysWith: { first, _ in first })
        let libraryRequests = requests.filter { CloudLibraryExport.kinds.contains($0.envelope.recordKind) }
        let token = session.generation
        if !libraryRequests.isEmpty, let library {
            // The store rejects the write itself once this session's tracking stopped.
            let results = try await library.write(refresh: .both) { try await $0.applyCloudRecords(libraryRequests, token: token) }
            try ensureCurrent(session)
            for result in results {
                switch result {
                case let .applied(outcome): outcomes.append(outcome)
                case let .stale(recordID): if let envelope = envelopes[recordID] { stale.append(envelope) }
                case .deferred: break
                }
            }
        }
        outcomes += applyStats(requests.filter { $0.envelope.recordKind == .readingStats }, deviceID: deviceID)
        for request in requests where request.envelope.recordKind == .viewerSettings {
            switch applySettings(request) {
            case let .applied(outcome)?: outcomes.append(outcome)
            case .stale?: stale.append(request.envelope)
            case .deferred?, nil: break
            }
        }
        try await session.service.markApplied(outcomes)
        return stale
    }

    // MARK: Statistics and settings

    /// This device's own contribution; vault reading and vault books' finishes are never in it.
    private func ownStatsRecord(_ session: CloudSyncSession, deviceID: String) async -> CloudSyncLocalRecord? {
        guard let readingStats, let document = readingStats.cloudDocument() else { return nil }
        let finished = document.localFinishedBookIDs
        let keys = finished.isEmpty ? [:] : await session.store.cloudBookKeys(forIDs: finished)
        let baseline = Self.baseline
        return await Task.detached(priority: .utility) { () -> CloudSyncLocalRecord? in
            let own = document.ownContribution(deviceID: deviceID) { keys[$0] }
            return try? CloudSyncLocalRecord.make(.readingStats, key: deviceID, payload: own, createdAt: baseline)
        }.value
    }

    /// The cloud copy of this device's record is remembered, so a reset carries its total on.
    private func noteOwnStats(_ session: CloudSyncSession, deviceID: String) async {
        guard let own = await session.service.statsContribution(of: deviceID), isCurrent(session) else { return }
        readingStats?.mergeCloud([own], localDeviceID: deviceID)
    }

    /// Other devices' contributions are stored whole and merged idempotently; nothing local is
    /// overwritten. Nothing is acknowledged while the statistics are not loaded.
    private func applyStats(_ requests: [CloudSyncApplyRequest], deviceID: String) -> [CloudSyncApplyOutcome] {
        guard !requests.isEmpty, let readingStats else { return [] }
        var contributions: [CloudReadingStatsContribution] = []
        for request in requests where !request.envelope.isDeleted {
            if let contribution = try? request.envelope.decodePayload(CloudReadingStatsContribution.self) {
                contributions.append(contribution)
            }
        }
        guard readingStats.mergeCloud(contributions, localDeviceID: deviceID) else { return [] }
        return requests.map { CloudSyncApplyOutcome(appliedEnvelope: $0.envelope, localDigest: $0.expectedLocalDigest) }
    }

    private func resolveFinishedBooks(_ session: CloudSyncSession, deviceID: String) async {
        guard let keys = readingStats?.cloudDocument()?.unresolvedFinishedBookKeys, !keys.isEmpty else { return }
        let ids = await session.store.cloudBookIDs(forKeys: keys)
        guard isCurrent(session), !ids.isEmpty else { return }
        readingStats?.mergeCloud([], localDeviceID: deviceID, resolvedBooks: ids)
    }

    private func localSettingsRecord() -> CloudSyncLocalRecord? {
        guard let settings else { return nil }
        return try? CloudSyncLocalRecord.make(
            .viewerSettings, key: Self.settingsKey, payload: settings.value, createdAt: Self.baseline
        )
    }

    /// Compare-and-set like library records: a setting changed since capture is resolved again.
    private func applySettings(_ request: CloudSyncApplyRequest) -> CloudSyncApplyResult? {
        guard let settings else { return nil }
        let envelope = request.envelope
        guard localSettingsRecord()?.digest == request.expectedLocalDigest else { return .stale(recordID: envelope.recordID) }
        if !envelope.isDeleted, let value = try? envelope.decodePayload(ViewerSettings.self) {
            _ = settings.applyCloudValue(value)
        }
        return .applied(CloudSyncApplyOutcome(appliedEnvelope: envelope, localDigest: localSettingsRecord()?.digest))
    }

    // MARK: iCloud Drive

    /// Book files run in their own task, apart from metadata cycles; pending downloads are
    /// polled here without running a metadata cycle.
    private func triggerDrive() {
        guard let session, session.drive != nil else { return }
        guard session.driveTask == nil else {
            driveAgain = true
            return
        }
        session.driveTask = Task { [weak self] in
            await self?.runDrive(session)
            guard let self, self.isCurrent(session) else { return }
            session.driveTask = nil
            if self.driveAgain {
                self.driveAgain = false
                self.triggerDrive()
            }
        }
    }

    private func runDrive(_ session: CloudSyncSession) async {
        guard let drive = session.drive, isCurrent(session) else { return }
        do {
            try await removeWithdrawnAssets(session, drive: drive)
            guard driveSyncEnabled, isCurrent(session) else { return }
            try await uploadAssets(session, drive: drive)
            try await refreshCloudBooks(session, drive: drive)
        } catch is CancellationError {
        } catch let error as CloudDriveError where error == .accountChanged {
            if isCurrent(session) { accountMayHaveChanged() }
            return
        } catch {
            if isCurrent(session) { lastErrorMessage = Self.message(for: error) }
        }
        if isCurrent(session), driveSyncEnabled, !session.requestedImports.isEmpty { scheduleDrivePoll(session) }
    }

    private func scheduleDrivePoll(_ session: CloudSyncSession) {
        drivePoll?.cancel()
        drivePoll = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.isCurrent(session) else { return }
            self.drivePoll = nil
            self.triggerDrive()
        }
    }

    /// Books withdrawn into the secret vault lose their iCloud Drive file, unless a public copy
    /// of the same content is in this library; the Drive actor checks that and deletes in one step.
    private func removeWithdrawnAssets(_ session: CloudSyncSession, drive: ICloudDriveAssetService) async throws {
        for name in await session.service.pendingAssetRemovals.sorted() {
            try ensureCurrent(session)
            _ = try await drive.removeWithdrawn(name)
            try ensureCurrent(session)
            await session.service.clearAssetRemoval(name)
            session.knownUploads.remove(name)
        }
    }

    private func uploadAssets(_ session: CloudSyncSession, drive: ICloudDriveAssetService) async throws {
        let power = ReaderPowerPolicy.current
        guard session.uploadsPending, !power.critical else { return }
        let candidates = try await session.store.cloudDriveCandidates()
        try ensureCurrent(session)
        var budget = power.reduced ? 1 : 4
        var deferred = false
        var failed = false
        let store = session.store
        let visibility = session.visibility
        for book in candidates {
            guard budget > 0 else {
                deferred = true
                break
            }
            guard let digest = book.contentSHA256 else { continue }
            let name = CloudSyncBookKey.assetFileName(contentSHA256: digest, fileExtension: (book.relativePath as NSString).pathExtension)
            guard !session.knownUploads.contains(name) else { continue }
            let id = book.id
            let key = CloudSyncBookKey.make(contentSHA256: digest, bookID: id)
            let result: CloudDriveUploadResult
            do {
                // Checked again right before publishing: a book moved into the vault meanwhile stays private.
                result = try await drive.upload(book) {
                    guard !visibility.isHidden(key) else { return false }
                    return (try? await store.isCloudPublishable(id, contentSHA256: digest)) ?? false
                }
            } catch let error as CloudDriveError where error == .accountChanged {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failed = true
                if isCurrent(session) { lastErrorMessage = String(localized: "책 파일을 iCloud Drive에 올리지 못했어요. 저장 공간과 연결을 확인해 주세요.") }
                continue
            }
            try ensureCurrent(session)
            switch result {
            case .started:
                budget -= 1
                session.knownUploads.insert(name)
            case .alreadyPresent:
                session.knownUploads.insert(name)
            case .unavailable:
                // Possibly transient (folder not ready, book changing); tried again later.
                failed = true
            }
        }
        try ensureCurrent(session)
        if failed || deferred {
            scheduleUploadRetry(session, failed: failed)
        } else {
            session.uploadsPending = false
            session.uploadRetryAttempts = 0
        }
    }

    /// Candidates left for later are looked at again: after the per-pass budget ran out in 30 s;
    /// after failures with backoff (30 s doubling, 15 min cap).
    private func scheduleUploadRetry(_ session: CloudSyncSession, failed: Bool) {
        session.uploadsPending = true
        session.uploadRetryAttempts = failed ? session.uploadRetryAttempts + 1 : 0
        let attempts = max(session.uploadRetryAttempts, 1)
        let delay = min(15 * 60, 30 * pow(2, Double(min(attempts - 1, 10))))
        session.driveRetryTask?.cancel()
        session.driveRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.isCurrent(session) else { return }
            session.driveRetryTask = nil
            self.triggerDrive()
        }
    }

    private func refreshCloudBooks(_ session: CloudSyncSession, drive: ICloudDriveAssetService) async throws {
        guard isShowingCloudBooks || !session.requestedImports.isEmpty else { return }
        // A book only in this device's secret vault is never listed.
        let metas = await session.service.cloudBooks.filter { !session.visibility.isHidden($0.bookKey) }
        let statuses = try await drive.statuses(of: metas.compactMap(\.assetFileName))
        try ensureCurrent(session)
        var rows: [(key: String, row: CloudBookAssetRow)] = []
        for meta in metas {
            guard let name = meta.assetFileName, let status = statuses[name], status.state != .localOnly else { continue }
            guard !session.visibility.isHidden(meta.bookKey) else { continue }
            let inLibrary = session.visibility.hasPublicCopy(meta.bookKey)
            if inLibrary {
                session.requestedImports.remove(name)
                // The library holds its own copy; the iCloud copy on this device would be a duplicate.
                if status.state == .downloaded { try? await drive.evict(name) }
            } else if session.requestedImports.contains(name) {
                try await finishImport(meta, name: name, status: status, session: session, drive: drive)
            }
            try ensureCurrent(session)
            rows.append((key: meta.bookKey, row: CloudBookAssetRow(
                id: name, title: meta.title, format: meta.format, fileSizeBytes: meta.fileSizeBytes,
                state: status.state, isInLibrary: inLibrary, isImportRequested: session.requestedImports.contains(name)
            )))
        }
        try ensureCurrent(session)
        // Visibility is read again here, after every await above, in the same turn as publishing.
        cloudBooks = rows.filter { !session.visibility.isHidden($0.key) }.map { $0.row }
            .sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }

    private func finishImport(
        _ meta: CloudBookMetaPayload, name: String, status: CloudDriveAssetStatus, session: CloudSyncSession,
        drive: ICloudDriveAssetService
    ) async throws {
        if status.downloadFailed {
            session.requestedImports.remove(name)
            lastErrorMessage = String(localized: "iCloud Drive에서 ‘\(meta.title)’을(를) 내려받지 못했어요. 잠시 후 다시 시도해 주세요.")
            return
        }
        guard status.state == .downloaded else { return }
        do {
            guard let copy = try await drive.importCopy(of: name, title: meta.title) else { return }
            guard isCurrent(session), !session.visibility.isHidden(meta.bookKey), let incoming else {
                await drive.discard(copy)
                return
            }
            session.requestedImports.remove(name)
            // The import queue owns the copy until it reports the outcome, which may come long after
            // `receive` (e.g. when the importer could not secure the file at once).
            let staging = copy.staging
            incoming.receive(copy.file, opensAfterImport: false) { _ in
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staging) }
            }
        } catch let error as CloudDriveError where error == .accountChanged {
            throw error
        } catch {
            guard isCurrent(session), !(error is CancellationError) else { throw CancellationError() }
            session.requestedImports.remove(name)
            lastErrorMessage = Self.message(for: error)
        }
    }

    private static func message(for error: Error) -> String {
        if let cloud = error as? CKError {
            switch cloud.code {
            case .networkUnavailable, .networkFailure:
                return String(localized: "네트워크에 연결되지 않아 동기화하지 못했어요. 연결되면 자동으로 다시 시도해요.")
            case .notAuthenticated:
                return String(localized: "iCloud에 로그인되어 있지 않아 동기화하지 못했어요.")
            case .quotaExceeded:
                return String(localized: "iCloud 저장 공간이 부족해요.")
            default:
                return String(localized: "iCloud 동기화 중 문제가 생겼어요. 잠시 후 다시 시도해 주세요.")
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? String(localized: "iCloud 동기화 중 문제가 생겼어요. 잠시 후 다시 시도해 주세요.")
    }
}
