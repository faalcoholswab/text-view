import Foundation
import ReaderCore
import UIKit
import WidgetKit

@MainActor
enum AppGroupContainer {
    nonisolated static let url = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: SharedEcosystemStore.appGroupIdentifier
    )

    private struct Cover: Sendable {
        let id: UUID
        let jpeg: Data
    }

    private struct DiskView: Sendable {
        let snapshot: SharedEcosystemSnapshot?
        let coverID: UUID?
        var reload = false
    }

    // Submit synchronously on the main actor so a revocation cannot be overtaken by an older request.
    private static let publications = DispatchQueue(label: "com.local.textview.ecosystem", qos: .utility)
    private static var diskView: DiskView?
    private static var pendingCover: Cover?
    private static var blockedBooks = Set<UUID>()
    private static var viewEpoch: UInt64 = 0
    private static var startedSnapshotRead = false
    private static let inbox = InboxStorage()

    static func prepareSnapshot() {
        guard !startedSnapshotRead else { return }
        startedSnapshotRead = true
        enqueuePublication { readDiskView(in: $0) }
    }

    static func snapshot() -> SharedEcosystemSnapshot? {
        guard let snapshot = diskView?.snapshot,
              snapshot.currentBook.map({ !blockedBooks.contains($0.id) }) ?? true else { return nil }
        return snapshot
    }

    /// The persisted public reading total, read after every queued publication and revocation.
    /// No book identity is returned, so this cannot expose a book that is entering the vault.
    static func persistedReadingMinutes() async -> (generatedAt: Date, minutes: Int)? {
        guard let url else { return nil }
        viewEpoch &+= 1
        let epoch = viewEpoch
        let view = await withCheckedContinuation { (continuation: CheckedContinuation<DiskView, Never>) in
            publications.async {
                let view = readDiskView(in: url)
                DispatchQueue.main.async {
                    applyDiskView(view, epoch: epoch)
                    continuation.resume(returning: view)
                }
            }
        }
        return view.snapshot.map { ($0.generatedAt, $0.todayReadingMinutes) }
    }

    static func hasThumbnail(for id: UUID) -> Bool {
        !blockedBooks.contains(id) && (pendingCover?.id == id || diskView?.coverID == id)
    }

    // The caller builds the matching snapshot immediately after staging the JPEG. Publish both in
    // the same disk job so the widget never observes a thumbnail written by a separate stale job.
    static func writeThumbnail(_ jpeg: Data, for id: UUID) throws -> Bool {
        guard (1...SharedEcosystemStore.maximumThumbnailBytes).contains(jpeg.count),
              url != nil, !blockedBooks.contains(id) else { return false }
        pendingCover = Cover(id: id, jpeg: jpeg)
        return true
    }

    static func publish(_ snapshot: SharedEcosystemSnapshot, calendar: Calendar, coverChanged: Bool = false) {
        guard snapshot.currentBook.map({ !blockedBooks.contains($0.id) }) ?? true else { return }
        let cover = pendingCover.flatMap { cover in
            snapshot.currentBook?.id == cover.id && snapshot.currentBook?.coverThumbnailFileName != nil ? cover : nil
        }
        if cover != nil { pendingCover = nil }
        enqueuePublication { container in
            publishOnDisk(snapshot, calendar: calendar, cover: cover, coverChanged: coverChanged && cover == nil, in: container)
        }
    }

    static func revokeSnapshot() {
        diskView = nil
        pendingCover = nil
        enqueuePublication { container in
            DiskView(snapshot: nil, coverID: nil, reload: revokeOnDisk(in: container))
        }
    }

    /// Remove any previously public art and metadata before the writer commits a vault move.
    static func revokePublications(for ids: Set<UUID>) async throws {
        blockedBooks.formUnion(ids)
        if let cover = pendingCover, ids.contains(cover.id) { pendingCover = nil }
        guard !ids.isEmpty, let url else { return }
        viewEpoch &+= 1
        let epoch = viewEpoch
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            publications.async {
                let removed: Bool
                do {
                    removed = try revokeBooksOnDisk(ids, in: url)
                } catch {
                    continuation.resume(throwing: LibraryOrganizationError.vaultTransferPending)
                    return
                }
                var view = readDiskView(in: url)
                view.reload = removed
                DispatchQueue.main.async { [view] in
                    applyDiskView(view, epoch: epoch)
                    continuation.resume()
                }
            }
        }
    }

    static func endVaultTransition(for ids: Set<UUID>) { blockedBooks.subtract(ids) }

    private static func enqueuePublication(_ operation: @escaping @Sendable (URL) -> DiskView) {
        guard let url else { return }
        viewEpoch &+= 1
        let epoch = viewEpoch
        publications.async {
            let view = operation(url)
            DispatchQueue.main.async { applyDiskView(view, epoch: epoch) }
        }
    }

    private static func applyDiskView(_ view: DiskView, epoch: UInt64) {
        if epoch == viewEpoch { diskView = view }
        if view.reload { WidgetCenter.shared.reloadAllTimelines() }
    }

    private nonisolated static func readDiskView(in container: URL) -> DiskView {
        let snapshot = SharedEcosystemStore.readSnapshot(in: container)
        let coverID = (snapshot?.currentBook).flatMap { hasThumbnailOnDisk(for: $0.id, in: container) ? $0.id : nil }
        return DiskView(snapshot: snapshot, coverID: coverID)
    }

    private nonisolated static func thumbnailDirectory(in container: URL) -> URL {
        container.appendingPathComponent(SharedEcosystemStore.thumbnailDirectoryName, isDirectory: true)
    }

    private nonisolated static func hasThumbnailOnDisk(for id: UUID, in container: URL) -> Bool {
        let directory = thumbnailDirectory(in: container)
        guard SharedInboxFormat.isRealDirectory(directory),
              let size = SharedInboxFormat.regularFileSize(at: directory.appendingPathComponent(
                SharedEcosystemStore.thumbnailFileName(for: id)
              )) else { return false }
        return (1...SharedEcosystemStore.maximumThumbnailBytes).contains(size)
    }

    private nonisolated static func writeThumbnailOnDisk(_ cover: Cover, in container: URL) throws -> Bool {
        let directory = thumbnailDirectory(in: container)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard SharedInboxFormat.isRealDirectory(directory) else { return false }
        let file = directory.appendingPathComponent(SharedEcosystemStore.thumbnailFileName(for: cover.id))
        if SharedEcosystemStore.readRegularFile(file, maximumBytes: SharedEcosystemStore.maximumThumbnailBytes) == cover.jpeg {
            return false
        }
        try cover.jpeg.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return true
    }

    private nonisolated static func publishOnDisk(
        _ snapshot: SharedEcosystemSnapshot, calendar: Calendar, cover: Cover?, coverChanged: Bool, in container: URL
    ) -> DiskView {
        let previous = SharedEcosystemStore.readSnapshot(in: container)
        var snapshot = snapshot
        var changedCover = coverChanged
        if let cover {
            let changed = try? writeThumbnailOnDisk(cover, in: container)
            if hasThumbnailOnDisk(for: cover.id, in: container) {
                changedCover = changed ?? false
            } else {
                // A failed cover only drops the cover; reading time and progress still publish.
                guard let uncovered = withoutCover(snapshot) else { return readDiskView(in: container) }
                snapshot = uncovered
            }
        }
        let snapshotChanged = previous?.hasSameContent(as: snapshot, calendar: calendar) != true
        if snapshotChanged {
            do {
                try SharedEcosystemStore.encode(snapshot).write(
                    to: container.appendingPathComponent(SharedEcosystemStore.snapshotFileName),
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                )
            } catch {
                // A failed replacement must not leave the former book available after revocation.
                if previous?.currentBook?.id != snapshot.currentBook?.id {
                    return DiskView(snapshot: nil, coverID: nil, reload: revokeOnDisk(in: container))
                }
                return readDiskView(in: container)
            }
        }
        pruneThumbnails(keeping: snapshot.currentBook?.coverThumbnailFileName, in: container)
        let coverID = snapshot.currentBook.flatMap { hasThumbnailOnDisk(for: $0.id, in: container) ? $0.id : nil }
        return DiskView(snapshot: snapshotChanged ? snapshot : previous, coverID: coverID, reload: snapshotChanged || changedCover)
    }

    /// ReaderCore exposes no initializer for `CurrentBook`, so drop the reference through its Codable form.
    private nonisolated static func withoutCover(_ snapshot: SharedEcosystemSnapshot) -> SharedEcosystemSnapshot? {
        guard let data = try? SharedEcosystemStore.encode(snapshot),
              var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var book = json["currentBook"] as? [String: Any] else { return nil }
        book.removeValue(forKey: "coverThumbnailFileName")
        json["currentBook"] = book
        guard let stripped = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? SharedEcosystemStore.decode(stripped)
    }

    private nonisolated static func revokeOnDisk(in container: URL) -> Bool {
        let file = container.appendingPathComponent(SharedEcosystemStore.snapshotFileName)
        let removed = (try? FileManager.default.removeItem(at: file)) != nil
        pruneThumbnails(keeping: nil, in: container)
        return removed
    }

    private nonisolated static func revokeBooksOnDisk(_ ids: Set<UUID>, in container: URL) throws -> Bool {
        let snapshotFile = container.appendingPathComponent(SharedEcosystemStore.snapshotFileName)
        let snapshot = SharedEcosystemStore.readSnapshot(in: container)
        var removed = false
        // Unreadable metadata cannot prove the published book is public.
        if snapshot == nil || ((snapshot?.currentBook).map { ids.contains($0.id) } ?? false) {
            removed = try removeIfPresent(snapshotFile)
        }
        let directory = thumbnailDirectory(in: container)
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isDirectory == true && values.isSymbolicLink == false {
                for id in ids {
                    let file = directory.appendingPathComponent(SharedEcosystemStore.thumbnailFileName(for: id))
                    if try removeIfPresent(file) { removed = true }
                }
            }
        } catch let error as NSError where LibraryPaths.isMissing(error) {}
        return removed
    }

    private nonisolated static func removeIfPresent(_ file: URL) throws -> Bool {
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return false
        }
    }

    private nonisolated static func pruneThumbnails(keeping fileName: String?, in container: URL) {
        let directory = thumbnailDirectory(in: container)
        guard SharedInboxFormat.isRealDirectory(directory),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.lastPathComponent != fileName {
            try? FileManager.default.removeItem(at: file)
        }
    }

    struct Delivery: Sendable {
        let manifest: SharedInboxManifest
        let file: URL
        fileprivate let slot: URL
    }

    struct InboxScan: Sendable {
        var staged: [(delivery: Delivery, file: DeliveredFile)] = []
        var paused = Set<UUID>()
    }

    static func scanInbox(excluding inFlight: Set<UUID>, attempted: Set<UUID>, includePaused: Bool) async -> InboxScan {
        await inbox.scan(excluding: inFlight, attempted: attempted, includePaused: includePaused)
    }

    static func discardStagedInboxFiles(_ scan: InboxScan) async { await inbox.discardStaged(scan) }

    static func discardPausedInboxDeliveries(excluding inFlight: Set<UUID>) async -> (success: Bool, paused: Set<UUID>) {
        await inbox.discardPaused(excluding: inFlight)
    }

    static func finishInboxDelivery(
        _ delivery: Delivery, file: DeliveredFile, error: Error?
    ) async -> (message: String?, paused: Set<UUID>) {
        await inbox.finish(delivery, file: file, remove: error == nil || isPermanentRejection(error))
    }

    private actor InboxStorage {
        private var unpersistedRetryCounts: [UUID: UInt8] = [:]

        func scan(excluding inFlight: Set<UUID>, attempted: Set<UUID>, includePaused: Bool) -> InboxScan {
            var result = InboxScan()
            for delivery in slots() {
                guard !Task.isCancelled else { break }
                let id = delivery.manifest.id
                let automatic = retryBudget(for: delivery).canRetryAutomatically
                if !automatic { result.paused.insert(id) }
                guard !inFlight.contains(id) else { continue }
                guard automatic ? !attempted.contains(id) : includePaused else { continue }
                let file = delivery.file
                guard SharedInboxFormat.isRealDirectory(file.deletingLastPathComponent()),
                      let size = SharedInboxFormat.regularFileSize(at: file),
                      (1...SharedInboxFormat.maximumFileBytes).contains(size),
                      let staged = FileImportService.stageDeliveries([file], origin: .openURL).first else { continue }
                result.staged.append((delivery, staged))
            }
            return result
        }

        func discardStaged(_ scan: InboxScan) {
            for delivery in scan.staged { FileImportService.discardDelivery(delivery.file) }
        }

        func discardPaused(excluding inFlight: Set<UUID>) -> (Bool, Set<UUID>) {
            var success = true
            for delivery in slots() where !inFlight.contains(delivery.manifest.id) {
                let id = delivery.manifest.id
                guard manifest(in: delivery.slot)?.id == id, !retryBudget(for: delivery).canRetryAutomatically else { continue }
                do {
                    try FileManager.default.removeItem(at: delivery.slot)
                    unpersistedRetryCounts[id] = nil
                } catch {
                    success = false
                }
            }
            return (success, pausedIDs())
        }

        func finish(_ delivery: Delivery, file: DeliveredFile, remove: Bool) -> (String?, Set<UUID>) {
            FileImportService.discardDelivery(file)
            let id = delivery.manifest.id
            guard manifest(in: delivery.slot)?.id == id else { return (nil, pausedIDs()) }
            if remove {
                try? FileManager.default.removeItem(at: delivery.slot)
                unpersistedRetryCounts[id] = nil
                return (nil, pausedIDs())
            }
            var budget = retryBudget(for: delivery)
            budget.recordRetryableFailure()
            do {
                try Data([budget.failures]).write(to: retryFile(in: delivery.slot), options: .atomic)
                unpersistedRetryCounts[id] = nil
            } catch {
                unpersistedRetryCounts[id] = budget.failures
            }
            let message = budget.canRetryAutomatically
                ? String(localized: "공유 파일은 보관했어요. 다음에 앱을 열면 다시 시도해요.")
                : String(localized: "공유 파일은 보관했어요. ‘파일 가져오기’에서 다시 시도하거나 삭제할 수 있어요.")
            return (message, pausedIDs())
        }

        private func slots() -> [Delivery] {
            guard let inbox = AppGroupContainer.url?.appendingPathComponent(SharedInboxFormat.directoryName, isDirectory: true),
                  SharedInboxFormat.isRealDirectory(inbox) else { return [] }
            return (0..<SharedInboxFormat.maximumItems).compactMap { index in
                let slot = SharedInboxFormat.slot(index, in: inbox)
                guard let item = manifest(in: slot) else { return nil }
                let file = SharedInboxFormat.payload(for: item, in: slot)
                return Delivery(manifest: item, file: file, slot: slot)
            }.sorted { $0.manifest.stagedAt < $1.manifest.stagedAt }
        }

        private func pausedIDs() -> Set<UUID> {
            Set(slots().lazy.filter { !self.retryBudget(for: $0).canRetryAutomatically }.map(\.manifest.id))
        }

        private func retryBudget(for delivery: Delivery) -> SharedInboxRetryBudget {
            let persisted = SharedEcosystemStore.readRegularFile(retryFile(in: delivery.slot), maximumBytes: 1)?.first ?? 0
            return SharedInboxRetryBudget(failures: max(persisted, unpersistedRetryCounts[delivery.manifest.id] ?? 0))
        }

        private func retryFile(in slot: URL) -> URL { slot.appendingPathComponent("retry-count") }

        private func manifest(in slot: URL) -> SharedInboxManifest? {
            guard SharedInboxFormat.isRealDirectory(slot), let data = SharedEcosystemStore.readRegularFile(
                slot.appendingPathComponent(SharedInboxFormat.manifestFileName), maximumBytes: SharedInboxFormat.maximumManifestBytes
            ) else { return nil }
            return try? SharedInboxFormat.decode(data)
        }
    }

    private static func isPermanentRejection(_ error: Error?) -> Bool {
        guard let error = error as? FileImportError else { return false }
        switch error {
        case .unsupported, .unknownType, .folderUnsupported, .emptyFile, .unsupportedArchive, .comicWithoutImages,
             .comicImagesUnreadable, .damagedArchive, .archiveLimitExceeded, .encryptedArchive, .comicPageTooLarge,
             .damagedPDF, .passwordProtectedPDF, .emptyPDF, .damagedEPUB, .drmProtectedEPUB, .epubLimitExceeded,
             .htmlTooLarge, .damagedDocument, .drmProtectedDocument, .markdownTooLarge, .documentLimitExceeded,
             .unsupportedDocument, .formatMismatch:
            return true
        default:
            return false
        }
    }
}
