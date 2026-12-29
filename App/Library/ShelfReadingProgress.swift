import ReaderCore

/// Use the same format-specific completion rule as the smart collections.
/// A rounded percentage must not show 100% before the book is finished.
struct ShelfReadingProgress {
    let state: LibraryOrganizer.ReadingState
    let fraction: Double?

    init(_ selection: ReadingSelection) {
        let book = selection.book
        let progress = selection.progress.flatMap { $0.bookID == book.id ? $0 : nil }
        state = LibraryOrganizer.readingState(for: book, progress: progress)
        if state == .finished {
            fraction = 1
        } else if let value = progress?.fraction, value.isFinite, value > 0 {
            fraction = min(0.99, value)
        } else {
            fraction = nil
        }
    }
}
