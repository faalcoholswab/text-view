import Foundation

public enum ReaderBookmarkIntent: Equatable, Sendable {
    case add(position: UInt64)
    case remove(bookmarkID: UUID)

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
