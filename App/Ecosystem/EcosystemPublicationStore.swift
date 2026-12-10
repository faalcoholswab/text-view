import Foundation
import ReaderCore
import WidgetKit

extension AppGroupContainer {
    static func prepareSnapshot() { EcosystemPublicationStore.prepareSnapshot() }

    static func snapshot() -> SharedEcosystemSnapshot? { EcosystemPublicationStore.snapshot() }

    static func persistedReadingMinutes() async -> (generatedAt: Date, minutes: Int)? {
        await EcosystemPublicationStore.persistedReadingMinutes()
    }

    static func hasThumbnail(for id: UUID) -> Bool { EcosystemPublicationStore.hasThumbnail(for: id) }

    static func writeThumbnail(_ jpeg: Data, for id: UUID) throws -> Bool {
        EcosystemPublicationStore.writeThumbnail(jpeg, for: id)
    }

    static func publish(_ snapshot: SharedEcosystemSnapshot, calendar: Calendar, coverChanged: Bool = false) {
        EcosystemPublicationStore.publish(snapshot, calendar: calendar, coverChanged: coverChanged)
    }

    static func revokeSnapshot() { EcosystemPublicationStore.revokeSnapshot() }

    static func revokePublications(for ids: Set<UUID>) async throws { try await EcosystemPublicationStore.revokePublications(for: ids) }

    static func endVaultTransition(for ids: Set<UUID>) { EcosystemPublicationStore.endVaultTransition(for: ids) }
}

@MainActor
private enum EcosystemPublicationStore {
    private struct Cover: Sendable {
        let id: UUID
        let jpeg: Data
    }

    private struct DiskView: Sendable {
        let snapshot: SharedEcosystemSnapshot?
        let coverID: UUID?
        var reload = false
    }

    // Submit synchronously on the main actor so older work cannot overtake a revocation.
    private static let publications = DispatchQueue(label: "com.local.textview.ecosystem", qos: .utility)
    private static var diskView: DiskView?
    private static var pendingCover: Cover?
    private static var blockedBooks = Set<UUID>()
    private static var viewEpoch: UInt64 = 0
    private static var startedSnapshotRead = false

    static func prepareSnapshot() {
        guard !startedSnapshotRead else { return }
        startedSnapshotRead = true
        enqueuePublication { readDiskView(in: $0) }
    }

    static func snapshot() -> SharedEcosystemSnapshot? {
        guard let snapshot = diskView?.snapshot,
              EcosystemPublicationPlan.mayPublish(snapshot, blockedBooks: blockedBooks) else { return nil }
        return snapshot
    }

    static func persistedReadingMinutes() async -> (generatedAt: Date, minutes: Int)? {
        guard let url = AppGroupContainer.url else { return nil }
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

    static func writeThumbnail(_ jpeg: Data, for id: UUID) -> Bool {
        guard (1...SharedEcosystemStore.maximumThumbnailBytes).contains(jpeg.count),
              AppGroupContainer.url != nil, !blockedBooks.contains(id) else { return false }
        pendingCover = Cover(id: id, jpeg: jpeg)
        return true
    }

    static func publish(_ snapshot: SharedEcosystemSnapshot, calendar: Calendar, coverChanged: Bool) {
        guard EcosystemPublicationPlan.mayPublish(snapshot, blockedBooks: blockedBooks) else { return }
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

    static func revokePublications(for ids: Set<UUID>) async throws {
        blockedBooks.formUnion(ids)
        if let cover = pendingCover, ids.contains(cover.id) { pendingCover = nil }
        guard !ids.isEmpty, let url = AppGroupContainer.url else { return }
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
        guard let url = AppGroupContainer.url else { return }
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
                guard let uncovered = withoutCover(snapshot) else { return readDiskView(in: container) }
                snapshot = uncovered
            }
        }
        let plan = EcosystemPublicationPlan(snapshot: snapshot, previous: previous, calendar: calendar)
        if plan.writesSnapshot {
            do {
                try SharedEcosystemStore.encode(snapshot).write(
                    to: container.appendingPathComponent(SharedEcosystemStore.snapshotFileName),
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                )
            } catch {
                if plan.revokesOnWriteFailure {
                    return DiskView(snapshot: nil, coverID: nil, reload: revokeOnDisk(in: container))
                }
                return readDiskView(in: container)
            }
        }
        pruneThumbnails(keeping: snapshot.currentBook?.coverThumbnailFileName, in: container)
        let coverID = snapshot.currentBook.flatMap { hasThumbnailOnDisk(for: $0.id, in: container) ? $0.id : nil }
        return DiskView(snapshot: plan.writesSnapshot ? snapshot : previous, coverID: coverID, reload: plan.writesSnapshot || changedCover)
    }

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
        let plan = EcosystemPublicationPlan.Revocation(moving: ids, published: snapshot)
        var removed = false
        if plan.removeSnapshot {
            removed = try removeIfPresent(snapshotFile)
        }
        let directory = thumbnailDirectory(in: container)
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isDirectory == true && values.isSymbolicLink == false {
                for name in plan.thumbnailFileNames {
                    let file = directory.appendingPathComponent(name)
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
}
