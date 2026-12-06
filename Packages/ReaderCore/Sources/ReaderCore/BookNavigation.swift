import Foundation

public struct BookNeighbors: Equatable, Sendable {
    public let previous: Book?
    public let next: Book?

    public static let none = BookNeighbors(previous: nil, next: nil)

    public static func around(_ bookID: UUID, in books: [Book]) -> BookNeighbors {
        guard let current = books.first(where: { $0.id == bookID }) else { return .none }
        let scope: LibraryOrganizer.Scope = current.isSecretVault ? .vaultUnlocked : .library
        let seriesKey = LibraryOrganizer.normalizedSeriesTitle(current.seriesTitle ?? "")
        let series: [Book]
        if seriesKey.isEmpty {
            series = []
        } else {
            let visible = books.filter(scope.includes)
            series = zip(visible, LibraryOrganizer.seriesKeys(visible)).compactMap { $1 == seriesKey ? $0 : nil }
        }
        if series.count > 1 {
            return neighbors(of: bookID, in: series, by: LibraryOrganizer.volumePrecedes)
        }
        let folder = books.filter { scope.includes($0) && $0.folderID == current.folderID }
        return neighbors(of: bookID, in: folder, by: LibraryOrganizer.naturalTitlePrecedes)
    }

    private static func neighbors(
        of bookID: UUID, in books: [Book], by precedes: (Book, Book) -> Bool
    ) -> BookNeighbors {
        func before(_ lhs: Int, _ rhs: Int) -> Bool {
            if precedes(books[lhs], books[rhs]) { return true }
            return !precedes(books[rhs], books[lhs]) && lhs < rhs
        }
        var target: Int?
        for index in books.indices where books[index].id == bookID {
            if target.map({ before(index, $0) }) ?? true { target = index }
        }
        guard let target else { return .none }
        var previous: Int?
        var next: Int?
        for index in books.indices where index != target {
            if before(index, target) {
                if previous.map({ before($0, index) }) ?? true { previous = index }
            } else if next.map({ before(index, $0) }) ?? true {
                next = index
            }
        }
        return BookNeighbors(previous: previous.map { books[$0] }, next: next.map { books[$0] })
    }
}
