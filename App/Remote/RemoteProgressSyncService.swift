import ArchiveKit
import Foundation
import OSLog
import ReaderCore
import RemoteKit

actor RemoteProgressSyncService {
    static let shared = RemoteProgressSyncService()
    @TaskLocal static var applyingRemoteProgress = false

    private static let logger = Logger(subsystem: "com.local.textview", category: "remote-progress")
    private let origins = RemoteOriginStore.shared
    private var pulls: [UUID: Task<Void, Never>] = [:]
    private var pushes: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    private var revisions: [UUID: UUID] = [:]
    private var transitioningToVault: Set<UUID> = []
    private var dispatchedWrites: [UUID: Task<Void, Error>] = [:]
    private var clients: [RemoteServer: CachedClient] = [:]

    private struct CachedClient {
        let credential: RemoteCredential?
        let library: any RemoteLibrary
    }

    /// The writer calls this only after a local change commits.
    nonisolated static func didSave(_ progress: ReadingProgress, isSecretVault: Bool, store: LibraryStoreActor) {
        guard !isSecretVault, !applyingRemoteProgress else { return }
        Task(priority: .utility) { await Self.shared.enqueue(progress, store: store) }
    }

    nonisolated static func didRemove(_ ids: Set<UUID>) {
        Task(priority: .utility) {
            await Self.shared.cancelSync(ids)
            await Self.shared.removeOrigins(ids)
        }
    }

    private func cancelSync(_ ids: Set<UUID>) {
        for id in ids {
            pulls[id]?.cancel()
            pushes[id]?.task.cancel()
            pushes[id] = nil
            revisions[id] = nil
        }
    }

    /// Gate new work before cancelling. A request already committed to transport gets a bounded
    /// chance to settle before the book moves; an unresponsive server must not stall the vault move
    /// with the books already hidden. Such a request carries only the pre-move public position.
    func beginVaultTransition(_ ids: Set<UUID>) async {
        transitioningToVault.formUnion(ids)
        let dispatched = ids.compactMap { self.dispatchedWrites[$0] }
        cancelSync(ids)
        guard !dispatched.isEmpty else { return }
        let deadline = ContinuousClock.now + .seconds(5)
        for task in dispatched {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                task.cancel()
                continue
            }
            let (signal, continuation) = AsyncStream<Void>.makeStream()
            let watcher = Task(priority: .utility) {
                _ = await task.result
                continuation.finish()
            }
            let timeout = Task.detached(priority: .utility) {
                try? await ContinuousClock().sleep(until: deadline)
                task.cancel()
                continuation.finish()
            }
            var iterator = signal.makeAsyncIterator()
            _ = await iterator.next()
            task.cancel()
            watcher.cancel()
            timeout.cancel()
        }
    }

    func endVaultTransition(_ ids: Set<UUID>) {
        transitioningToVault.subtract(ids)
    }

    /// Persists durable remote-origin removal intent before the vault move commits.
    func prepareVaultOriginRemoval(_ ids: Set<UUID>) async throws {
        try await origins.stageVaultRemovals(ids)
    }

    /// Reverts staged origin removal if the vault move rolled back before committing.
    func cancelVaultOriginRemoval(_ ids: Set<UUID>) async {
        try? await origins.unstageVaultRemovals(ids)
    }

    /// After a vault move commits. Vault books never sync again, so their links and pending pushes go.
    func enteringVault(_ ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        do {
            try await origins.stageVaultRemovals(ids)
            try await origins.completeVaultRemovals(remove: ids, unstage: [])
        } catch {
            Self.logger.error("Vault remote origin cleanup could not finish immediately; pending removal journal retained.")
        }
    }

    /// Retries pushes left pending by an earlier failure or app exit, including for books not reopened.
    func drainPendingPushes(store: LibraryStoreActor) async {
        if let pendingRemovals = try? await origins.pendingVaultRemovalIDs(), !pendingRemovals.isEmpty {
            var toRemove: Set<UUID> = []
            var toUnstage: Set<UUID> = []
            for id in pendingRemovals where !transitioningToVault.contains(id) {
                do {
                    if try await store.remoteSyncSelection(id) == nil {
                        toRemove.insert(id)
                    } else {
                        // A pre-commit crash left the book public; drop stale removal intent without unlinking it.
                        toUnstage.insert(id)
                    }
                } catch {
                    continue
                }
            }
            if !toRemove.isEmpty || !toUnstage.isEmpty {
                try? await origins.completeVaultRemovals(remove: toRemove, unstage: toUnstage)
            }
        }
        do {
            for id in try await origins.pendingIDs() { schedule(id, store: store) }
        } catch {
            Self.logger.notice("Pending remote reading progress could not be listed.")
        }
    }

    func didImport(_ book: Book, item: RemoteItem.ID, server: RemoteServer, library: any RemoteLibrary,
                   store: LibraryStoreActor) async {
        guard !transitioningToVault.contains(book.id), !book.isSecretVault,
              server.kind == .komga || server.kind == .kavita, item.serverID == server.id else { return }
        do {
            guard try await store.remoteSyncSelection(book.id) != nil,
                  !transitioningToVault.contains(book.id),
                  try await origins.record(.init(item: item, server: server), for: book.id) else { return }
            await boundedPull(book.id, store: store, session: (server, library))
        } catch {
            Self.logger.error("Remote import origin could not be saved.")
        }
    }

    func pullOnOpen(_ id: UUID, store: LibraryStoreActor) async {
        await boundedPull(id, store: store, session: nil)
    }

    private typealias Session = (server: RemoteServer, library: any RemoteLibrary)

    /// Opening a local file must not wait for an unavailable NAS. Cancel the pull at the deadline,
    /// including its eventual store write if the library is still unwinding an authentication request.
    private func boundedPull(_ id: UUID, store: LibraryStoreActor, session: Session?) async {
        guard !transitioningToVault.contains(id), pulls[id] == nil, !Task.isCancelled else { return }
        let observedAt = Date()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let (signal, completion) = AsyncStream<Void>.makeStream()
        let worker = Task(priority: .utility) {
            defer { completion.finish() }
            do {
                try await self.pull(id, store: store, session: session, observedAt: observedAt, deadline: deadline)
            } catch is CancellationError {
            } catch {
                Self.logger.notice("Remote reading progress pull failed; will retry on open.")
            }
        }
        pulls[id] = worker
        // Detached so the deadline still fires while this actor is busy.
        let timeout = Task.detached(priority: .utility) {
            do {
                try await ContinuousClock().sleep(until: deadline)
                worker.cancel()
                Self.logger.notice("Remote reading progress pull timed out; will retry on open.")
                completion.finish()
            } catch is CancellationError {
            } catch {
                completion.finish()
            }
        }
        var iterator = signal.makeAsyncIterator()
        _ = await iterator.next()
        worker.cancel()
        timeout.cancel()
        pulls[id] = nil
    }

    private func pull(_ id: UUID, store: LibraryStoreActor, session: Session?, observedAt: Date,
                      deadline: ContinuousClock.Instant) async throws {
        guard let origin = try await origins.origin(for: id),
              let selection = try await store.remoteSyncSelection(id) else { return }
        try checkSyncAllowed(id)
        guard ContinuousClock.now < deadline else { return }
        if origin.pendingAt != nil { schedule(id, store: store) }
        let resolved: Session
        if let session { resolved = session } else { resolved = try await resolve(origin) }
        guard origin.matches(resolved.server) else { return }
        let (state, _) = try await remoteState(origin, id: id, using: resolved, store: store)
        try checkSyncAllowed(id)
        guard let remote = state.position, state.supportsPageUpdates || remote.completed,
              ContinuousClock.now < deadline else { return }
        let book = selection.book
        let chapterCount: Int?
        if book.format.usesChapterLocation {
            let chapterWork = Task.detached(priority: .utility) { try await Self.chapterCount(for: book) }
            chapterCount = try await withTaskCancellationHandler {
                try await chapterWork.value
            } onCancel: {
                chapterWork.cancel()
            }
        } else {
            chapterCount = nil
        }
        guard let latest = try await origins.origin(for: id), latest.item == origin.item else { return }
        try checkSyncAllowed(id)
        try await store.seedRemoteProgress(state, expected: book, chapterCount: chapterCount,
                                           observedAt: observedAt, deadline: deadline,
                                           lastPushed: latest.lastPushed)
    }

    private func enqueue(_ progress: ReadingProgress, store: LibraryStoreActor) async {
        let id = progress.bookID
        guard !transitioningToVault.contains(id) else { return }
        do {
            guard try await origins.origin(for: id) != nil,
                  let selection = try await store.remoteSyncSelection(id),
                  selection.progress?.updatedAt == progress.updatedAt,
                  !transitioningToVault.contains(id),
                  try await origins.markPending(progress.updatedAt, for: id) else { return }
            schedule(id, store: store, changed: true)
        } catch {
            Self.logger.notice("Remote reading progress could not be queued.")
        }
    }

    private func schedule(_ id: UUID, store: LibraryStoreActor, changed: Bool = false) {
        guard !transitioningToVault.contains(id) else { return }
        if changed || revisions[id] == nil { revisions[id] = UUID() }
        guard pushes[id] == nil else { return }
        let token = UUID()
        pushes[id] = (token, Task(priority: .utility) { await self.drain(id, token: token, store: store) })
    }

    private func drain(_ id: UUID, token: UUID, store: LibraryStoreActor) async {
        defer {
            // A cancelled drain must not unregister a newer one scheduled after cancelSync.
            if pushes[id]?.token == token {
                pushes[id] = nil
                revisions[id] = nil
            }
        }
        var retriedRevision: UUID?
        while !Task.isCancelled, let revision = revisions[id] {
            do {
                try await Task.sleep(for: .seconds(2))
                guard revisions[id] == revision else { continue }
                try await pushPending(id, store: store)
                if revisions[id] == revision { return }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.notice("Remote reading progress push failed; the pending update was retained.")
                guard revisions[id] == revision else { continue }
                if retriedRevision == revision { return }
                retriedRevision = revision
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
    }

    private func pushPending(_ id: UUID, store: LibraryStoreActor) async throws {
        try checkSyncAllowed(id)
        guard let origin = try await origins.origin(for: id), let queued = origin.pendingAt else { return }
        guard let selection = try await store.remoteSyncSelection(id), selection.progress?.updatedAt == queued else {
            try await origins.clearPending(queued, for: id)
            return
        }
        let session = try await resolve(origin)
        let (state, context) = try await remoteState(origin, id: id, using: session, store: store)
        // Refresh from the writer immediately before sending; don't send stale debounce snapshots.
        guard let current = try await store.remoteSyncSelection(id), let local = current.progress,
              local.updatedAt == queued else {
            try await origins.clearPending(queued, for: id)
            return
        }
        try checkSyncAllowed(id)
        if let position = RemoteProgressMapping.push(local, book: current.book, against: state,
                                                     lastPushed: origin.lastPushed) {
            if let write = progressWrite(position, state: state, context: context, item: origin.item, session: session) {
                // Neither Kavita nor Komga supports a conditional progress write. Re-read the server
                // right before writing and drop the write if anything moved since the decision read;
                // the retained pending update is decided again on retry. A write from another client
                // landing between this read and the write (well under a second) can still be
                // overwritten; that remaining race is accepted.
                let (latest, _) = try await remoteState(origin, id: id, using: session, store: store)
                guard RemoteProgressMapping.isUnchanged(since: state, now: latest) else {
                    throw RemoteProgressRace.serverChanged
                }
                try checkSyncAllowed(id)
                try await dispatchWrite(id, send: write.send)
                try checkSyncAllowed(id)
                var echo: RemoteProgressEcho?
                do {
                    let (readBack, _) = try await remoteState(origin, id: id, using: session, store: store)
                    if let payload = write.komgaPayload {
                        echo = RemoteProgressEcho.acknowledge(komga: payload, before: state, after: readBack)
                    } else {
                        echo = RemoteProgressEcho.acknowledge(position, before: state, after: readBack)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    Self.logger.notice("Remote progress was saved but its server version could not be confirmed.")
                }
                try checkSyncAllowed(id)
                try await origins.setLastPushed(echo, for: id, item: origin.item)
            }
        }
        try await origins.clearPending(queued, for: id)
    }

    private func progressWrite(_ position: RemoteProgressState.Position, state: RemoteProgressState,
                               context: KavitaClient.ProgressContext?, item: RemoteItem.ID, session: Session)
        -> (send: @Sendable () async throws -> Void, komgaPayload: KomgaClient.ReadProgress?)? {
        if let komga = session.library as? KomgaClient, let payload = RemoteProgressMapping.komgaPayload(position) {
            return ({ try await komga.updateReadProgress(payload, for: item, on: session.server) }, payload)
        }
        if let kavita = session.library as? KavitaClient, let context,
           let page = RemoteProgressMapping.kavitaPage(position, pageCount: state.pageCount) {
            return ({ try await kavita.updateReadProgress(page: page, for: item, on: session.server, context: context) }, nil)
        }
        return nil
    }

    private func dispatchWrite(_ id: UUID, send: @escaping @Sendable () async throws -> Void) async throws {
        try checkSyncAllowed(id)
        guard dispatchedWrites[id] == nil else { throw CancellationError() }
        let write = Task(priority: .utility) { try await send() }
        dispatchedWrites[id] = write
        defer { dispatchedWrites[id] = nil }
        try await write.value
    }

    private func checkSyncAllowed(_ id: UUID) throws {
        try Task.checkCancellation()
        guard !transitioningToVault.contains(id) else { throw CancellationError() }
    }

    private func remoteState(_ origin: RemoteOriginStore.Origin, id: UUID, using session: Session,
                             store: LibraryStoreActor) async throws -> (RemoteProgressState, KavitaClient.ProgressContext?) {
        guard try await store.remoteSyncSelection(id) != nil,
              let latestOrigin = try await origins.origin(for: id), latestOrigin.item == origin.item,
              latestOrigin.matches(session.server) else {
            throw CancellationError()
        }
        try checkSyncAllowed(id)
        if let komga = session.library as? KomgaClient {
            return (try await komga.readProgressState(for: origin.item, on: session.server), nil)
        }
        if let kavita = session.library as? KavitaClient {
            let context: KavitaClient.ProgressContext
            if let cached = latestOrigin.kavita {
                context = cached
            } else {
                context = try await kavita.progressContext(for: origin.item, on: session.server)
                try checkSyncAllowed(id)
                try await origins.setContext(context, for: id, item: origin.item)
            }
            guard try await store.remoteSyncSelection(id) != nil else { throw CancellationError() }
            try checkSyncAllowed(id)
            return (try await kavita.readProgressState(for: origin.item, on: session.server, context: context), context)
        }
        throw RemoteLibraryError.unsupportedBackend(origin.kind)
    }

    /// Reuses one client per server and credential, so Kavita keeps its bearer between syncs.
    /// An edited server or credential yields a different key or credential and replaces the entry.
    private func resolve(_ origin: RemoteOriginStore.Origin) async throws -> Session {
        let (server, credential) = try await Task.detached(priority: .utility) {
            try RemoteServerStore.progressServer(for: origin)
        }.value
        try Task.checkCancellation()
        if let cached = clients[server], cached.credential == credential { return (server, cached.library) }
        let library = RemoteLibraryFactory.make(for: server, credential: credential,
                                                transport: URLSessionRemoteTransport.shared)
        clients = clients.filter { $0.key.id != server.id }
        if clients.count >= 8, let oldest = clients.keys.first { clients[oldest] = nil }
        clients[server] = CachedClient(credential: credential, library: library)
        return (server, library)
    }

    /// The server position moved between the push decision and the write; the pending update is
    /// kept and the drain's retry decides again against the new position.
    private enum RemoteProgressRace: Error { case serverChanged }

    private func removeOrigins(_ ids: Set<UUID>) async {
        do { try await origins.remove(ids) }
        catch { Self.logger.notice("A stale remote origin could not be removed.") }
    }

    private nonisolated static func chapterCount(for book: Book) async throws -> Int? {
        try Task.checkCancellation()
        guard !book.isSecretVault else { return nil }
        switch book.format {
        case .html: return 1
        case .epub: return try EPUBParser.open(fileURL: BookFileAccess.managedURL(for: book)).chapters.count
        case .markdown, .fb2, .docx, .mobi:
            let file = try BookFileAccess.managedURL(for: book)
            return try await ConvertedBookStore.open(for: file, size: book.fileSizeBytes, book: book).chapters.count
        case .plainText, .pdf, .comicArchive: return nil
        }
    }
}
