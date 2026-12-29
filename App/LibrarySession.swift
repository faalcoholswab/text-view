import Foundation
import Observation
import OSLog
import ReaderCore
import SwiftData

@MainActor
@Observable
final class LibrarySession {
    private static let logger = Logger(subsystem: "com.local.textview", category: "storage")
    private(set) var status = LibraryStorageStatus.opening
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var writer: LibraryStoreActor?
    @ObservationIgnored private var catalogReader: LibraryCatalogReader?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var inventoryRecovery: Task<Void, Never>?
    @ObservationIgnored private var catalogRefreshTask: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var requestedCatalogRevision = 0
    @ObservationIgnored private var appliedCatalogRevision = 0
    @ObservationIgnored private var attemptedCatalogRevision = 0
    @ObservationIgnored private var needsFullCatalog = false
    @ObservationIgnored private var pendingCatalogBooks = Set<UUID>()
    @ObservationIgnored private var readerWrites = ReaderWriteQueueState<Task<Void, Never>>()
    @ObservationIgnored private var saveAssertions: [UUID: ReaderBackgroundSave] = [:]
    @ObservationIgnored private var readerCompletion: ReaderCompletion?
    private(set) var catalogVersion = 0
    @ObservationIgnored private var catalogRowsByID: [UUID: LibraryCatalogRow] = [:]
    @ObservationIgnored private var orderedCatalog: [LibraryCatalogRow] = []
    @ObservationIgnored private var orderedRecents: [LibraryCatalogRow] = []
    let publicGrid = LibraryCatalogScope()
    let vaultGrid = LibraryCatalogScope()
    @ObservationIgnored private(set) lazy var vaultFilterCache = LibraryView.LibraryFilterCache()
    private(set) var recentRows: [LibraryCatalogRow] = []
    @ObservationIgnored private var recentIndex: LibrarySearchIndex?

    func recentRows(matching query: String) -> [LibraryCatalogRow] {
        let rows = recentRows
        guard !query.isEmpty else { return rows }
        let index = recentIndex ?? LibrarySearchIndex(rows.lazy.map(\.book))
        recentIndex = index
        return index.positions(matching: query).map { rows[$0] }
    }
    private var transferringToVault = Set<UUID>()
    private(set) var isVaultUnlocked = false
    @ObservationIgnored private var vaultAuthorization: VaultAuthorization?
    var currentVaultAuthorization: VaultAuthorization? { isVaultUnlocked ? vaultAuthorization : nil }
    var catalog: [ReadingSelection] { publicGrid.rows.map(\.selection) }
    var vaultCatalog: [ReadingSelection] {
        guard isVaultUnlocked else { return [] }
        return vaultGrid.rows.map(\.selection)
    }
    @ObservationIgnored private(set) var wasExistingInstallation = true
    private(set) var folders: [BookFolder] = []
    private(set) var tags: [BookTag] = []
    private(set) var collections: [BookCollection] = []
    private(set) var catalogRefreshFailed = false
    private(set) var bookmarkContext: ModelContext?
    private(set) var bookmarkGeneration = 0
    private(set) var inventory = LibraryInventory()
    private(set) var missingBookIDs = Set<UUID>()
    @ObservationIgnored private(set) var lastInventoryScan: ContinuousClock.Instant?
    private(set) var backupPublicationRecoveryPending = false
    private(set) var backupPublicationRecoveryError: String?
    private(set) var backupPreferencesPending = false
    private(set) var restorableBackupDate: Date?
    private(set) var backupRestoreFailed = false
    private(set) var restoredLibraryStaysClosed = false
    @ObservationIgnored private weak var attachedSettings: ViewerSettingsStore?
    @ObservationIgnored private var layerSync: Task<Void, Never>?
    @ObservationIgnored private weak var attachedReadingStats: ReadingStatsStore?

    private enum ReaderWrite {
        case progress(ReadingProgress)
        case other(@Sendable (LibraryStoreActor) async throws -> Void)
    }

    private struct ReaderCompletion {
        let bookID: UUID
        let onFinish: @MainActor (UUID, Date) -> Void
        let onReachEnd: @MainActor () -> Void
        var reported = false
        var reachedEnd = false
        var completesAtShownEnd = false
    }

    var canWrite: Bool { status == .persistent }

    func attachPersistence(settings: ViewerSettingsStore, readingStats: ReadingStatsStore) {
        attachedSettings = settings
        attachedReadingStats = readingStats
    }

    func openIfNeeded() async {
        guard status == .opening else { return }
        await retryOpen()
    }

    func retryOpen() async {
        if let opening {
            await opening.value
            return
        }
        guard !canWrite else { return }
        status = .opening
        restorableBackupDate = nil
        restoredLibraryStaysClosed = false
        let task = Task {
            defer { opening = nil }
            do {
                let (container, writer, wasExistingInstallation, isRestored) = try await Task.detached(priority: .userInitiated) {
                    let (schema, configuration) = Self.storeConfiguration()
                    let isRestored = try LibraryStoreRestore.resume(
                        at: configuration.url, beforeReplacing: CloudSyncStateFile.forgetSyncedRecords
                    )
                    let defaults = UserDefaults.standard
                    let onboardingKey = "onboarding.wasExistingInstallation"
                    let existed: Bool
                    if let recorded = defaults.object(forKey: onboardingKey) as? Bool {
                        existed = recorded
                    } else {
                        existed = FileManager.default.fileExists(atPath: configuration.url.path)
                        defaults.set(existed, forKey: onboardingKey)
                    }
                    let version = LibraryMigrationPlan.targetVersion
                    let versionKey = "library.lastOpenedSchemaVersion"
                    do {
                        try LibraryStoreMigrationBackup.createIfNeeded(
                            at: configuration.url, targetVersion: version, lastOpenedVersion: defaults.string(forKey: versionKey)
                        )
                    } catch {
                        throw LibraryOpeningError(failure: .migrationBackup, underlying: error)
                    }
                    let container = try ModelContainer(
                        for: schema, migrationPlan: LibraryMigrationPlan.self, configurations: [configuration]
                    )
                    defaults.set(version, forKey: versionKey)
                    return (container, LibraryStoreActor(modelContainer: container), existed, isRestored)
                }.value
                self.wasExistingInstallation = wasExistingInstallation
                if isRestored {
                    try await writer.reconcileRestoredStore()
                    try await Task.detached(priority: .userInitiated) {
                        try LibraryStoreRestore.complete(at: Self.storeConfiguration().configuration.url)
                    }.value
                }
                let (initialInventory, publicationReady) = try await writer.prepareOpening()
                do {
                    try await applyPendingBackupPreferences(using: writer)
                } catch {
                    backupPreferencesPending = true
                    Self.logger.error("Restored settings or stats will retry on the next activation or unlock.")
                }
                lastInventoryScan = ContinuousClock().now
                let initialCatalog = try await writer.initialCatalog { [weak self] id in
                    Task { @MainActor [weak self] in
                        self?.refreshCatalog(bookID: id)
                    }
                }
                applyInventory(initialInventory)
                self.container = container
                self.catalogReader = LibraryCatalogReader(container: container)
                self.writer = writer
                requestedCatalogRevision += 1
                appliedCatalogRevision = requestedCatalogRevision
                attemptedCatalogRevision = requestedCatalogRevision
                catalogRefreshFailed = false
                applyCatalog(initialCatalog)
                await attachViewerSettingsLayers(using: writer)
                refreshBookmarks()
                backupPublicationRecoveryPending = !publicationReady
                backupPublicationRecoveryError = publicationReady ? nil
                    : String(localized: "이전 복원 작업의 임시 파일을 아직 정리하지 못했어요. 기기 잠금을 해제하거나 여유 공간을 확인한 뒤 다시 시도해 주세요.")
                status = .persistent
            } catch {
                let openingError = error as? LibraryOpeningError
                let underlying = openingError?.underlying ?? error
                Self.logger.error("Persistent library could not open: \(String(describing: underlying), privacy: .private)")
                let failure = openingError?.failure ?? .storeOpen
                if failure == .storeOpen {
                    let isUnfinished: Bool
                    (restorableBackupDate, restoredLibraryStaysClosed, isUnfinished) = await Task.detached(priority: .userInitiated) {
                        let store = Self.storeConfiguration().configuration.url
                        let isInstalled = (try? LibraryStoreRestore.isInstalled(at: store)) == true
                        return (
                            LibraryStoreRestore.backupDate(at: store, targetVersion: LibraryMigrationPlan.targetVersion),
                            isInstalled, !isInstalled && (try? LibraryStoreRestore.hasStarted(at: store)) == true
                        )
                    }.value
                    if isUnfinished { backupRestoreFailed = true }
                }
                status = .unavailable(failure)
            }
        }
        opening = task
        await task.value
    }

    private nonisolated static func storeConfiguration() -> (schema: Schema, configuration: ModelConfiguration) {
        let schema = Schema(versionedSchema: LibraryCurrentSchema.self)
        return (schema, ModelConfiguration(
            "TextViewLibrary", schema: schema, groupContainer: .none, cloudKitDatabase: .none
        ))
    }

    func restoreBackupMadeBeforeUpdate() async {
        guard opening == nil, status == .unavailable(.storeOpen), restorableBackupDate != nil else { return }
        restorableBackupDate = nil
        backupRestoreFailed = false
        do {
            try await Task.detached(priority: .userInitiated) {
                try LibraryStoreRestore.prepare(
                    at: Self.storeConfiguration().configuration.url, targetVersion: LibraryMigrationPlan.targetVersion
                )
            }.value
        } catch {
            Self.logger.error("The library backup could not be prepared: \(String(describing: error), privacy: .private)")
            backupRestoreFailed = true
        }
        await retryOpen()
    }

    func store() async throws -> LibraryStoreActor {
        guard canWrite, let writer else { throw LibraryStoreError.unavailable }
        return writer
    }

    private func attachViewerSettingsLayers(using writer: LibraryStoreActor) async {
        await serializedLayerSync { await self.attachLayersNow(using: writer) }
    }

    private func serializedLayerSync(_ body: @escaping @MainActor () async -> Void) async {
        let previous = layerSync
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        layerSync = task
        await task.value
    }

    private func attachLayersNow(
        using writer: LibraryStoreActor, after reconcile: ViewerSettingsLayerReconciliation? = nil
    ) async {
        guard let settings = attachedSettings else { return }
        do {
            let layers: [String: Data]
            let reconciled: ViewerSettingsLayerReconciliation
            if let reconcile {
                (layers, reconciled) = (try await writer.viewerSettingsOverrideRows(), reconcile)
            } else {
                (layers, reconciled) = try await writer.viewerSettingsOverrides()
            }
            settings.attachLayers(layers, reconciled: reconciled) { key, data in
                do {
                    try await writer.saveViewerSettingsOverride(data, forKey: key)
                } catch {
                    Self.logger.error("A book's own viewer settings could not be saved yet; the change stays pending.")
                    throw error
                }
            }
        } catch {
            Self.logger.error("Books' own viewer settings could not be loaded; books use the defaults.")
        }
    }

    private func reconcileViewerSettingsLayers(using writer: LibraryStoreActor) async {
        await serializedLayerSync { await self.reconcileLayersNow(using: writer) }
    }

    private func reconcileLayersNow(using writer: LibraryStoreActor) async {
        guard let settings = attachedSettings, settings.layersAvailable else { return }
        do {
            let reconciled = try await writer.reconcileViewerSettingsLayers()
            if reconciled.plan.changesLayers {
                await attachLayersNow(using: writer, after: reconciled)
            } else {
                settings.follow(reconciled)
            }
        } catch {
            Self.logger.error("Series and folder viewer settings could not be reconciled; the next change retries.")
        }
    }

    func applyPendingBackupPreferences(using openingWriter: LibraryStoreActor? = nil) async throws {
        guard let writer = openingWriter ?? self.writer else { throw LibraryStoreError.unavailable }
        if openingWriter == nil { await attachViewerSettingsLayers(using: writer) }
        guard let journal = try await writer.committedBackupPreferences() else {
            backupPreferencesPending = false
            return
        }
        backupPreferencesPending = true
        if let settings = journal.viewerSettings {
            guard let store = attachedSettings, store.applyRestored(settings) else {
                throw BackupPreferencesError.saveFailed
            }
        }
        if let stats = journal.readingStats {
            guard let statsStore = attachedReadingStats else {
                throw BackupPreferencesError.saveFailed
            }
            do {
                _ = try await statsStore.applyRestoredBackup(
                    stats, provenance: journal.readingStatsProvenance,
                    // Replay uses the restore's authorization, not the current lock state.
                    preservePrivate: journal.preservePrivateReadingStats == true
                )
            } catch {
                throw BackupPreferencesError.saveFailed
            }
        }
        try await writer.finishBackupPreferences(journal.id)
        backupPreferencesPending = false
    }

    func retryPendingBackupPreferences() async {
        guard backupPreferencesPending, canWrite else { return }
        do {
            try await applyPendingBackupPreferences()
        } catch {
            Self.logger.error("Restored settings or stats still pending: \(String(describing: error), privacy: .private)")
        }
    }

    func readerSelection(_ id: UUID, using access: BookFileAccess.Lease? = nil,
                         syncRemoteProgress: Bool = false) async throws -> ReadingSelection {
        await drainReaderWrites(for: id)
        try Task.checkCancellation()
        let actor = try await store()
        await actor.reconcileTextReplacement(for: id)
        if syncRemoteProgress {
            await RemoteProgressSyncService.shared.pullOnOpen(id, store: actor)
        }
        try Task.checkCancellation()
        let selection = try await actor.readingSelection(id)
        guard !selection.book.isSecretVault || isVaultUnlocked else { throw LibraryOrganizationError.vaultLocked }
        guard !transferringToVault.contains(id) else { throw LibraryOrganizationError.vaultLocked }
        return ReadingSelection(book: selection.book, progress: selection.progress, fileAccess: access)
    }

    func readerBookNeighbors(for id: UUID, isSecretVault: Bool) -> BookNeighbors {
        guard !isSecretVault || isVaultUnlocked else { return .none }
        let scope = isSecretVault ? vaultGrid : publicGrid
        return scope.neighbors(of: id)
    }

    func publicBookForSpotlight(_ id: UUID) -> Book? {
        publicGrid.rows.first(where: { $0.id == id })?.book
    }

    func openReadingFile(for book: Book) async throws -> BookFileAccess.Lease {
        guard canPresent(book) else { throw LibraryOrganizationError.vaultLocked }
        let actor = try await store()
        return try await BookFileAccess.open(book, in: actor)
    }

    func canPresent(_ book: Book) -> Bool {
        guard !transferringToVault.contains(book.id), !book.isSecretVault || isVaultUnlocked else { return false }
        if let current = catalogRowsByID[book.id] {
            return current.book.isSecretVault == book.isSecretVault
        }
        return true
    }

    func relinkOriginal(_ id: UUID, using delivery: DeliveredFile) async throws {
        guard delivery.isLinkedOriginal else { throw BookFileAccessError.notLinked }
        try await write {
            _ = try await FileImportService.importDelivered(delivery, replacing: id, into: $0)
        }
    }

    func enqueueReaderWrite(
        for id: UUID,
        retries: Int = 0,
        _ operation: @escaping @Sendable (LibraryStoreActor) async throws -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) {
        enqueueReaderWrite(for: id, retries: retries, write: .other(operation), onFailure: onFailure)
    }

    func enqueueReaderProgress(_ progress: ReadingProgress, onFailure: @escaping @MainActor () -> Void) {
        enqueueReaderWrite(for: progress.bookID, retries: 0, write: .progress(progress), onFailure: onFailure)
    }

    private func enqueueReaderWrite(
        for id: UUID, retries: Int, write: ReaderWrite, onFailure: @escaping @MainActor () -> Void
    ) {
        guard canWrite else {
            if case .progress = write { readerWrites.recordPositionFailure(for: id) }
            onFailure()
            return
        }
        scheduleReaderWrite(for: id, retries: retries, onFailure: onFailure) { write }
    }

    func enqueueFinalReaderProgress(for id: UUID, progress: @escaping @MainActor () async -> ReadingProgress?) {
        scheduleReaderWrite(for: id, retries: 2, onFailure: {}) {
            await progress().map(ReaderWrite.progress)
        }
    }

    private func scheduleReaderWrite(
        for id: UUID, retries: Int, onFailure: @escaping @MainActor () -> Void,
        write: @escaping @MainActor () async -> ReaderWrite?
    ) {
        let token = UUID()
        readerWrites.enqueue(for: id, token: token) { predecessor in
            Task {
                await predecessor?.value
                defer { finishReaderWrite(id, token: token) }
                guard let write = await write() else { return }
                await performReaderWrite(id, token: token, retries: retries, write: write, onFailure: onFailure)
            }
        }
    }

    private func performReaderWrite(
        _ id: UUID, token: UUID, retries: Int, write: ReaderWrite,
        onFailure: @MainActor () -> Void
    ) async {
        var attempt = 0
        while true {
            do {
                let actor = try await store()
                switch write {
                case let .progress(progress):
                    let checkCompletion = readerCompletion?.bookID == id && readerCompletion?.reported == false
                        && readerCompletion?.completesAtShownEnd == false && progress.fraction >= 0.98
                    let finishedAt = try await actor.updateProgress(progress, checkingCompletion: checkCompletion)
                    readerWrites.clearPositionFailure(for: id)
                    if let finishedAt { reportReaderCompletion(for: id, at: finishedAt) }
                case let .other(operation):
                    try await operation(actor)
                }
                return
            } catch {
                Self.logger.error("Reader write failed: \(String(describing: error), privacy: .private)")
                if readerWrites.canRetry(token, for: id, attempt: attempt, retries: retries) {
                    attempt += 1
                    try? await Task.sleep(for: .milliseconds(200 * attempt))
                    continue
                }
                if case .progress = write { readerWrites.recordPositionFailure(for: id) }
                onFailure()
                return
            }
        }
    }

    private func finishReaderWrite(_ id: UUID, token: UUID) {
        if readerWrites.finish(for: id, token: token) {
            saveAssertions.removeValue(forKey: id)?.end()
        }
    }

    func assertBackgroundTime(for id: UUID) {
        if readerWrites[id] != nil, saveAssertions[id] == nil {
            saveAssertions[id] = ReaderBackgroundSave()
        }
    }

    func observeReaderCompletion(
        for id: UUID, onFinish: @escaping @MainActor (UUID, Date) -> Void,
        onReachEnd: @escaping @MainActor () -> Void
    ) {
        readerCompletion = ReaderCompletion(bookID: id, onFinish: onFinish, onReachEnd: onReachEnd)
    }

    func readerDidShowEnd(for id: UUID) {
        guard var completion = readerCompletion, completion.bookID == id, !completion.reachedEnd else { return }
        completion.reachedEnd = true
        readerCompletion = completion
        completion.onReachEnd()
    }

    func readerCompletesAtShownEnd(_ value: Bool, for id: UUID) {
        guard readerCompletion?.bookID == id, readerCompletion?.completesAtShownEnd != value else { return }
        readerCompletion?.completesAtShownEnd = value
    }

    func readerDidDisplayEntireFinalChapter(for id: UUID) {
        readerDidShowEnd(for: id)
        reportReaderCompletion(for: id, at: Date())
    }

    private func reportReaderCompletion(for id: UUID, at date: Date) {
        guard var completion = readerCompletion, completion.bookID == id, !completion.reported else { return }
        completion.reported = true
        readerCompletion = completion
        completion.onFinish(id, date)
    }

    func readerDidClose(_ id: UUID) async -> ReaderPositionSaveState {
        await drainReaderWrites(for: id)
        let result = readerPositionSaveState(for: id)
        if readerCompletion?.bookID == id { readerCompletion = nil }
        await refreshCatalogNow(bookID: id)
        return result
    }

    func acknowledgeReaderSaveFailure(for id: UUID) {
        readerWrites.clearPositionFailure(for: id)
    }

    typealias ReaderPositionSaveState = ReaderWriteQueueState<Task<Void, Never>>.SaveState

    func readerPositionSaveState(for id: UUID) -> ReaderPositionSaveState {
        readerWrites.saveState(for: id)
    }

    func refreshReaderCatalog(for id: UUID) async {
        await refreshCatalogNow(bookID: id)
    }

    func drainReaderWrites(for id: UUID) async {
        while let write = readerWrites[id] { await write.task.value }
    }

    enum ReadScope { case catalog, bookmarks, both }

    func write<T: Sendable>(
        refresh: ReadScope = .catalog,
        _ operation: @Sendable (LibraryStoreActor) async throws -> T
    ) async throws -> T {
        let actor = try await store()
        let result = try await operation(actor)
        if refresh != .bookmarks { await reconcileViewerSettingsLayers(using: actor) }
        switch refresh {
        case .catalog:
            await refreshCatalogNow()
        case .bookmarks:
            refreshBookmarks()
        case .both:
            await refreshCatalogNow()
            refreshBookmarks()
        }
        return result
    }

    func refreshCatalog() { refreshCatalog(bookID: nil) }

    private func refreshCatalog(bookID: UUID?) {
        guard requestCatalogRefresh(bookID: bookID) != nil else { return }
        ensureCatalogRefreshRunning()
    }

    private func requestCatalogRefresh(bookID: UUID?) -> Int? {
        guard writer != nil else { return nil }
        if let bookID {
            pendingCatalogBooks.insert(bookID)
        } else {
            needsFullCatalog = true
        }
        requestedCatalogRevision += 1
        return requestedCatalogRevision
    }

    private func refreshCatalogNow(bookID: UUID?) async {
        guard let targetRevision = requestCatalogRefresh(bookID: bookID) else { return }
        await waitForCatalogRefresh(through: targetRevision)
    }

    func refreshCatalogNow() async { await refreshCatalogNow(bookID: nil) }

    func refreshCatalogIfNeeded() async {
        guard catalogRefreshFailed || appliedCatalogRevision < requestedCatalogRevision, writer != nil else { return }
        if catalogRefreshTask == nil {
            if catalogRefreshFailed { needsFullCatalog = true }
            requestedCatalogRevision += 1
        }
        let targetRevision = requestedCatalogRevision
        await waitForCatalogRefresh(through: targetRevision)
    }

    private func ensureCatalogRefreshRunning() {
        guard catalogRefreshTask == nil, writer != nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runCatalogRefreshLoop(token: token)
        }
        catalogRefreshTask = (id: token, task: task)
    }

    private func waitForCatalogRefresh(through targetRevision: Int) async {
        while appliedCatalogRevision < targetRevision && attemptedCatalogRevision < targetRevision {
            guard writer != nil else { return }
            if let active = catalogRefreshTask {
                await active.task.value
                continue
            }
            ensureCatalogRefreshRunning()
            if let active = catalogRefreshTask {
                await active.task.value
            } else {
                return
            }
        }
    }

    private func runCatalogRefreshLoop(token: UUID) async {
        defer {
            if catalogRefreshTask?.id == token {
                catalogRefreshTask = nil
            }
        }
        while appliedCatalogRevision < requestedCatalogRevision {
            guard catalogRefreshTask?.id == token, let writer, let catalogReader else { return }
            let targetRevision = requestedCatalogRevision
            let bookIDs = pendingCatalogBooks
            let full = needsFullCatalog || bookIDs.isEmpty
            needsFullCatalog = false
            pendingCatalogBooks.removeAll()
            func rearm() {
                if full { needsFullCatalog = true }
                pendingCatalogBooks.formUnion(bookIDs)
            }
            do {
                if full {
                    let snapshot = try await catalogReader.catalogSnapshot()
                    guard !Task.isCancelled, catalogRefreshTask?.id == token else { rearm(); return }
                    applyCatalog(snapshot)
                } else {
                    let selections = try await writer.catalogSelections(for: bookIDs)
                    guard !Task.isCancelled, catalogRefreshTask?.id == token else { rearm(); return }
                    if selections.count == bookIDs.count,
                       selections.allSatisfy({ catalogRowsByID[$0.id] != nil }) {
                        applyBookChanges(selections)
                    } else {
                        let snapshot = try await catalogReader.catalogSnapshot()
                        guard !Task.isCancelled, catalogRefreshTask?.id == token else { rearm(); return }
                        applyCatalog(snapshot)
                    }
                }
                appliedCatalogRevision = targetRevision
                attemptedCatalogRevision = max(attemptedCatalogRevision, targetRevision)
                if appliedCatalogRevision >= requestedCatalogRevision {
                    catalogRefreshFailed = false
                }
            } catch is CancellationError {
                rearm()
                return
            } catch {
                guard catalogRefreshTask?.id == token else { return }
                needsFullCatalog = true
                attemptedCatalogRevision = max(attemptedCatalogRevision, targetRevision)
                catalogRefreshFailed = appliedCatalogRevision < requestedCatalogRevision
                Self.logger.error("Library catalog could not refresh: \(String(describing: error), privacy: .private)")
                return
            }
        }
    }

    private func applyCatalog(_ snapshot: CatalogSnapshot) {
        attachedReadingStats?.queueVaultFinishedBooks(Set(snapshot.all.lazy.filter { $0.book.isSecretVault }.map(\.id)))
        if folders != snapshot.folders { folders = snapshot.folders }
        if tags != snapshot.tags { tags = snapshot.tags }
        if collections != snapshot.collections { collections = snapshot.collections }
        var updatedRows: [UUID: LibraryCatalogRow] = [:]
        updatedRows.reserveCapacity(snapshot.all.count)
        var changes = CatalogChanges()
        for selection in snapshot.all {
            if let row = catalogRowsByID[selection.id], row.book == selection.book {
                update(row, with: selection.progress, changes: &changes)
                updatedRows[row.id] = row
            } else {
                changes.metadata = true
                updatedRows[selection.id] = LibraryCatalogRow(selection)
            }
        }
        if changes.metadata || updatedRows.count != catalogRowsByID.count {
            changes.metadata = true
            catalogRowsByID = updatedRows
            orderedCatalog = snapshot.all.compactMap { updatedRows[$0.id] }
            orderedRecents = snapshot.recent.compactMap { updatedRows[$0.id] }
            publishCatalogScopes()
        }
        publishChanges(changes)
        reconcileReadingStatsWithdrawals()
    }

    private struct CatalogChanges {
        var metadata = false
        var progress = false
    }

    private func applyBookChanges(_ selections: [ReadingSelection]) {
        attachedReadingStats?.queueVaultFinishedBooks(Set(selections.lazy.filter { $0.book.isSecretVault }.map(\.id)))
        var changes = CatalogChanges()
        var replacements: [UUID: LibraryCatalogRow] = [:]
        for selection in selections {
            guard let row = catalogRowsByID[selection.id] else { continue }
            if row.book == selection.book {
                update(row, with: selection.progress, changes: &changes)
            } else {
                let replacement = LibraryCatalogRow(selection)
                replacements[row.id] = replacement
                catalogRowsByID[row.id] = replacement
            }
        }
        if !replacements.isEmpty {
            changes.metadata = true
            orderedCatalog = orderedCatalog.map { replacements[$0.id] ?? $0 }
            orderedRecents.removeAll { replacements[$0.id] != nil }
            for row in replacements.values where row.book.lastOpenedAt != nil {
                let index = orderedRecents.firstIndex {
                    ReadingSelection.recentlyOpenedFirst(row.book, $0.book)
                } ?? orderedRecents.endIndex
                orderedRecents.insert(row, at: index)
            }
            publishCatalogScopes()
        }
        publishChanges(changes)
    }

    private func update(_ row: LibraryCatalogRow, with progress: ReadingProgress?, changes: inout CatalogChanges) {
        guard row.savedProgress != progress else { return }
        changes.progress = true
        if row.book.isSecretVault ? isVaultUnlocked : !transferringToVault.contains(row.id) {
            let grid = row.book.isSecretVault ? vaultGrid : publicGrid
            grid.updateProgress(progress, for: row)
        } else {
            _ = row.updateProgress(progress)
        }
    }

    private func publishChanges(_ changes: CatalogChanges) {
        if changes.metadata || changes.progress { catalogVersion += 1 }
    }

    private func publishCatalogScopes() {
        let isPublic: (LibraryCatalogRow) -> Bool = {
            LibraryOrganizer.Scope.library.includes($0.book) && !self.transferringToVault.contains($0.id)
        }
        publicGrid.replaceRows(orderedCatalog.filter(isPublic))
        let recents = orderedRecents.filter(isPublic)
        if !recentRows.elementsEqual(recents, by: { $0 === $1 }) {
            recentIndex = nil
            recentRows = recents
        }
        publishVaultScope()
    }

    private func publishVaultScope() {
        vaultGrid.replaceRows(isVaultUnlocked
            ? orderedCatalog.filter { LibraryOrganizer.Scope.vaultUnlocked.includes($0.book) }
            : [])
    }

    var vaultBookIDsForReadingStats: Set<UUID> {
        _ = catalogVersion
        return transferringToVault.union(orderedCatalog.lazy.filter { $0.book.isSecretVault }.map(\.id))
    }

    private func applyInventory(_ next: LibraryInventory) {
        if missingBookIDs != next.missing { missingBookIDs = next.missing }
        if inventory.missing != next.missing || inventory.orphans != next.orphans ||
            inventory.unfinishedImports != next.unfinishedImports || inventory.recoveryConflicts != next.recoveryConflicts {
            inventory = next
        }
    }

    private func refreshBookmarks() {
        bookmarkContext = freshReadContext()
        bookmarkGeneration += 1
    }

    private func freshReadContext() -> ModelContext? {
        guard let container else { return nil }
        // SwiftData on iOS 17 can retain stale models after an actor save.
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    func refreshInventory() async {
        guard let writer else { return }
        if backupPublicationRecoveryPending || inventory.unfinishedImports {
            await recoverInventory(using: writer)
            return
        }
        do {
            applyInventory(try await writer.inventory())
            lastInventoryScan = ContinuousClock().now
        } catch {
            Self.logger.error("Library files could not be checked: \(String(describing: error), privacy: .private)")
        }
    }

    func retryBackupPublicationRecovery() async {
        guard backupPublicationRecoveryPending, let writer else { return }
        await recoverInventory(using: writer)
    }

    private func recoverInventory(using writer: LibraryStoreActor) async {
        if let inventoryRecovery {
            await inventoryRecovery.value
            return
        }
        let task = Task {
            defer { inventoryRecovery = nil }
            do {
                try await writer.reconcileBackupPublications()
                backupPublicationRecoveryPending = false
                backupPublicationRecoveryError = nil
                let reconciled = try await FileImportService.reconcileImports(in: writer)
                await writer.reconcileTextReplacements()
                applyInventory(inventory.updated(by: reconciled))
                if reconciled != nil { lastInventoryScan = ContinuousClock().now }
                await refreshCatalogNow()
            } catch {
                Self.logger.error("Library recovery still pending: \(String(describing: error), privacy: .private)")
            }
        }
        inventoryRecovery = task
        await task.value
    }
}

extension LibrarySession {
    func librarySearchBooks() -> [Book] {
        let rows = isVaultUnlocked ? publicGrid.rows + vaultGrid.rows : publicGrid.rows
        return rows.compactMap { row in
            let book = row.book
            return book.format != .comicArchive && canPresent(book) ? book : nil
        }
    }

    func librarySearchSourceIsCurrent(_ book: Book) -> Bool {
        _ = catalogVersion
        return canPresent(book) && catalogRowsByID[book.id]?.book.hasSameLibrarySearchSource(as: book) == true
    }
}

extension LibrarySession {
    func unlockVault(using privacyLock: PrivacyLockManager) {
        guard privacyLock.isEnabled, !privacyLock.isLocked, privacyLock.consumeVaultAuthentication() else { return }
        vaultAuthorization?.revoke()
        let authorization = VaultAuthorization()
        vaultAuthorization = authorization
        BookTranslationService.useVaultAuthorization(authorization)
        isVaultUnlocked = true
        publishVaultScope()
    }

    func lockVault() {
        let wasUnlocked = isVaultUnlocked
        vaultAuthorization?.revoke()
        vaultAuthorization = nil
        isVaultUnlocked = false
        if wasUnlocked {
            vaultFilterCache.clear()
            #if canImport(libarchive)
            do { try ArchiveEntryDiskCache.shared.purgeAll() }
            catch { Self.logger.error("Could not purge the archive entry cache when locking the vault.") }
            #endif
        }
        publishVaultScope()
        if wasUnlocked { AIVaultTransition.didLockVault() }
    }

    func moveBooksToVault(_ ids: Set<UUID>, intoVault: Bool) async throws {
        guard let authorization = vaultAuthorization else { throw LibraryOrganizationError.vaultLocked }
        let actor = try await store()
        try authorization.check()
        guard transferringToVault.isDisjoint(with: ids) else { throw LibraryOrganizationError.vaultLocked }
        let cacheReservation = intoVault ? PublicBookCacheFence.reserve(bookIDs: ids) : nil
        if intoVault {
            transferringToVault.formUnion(ids)
            publishCatalogScopes()
            catalogVersion += 1
        }
        defer {
            if let cacheReservation { PublicBookCacheFence.release(cacheReservation) }
            if intoVault {
                AppGroupContainer.endVaultTransition(for: ids)
                transferringToVault.subtract(ids)
                publishCatalogScopes()
                catalogVersion += 1
            }
        }
        let changed: [Book]
        if intoVault {
            let books = try await actor.catalogSelections(for: ids).map(\.book)
            let entering = books.filter { !$0.isSecretVault }
            let textIDs = Set(entering.lazy.filter { $0.format == .plainText }.map { $0.id.uuidString })
            let textTransition = textIDs.isEmpty
                ? nil : TextPaginationDiskCache.shared.beginVaultTransition(documentIDs: textIDs)
            var movedTextIDs = Set<String>()
            defer {
                if let textTransition {
                    TextPaginationDiskCache.shared.endVaultTransition(textTransition, movedDocumentIDs: movedTextIDs)
                }
            }
            #if canImport(libarchive)
            let archiveTransition = entering.contains { $0.format == .comicArchive }
                ? ArchiveEntryDiskCache.shared.beginVaultTransition() : nil
            defer {
                if let archiveTransition { ArchiveEntryDiskCache.shared.endVaultTransition(archiveTransition) }
            }
            #endif
            let sync = RemoteProgressSyncService.shared
            ReaderCommandCenter.shared.beginVaultRedaction()
            defer { ReaderCommandCenter.shared.endVaultRedaction() }
            await sync.beginVaultTransition(ids)
            let revocation = await WiFiTransferVaultAccess.revokeDownloads(for: ids)
            var aiEntry: AIVaultTransition.Entry?
            var originRemovalStaged = false
            let enteringCopied = entering.filter { $0.storageMode == .copied }
            var statsWithdrawn = false
            do {
                try authorization.check()
                try Task.checkCancellation()
                try await sync.prepareVaultOriginRemoval(ids)
                originRemovalStaged = true
                try await AppGroupContainer.revokePublications(for: ids)
                try authorization.check()
                try Task.checkCancellation()
                aiEntry = try await AIVaultTransition.prepareVaultEntry(ids)
                try await Task.detached(priority: .utility) {
                    try ConvertedBookStore.removePublicCopies(for: entering)
                    try LibrarySearchSignatureStore.remove(Set(entering.map(\.id)))
                    for id in textIDs { try TextPaginationDiskCache.shared.purge(documentID: id) }
                    #if canImport(libarchive)
                    if archiveTransition != nil { try ArchiveEntryDiskCache.shared.purgeAll() }
                    #endif
                }.value
                try await PDFOCRReflowService.shared.evictThrowing(bookIDs: ids)
                let withdrawnKeys = Set(enteringCopied.map { CloudSyncBookKey.make(contentSHA256: $0.contentSHA256, bookID: $0.id) })
                // Withdraw before commit so vault finishes are never public.
                statsWithdrawn = true
                try await persistVaultFinishedBooks(Set(enteringCopied.map(\.id)), withdrawnBookKeys: withdrawnKeys)
                try authorization.check()
                try Task.checkCancellation()
                changed = try await actor.moveBooksToVault(ids, intoVault: true, authorization: authorization)
            } catch {
                if statsWithdrawn { reconcileReadingStatsWithdrawals(only: Set(enteringCopied.map(\.id))) }
                if let aiEntry { AIVaultTransition.cancelVaultEntry(aiEntry, for: ids) }
                if originRemovalStaged { await sync.cancelVaultOriginRemoval(ids) }
                await WiFiTransferVaultAccess.liftDownloadRevocation(revocation)
                await sync.endVaultTransition(ids)
                throw error
            }
            movedTextIDs = Set(changed.lazy.filter { $0.format == .plainText }.map { $0.id.uuidString })
            let moved = Set(changed.map(\.id))
            let unmoved = ids.subtracting(moved)
            if !unmoved.isEmpty { await sync.cancelVaultOriginRemoval(unmoved) }
            reconcileReadingStatsWithdrawals(only: unmoved)
            if let aiEntry { AIVaultTransition.cancelVaultEntry(aiEntry, for: unmoved) }
            await WiFiTransferVaultAccess.liftDownloadRevocation(revocation)
            await sync.enteringVault(moved)
            await AIVaultTransition.didEnterVault(moved)
            await sync.endVaultTransition(ids)
        } else {
            try Task.checkCancellation()
            changed = try await actor.moveBooksToVault(ids, intoVault: false, authorization: authorization)
            let textIDs = Set(changed.lazy.filter { $0.format == .plainText }.map { $0.id.uuidString })
            if !textIDs.isEmpty { TextPaginationDiskCache.shared.leaveVault(documentIDs: textIDs) }
            await AIVaultTransition.didLeaveVault(Set(changed.map(\.id)))
        }
        await refreshCatalogNow()
        if catalogRefreshFailed {
            for book in changed {
                guard let existing = catalogRowsByID[book.id] else { continue }
                catalogRowsByID[book.id] = LibraryCatalogRow(ReadingSelection(book: book, progress: existing.savedProgress))
            }
            orderedCatalog = orderedCatalog.compactMap { catalogRowsByID[$0.id] }
            orderedRecents = orderedRecents.compactMap { catalogRowsByID[$0.id] }
            publishCatalogScopes()
            catalogVersion += 1
            if !intoVault { reconcileReadingStatsWithdrawals(only: Set(changed.map(\.id))) }
        }
    }

    func fillMissingSeries(scope: LibraryOrganizer.Scope = .library) async throws -> Int {
        guard scope == .library || isVaultUnlocked else { throw LibraryOrganizationError.vaultLocked }
        return try await write { try await $0.fillMissingSeries(scope: scope) }
    }

    func saveFolder(_ folder: BookFolder) async throws {
        try await write { try await $0.saveFolder(folder) }
    }

    func renameFolder(_ id: UUID, name: String) async throws {
        try await write { try await $0.renameFolder(id, name: name) }
    }

    func deleteFolder(_ id: UUID) async throws {
        try await write { try await $0.deleteFolder(id) }
    }

    func saveTag(_ tag: BookTag) async throws {
        try await write { try await $0.saveTag(tag) }
    }

    func renameTag(_ id: UUID, name: String) async throws {
        try await write { try await $0.renameTag(id, name: name) }
    }

    func deleteTag(_ id: UUID) async throws {
        try await write { try await $0.deleteTag(id) }
    }

    func saveCollection(_ collection: BookCollection) async throws {
        try await write { try await $0.saveCollection(collection) }
    }

    func renameCollection(_ id: UUID, name: String) async throws {
        try await write { try await $0.renameCollection(id, name: name) }
    }

    func updateBookMetadata(
        id: UUID, title: String, author: String?, seriesTitle: String?, seriesIndex: Double?,
        scope: LibraryOrganizer.Scope = .library
    ) async throws {
        let authorization = scope == .vaultUnlocked ? currentVaultAuthorization : nil
        guard scope == .library || authorization != nil else { throw LibraryOrganizationError.vaultLocked }
        let writer = try await store()
        let seriesChanged = try await writer.updateBookMetadata(
            id: id, title: title, author: author, seriesTitle: seriesTitle, seriesIndex: seriesIndex,
            authorization: authorization
        )
        if seriesChanged { await reconcileViewerSettingsLayers(using: writer) }
        await refreshCatalogNow(bookID: id)
    }

    func clearLastOpened(_ id: UUID) async throws {
        let writer = try await store()
        try await writer.clearLastOpened(id)
        await refreshCatalogNow(bookID: id)
    }

    func readerHapticsEnabled() -> Bool {
        attachedSettings?.defaultValue.comfort.hapticsEnabled ?? true
    }

    func deleteCollection(_ id: UUID) async throws {
        try await write { try await $0.deleteCollection(id) }
    }

    func moveBooks(_ ids: Set<UUID>, toFolder folderID: UUID?) async throws {
        try await write { try await $0.moveBooks(ids, toFolder: folderID) }
    }

    func setTag(_ tagID: UUID, on ids: Set<UUID>, assigned: Bool) async throws {
        try await write { try await $0.setTag(tagID, on: ids, assigned: assigned) }
    }

    func setCollectionMembership(_ collectionID: UUID, on ids: Set<UUID>, included: Bool) async throws {
        try await write { try await $0.setCollectionMembership(collectionID, on: ids, included: included) }
    }

    func deleteBooks(_ ids: Set<UUID>) async throws -> BookDeletionSummary {
        let cacheReservation = PublicBookCacheFence.reserve(bookIDs: ids)
        defer { PublicBookCacheFence.release(cacheReservation) }
        let actor = try await store()
        let books = try await actor.catalogSelections(for: ids).map(\.book)
        try await persistVaultFinishedBooks(Set(books.lazy.filter(\.isSecretVault).map(\.id)))
        let summary = try await write(refresh: .both) { try await $0.deleteBooks(ids) }
        if summary.deletedCount > 0 {
            let deleted = catalogRefreshFailed
                ? (summary.deletedCount == ids.count ? ids : [])
                : Set(ids.filter { catalogRowsByID[$0] == nil })
            if !deleted.isEmpty {
                SharedWebLinkOriginStore.remove(deleted)
                attachedSettings?.forgetBooks(deleted)
                TextChapterBookRules.shared.forgetBooks(deleted)
                try? await PDFOCRReflowService.shared.evictThrowing(bookIDs: deleted)
                await AIVaultTransition.didDeleteBooks(deleted)
            }
        }
        return summary
    }

    // A crash can persist the withdrawal without committing the vault move.
    private func reconcileReadingStatsWithdrawals(only released: Set<UUID>? = nil) {
        guard let attachedReadingStats, attachedReadingStats.mayHaveVaultWithdrawals else { return }
        if let released, released.isEmpty { return }
        var publicBooks: [UUID: String] = [:]
        var vaultKeys = Set<String>()
        for row in catalogRowsByID.values {
            let book = row.book
            let key = CloudSyncBookKey.make(contentSHA256: book.contentSHA256, bookID: book.id)
            let moving = transferringToVault.contains(book.id) && released?.contains(book.id) != true
            if book.isSecretVault || moving {
                vaultKeys.insert(key)
            } else if released?.contains(book.id) ?? true {
                publicBooks[book.id] = key
            }
        }
        guard !publicBooks.isEmpty else { return }
        attachedReadingStats.reconcileVaultWithdrawals(publicBooks: publicBooks, vaultBookKeys: vaultKeys)
    }

    private func persistVaultFinishedBooks(_ ids: Set<UUID>, withdrawnBookKeys keys: Set<String> = []) async throws {
        guard !ids.isEmpty || !keys.isEmpty else { return }
        guard let attachedReadingStats else { throw LibraryStoreError.unavailable }
        try await attachedReadingStats.classifyVaultFinishedBooks(ids, withdrawnBookKeys: keys)
    }
}
