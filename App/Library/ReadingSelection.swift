import Foundation
import Observation
import ReaderCore

struct ReadingSelection: Identifiable, Hashable, Sendable {
    let book: Book
    let progress: ReadingProgress?
    let fileAccess: BookFileAccess.Lease?
    var id: UUID { book.id }

    init(book: Book, progress: ReadingProgress?, fileAccess: BookFileAccess.Lease? = nil) {
        self.book = book
        self.progress = progress
        self.fileAccess = fileAccess
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.book == rhs.book && lhs.progress == rhs.progress }

    func hash(into hasher: inout Hasher) {
        hasher.combine(book)
        hasher.combine(progress)
    }

    static func recentlyOpenedFirst(_ left: Book, _ right: Book) -> Bool {
        let leftDate = left.lastOpenedAt ?? .distantPast
        let rightDate = right.lastOpenedAt ?? .distantPast
        if leftDate != rightDate { return leftDate > rightDate }
        return left.id.uuidString < right.id.uuidString
    }
}

/// Keep progress observation at the row, rather than at the list's filter and sort.
@MainActor
@Observable
final class LibraryCatalogRow {
    nonisolated let book: Book
    @ObservationIgnored private(set) var savedProgress: ReadingProgress?

    nonisolated var id: UUID { book.id }

    var selection: ReadingSelection {
        access(keyPath: \.selection)
        return ReadingSelection(book: book, progress: savedProgress)
    }

    init(_ selection: ReadingSelection) {
        book = selection.book
        savedProgress = selection.progress
    }

    /// Reports whether progress changed smart-collection membership.
    func updateProgress(_ next: ReadingProgress?) -> Bool {
        guard next != savedProgress else { return false }
        let previousState = LibraryOrganizer.readingState(for: book, progress: savedProgress)
        withMutation(keyPath: \.selection) { savedProgress = next }
        return previousState != LibraryOrganizer.readingState(for: book, progress: next)
    }
}

@MainActor
@Observable
final class LibraryCatalogScope {
    private(set) var rows: [LibraryCatalogRow] = []
    private(set) var version = 0
    private(set) var readingStateVersion = 0

    func replaceRows(_ next: [LibraryCatalogRow]) {
        guard !rows.elementsEqual(next, by: { $0 === $1 }) else { return }
        rows = next
        version += 1
    }

    func readingStateDidChange() { readingStateVersion += 1 }
}
