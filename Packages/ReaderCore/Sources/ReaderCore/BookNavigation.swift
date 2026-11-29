import Foundation

public struct BookNeighbors: Equatable, Sendable {
    public let previous: Book?
    public let next: Book?

    public static let none = BookNeighbors(previous: nil, next: nil)

    public static func around(_ bookID: UUID, in books: [Book]) -> BookNeighbors {
        guard let current = books.first(where: { $0.id == bookID }) else { return .none }
        let scope: LibraryOrganizer.Scope = current.isSecretVault ? .vaultUnlocked : .library
        let seriesKey = LibraryOrganizer.normalizedSeriesTitle(current.seriesTitle ?? "")
        let series = seriesKey.isEmpty ? [] : books.filter {
            scope.includes($0) && LibraryOrganizer.normalizedSeriesTitle($0.seriesTitle ?? "") == seriesKey
        }
        let ordered: [Book]
        if case let .series(_, _, volumes)? = LibraryOrganizer.groupSeries(series, scope: scope).first {
            ordered = volumes
        } else {
            ordered = books.filter { scope.includes($0) && $0.folderID == current.folderID }
                .sorted(by: LibraryOrganizer.naturalTitlePrecedes)
        }
        guard let index = ordered.firstIndex(where: { $0.id == bookID }) else { return .none }
        return BookNeighbors(
            previous: index > 0 ? ordered[index - 1] : nil,
            next: index + 1 < ordered.count ? ordered[index + 1] : nil
        )
    }
}
