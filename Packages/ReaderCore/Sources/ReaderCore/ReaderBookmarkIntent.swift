import Foundation

/// A bookmark control commits to the action it offered, even if it runs after a menu closes.
public enum ReaderBookmarkIntent: Equatable, Sendable {
    case add(position: UInt64)
    case remove(bookmarkID: UUID)

    /// Positions use the book's canonical bookmark offset. Bookmarks are scoped to that book.
    public init(position: UInt64, bookmarks: [Bookmark]) {
        if let bookmark = bookmarks.first(where: { $0.byteOffset == position }) {
            self = .remove(bookmarkID: bookmark.id)
        } else {
            self = .add(position: position)
        }
    }

    public var isRemoval: Bool {
        if case .remove = self { return true }
        return false
    }

    /// An add can only use the same rendered position; a remove names a specific record.
    public func revalidated(currentPosition: UInt64?, bookmarks: [Bookmark]) -> Self? {
        switch self {
        case let .add(position):
            guard currentPosition == position,
                  !bookmarks.contains(where: { $0.byteOffset == position }) else { return nil }
        case let .remove(bookmarkID):
            guard bookmarks.contains(where: { $0.id == bookmarkID }) else { return nil }
        }
        return self
    }
}
