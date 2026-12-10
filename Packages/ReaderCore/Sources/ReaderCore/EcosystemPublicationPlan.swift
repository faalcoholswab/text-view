import Foundation

public struct EcosystemPublicationPlan: Sendable {
    public let writesSnapshot: Bool
    public let revokesOnWriteFailure: Bool

    public init(snapshot: SharedEcosystemSnapshot, previous: SharedEcosystemSnapshot?, calendar: Calendar) {
        writesSnapshot = previous?.hasSameContent(as: snapshot, calendar: calendar) != true
        revokesOnWriteFailure = previous?.currentBook?.id != snapshot.currentBook?.id
    }

    public static func mayPublish(_ snapshot: SharedEcosystemSnapshot, blockedBooks: Set<UUID>) -> Bool {
        snapshot.currentBook.map { !blockedBooks.contains($0.id) } ?? true
    }

    public struct Revocation: Sendable {
        public let removeSnapshot: Bool
        public let thumbnailFileNames: Set<String>

        public init(moving ids: Set<UUID>, published: SharedEcosystemSnapshot?) {
            removeSnapshot = published.map { !EcosystemPublicationPlan.mayPublish($0, blockedBooks: ids) } ?? true
            thumbnailFileNames = Set(ids.map(SharedEcosystemStore.thumbnailFileName(for:)))
        }
    }
}
