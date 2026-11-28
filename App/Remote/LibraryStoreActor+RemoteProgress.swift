import Foundation
import ReaderCore
import RemoteKit

extension LibraryStoreActor {
    func remoteSyncSelection(_ id: UUID) throws -> ReadingSelection? {
        let selection = try readingSelection(id)
        return selection.book.isSecretVault ? nil : selection
    }

    /// Recheck within the writer without suspension between comparing and setting progress.
    func seedRemoteProgress(_ state: RemoteProgressState, expected: Book, chapterCount: Int?,
                            observedAt: Date, deadline: ContinuousClock.Instant,
                            lastPushed: RemoteProgressEcho? = nil) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline, let current = try remoteSyncSelection(expected.id),
              current.book.relativePath == expected.relativePath,
              current.book.contentSHA256 == expected.contentSHA256,
              let seed = RemoteProgressMapping.seed(state, book: current.book, local: current.progress,
                                                    chapterCount: chapterCount, observedAt: observedAt,
                                                    lastPushed: lastPushed) else { return }
        try RemoteProgressSyncService.$applyingRemoteProgress.withValue(true) {
            guard ContinuousClock.now < deadline else { return }
            _ = try updateProgress(seed)
        }
    }
}
