import Foundation
import ImageIO
import Observation
import ReaderCore
import UniformTypeIdentifiers

extension LibrarySession {
    func ecosystemCandidates() -> [SharedEcosystemSnapshot.Candidate] {
        catalog.map { .init(book: $0.book, progress: $0.progress) }
    }

    var ecosystemRecentBook: Book? {
        SharedEcosystemSnapshot.Candidate.mostRecentPublic(in: ecosystemCandidates())?.book
    }
}

@MainActor
@Observable
final class EcosystemSnapshotPublisher {
    static let shared = EcosystemSnapshotPublisher()

    @ObservationIgnored private weak var watchedLibrary: LibrarySession?
    @ObservationIgnored private var coverTask: Task<Void, Never>?
    @ObservationIgnored private var coverRequest: CoverRequest?
    private var cover: CoverRevisionBox?

    var coverRevision: UInt64? { cover?.value }

    private struct CoverRequest: Equatable {
        let id: UUID
        let path: String
        let revision: UInt64
    }

    func refresh(library: LibrarySession, stats: ReadingStatsStore) {
        guard AppGroupContainer.url != nil, library.canWrite else { return }
        if watchedLibrary !== library {
            watchedLibrary = library
            observeRevocation(in: library, stats: stats)
        }
        guard stats.hasLoadedDocument else { return }
        let candidates = library.ecosystemCandidates()
        let book = SharedEcosystemSnapshot.Candidate.mostRecentPublic(in: candidates)?.book
        let availableCover = book.flatMap { AppGroupContainer.hasThumbnail(for: $0.id) ? $0.id : nil }
        publish(candidates: candidates, stats: stats, coverID: availableCover)
        loadCover(for: book, library: library, stats: stats)
    }

    private func observeRevocation(in library: LibrarySession, stats: ReadingStatsStore) {
        withObservationTracking {
            _ = library.catalogVersion
        } onChange: { [weak self, weak library, weak stats] in
            // The main-actor catalog updates its vault exclusion before notifying this version.
            MainActor.assumeIsolated {
                guard let library, let id = AppGroupContainer.snapshot()?.currentBook?.id else { return }
                if !library.catalog.contains(where: { $0.id == id && !$0.book.isSecretVault }) {
                    AppGroupContainer.revokeSnapshot()
                }
            }
            Task { @MainActor in
                guard let self, let library, let stats, self.watchedLibrary === library else { return }
                self.observeRevocation(in: library, stats: stats)
                self.refresh(library: library, stats: stats)
            }
        }
    }

    private func loadCover(for book: Book?, library: LibrarySession, stats: ReadingStatsStore) {
        guard let book, !book.isSecretVault else {
            coverTask?.cancel()
            cover = nil
            coverRequest = nil
            return
        }
        if cover?.bookID != book.id { cover = CoverStore.observeRevision(for: book.id) }
        guard let revision = cover?.value else { return }
        let request = CoverRequest(id: book.id, path: book.relativePath, revision: revision)
        guard coverRequest != request else { return }
        coverRequest = request
        coverTask?.cancel()
        coverTask = Task { [weak self] in
            guard let store = try? await library.store(),
                  let thumbnail = await CoverStore.loadAsync(for: book, store: store, revision: revision, maxPixels: 160),
                  !Task.isCancelled else { return }
            let jpeg = await Task.detached(priority: .utility) { Self.jpeg(for: thumbnail) }.value
            guard let self, !Task.isCancelled, self.coverRequest == request,
                  library.canWrite, let jpeg,
                  let current = library.ecosystemRecentBook, current.id == book.id, current.relativePath == request.path,
                  CoverStore.revision(for: book.id) == revision else { return }
            guard let changed = try? AppGroupContainer.writeThumbnail(jpeg, for: book.id),
                  AppGroupContainer.hasThumbnail(for: book.id) else { return }
            self.publish(candidates: library.ecosystemCandidates(), stats: stats, coverID: book.id, coverChanged: changed)
        }
    }

    private func publish(
        candidates: [SharedEcosystemSnapshot.Candidate], stats: ReadingStatsStore, coverID: UUID?, coverChanged: Bool = false
    ) {
        let now = Date()
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: candidates, publicActivity: stats.ecosystemActivity(now: now), dailyGoalMinutes: stats.dailyGoalMinutes,
            generatedAt: now, thumbnailBookID: coverID
        )
        AppGroupContainer.publish(snapshot, calendar: ReadingStatsDates.calendar, coverChanged: coverChanged)
    }

    nonisolated private static func jpeg(for thumbnail: CoverStore.Thumbnail) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, thumbnail.image, [kCGImageDestinationLossyCompressionQuality: 0.68] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
