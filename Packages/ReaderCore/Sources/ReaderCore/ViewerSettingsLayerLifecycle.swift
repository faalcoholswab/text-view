import Foundation

/// Keeps saved layers attached to the books they describe: a book layer lives as long as its book,
/// a series or folder layer as long as a book uses it, and a series layer follows a rename.
public enum ViewerSettingsLayerLifecycle {
    /// What decides a book's layers.
    public struct BookPlacement: Sendable, Hashable {
        public var bookID: UUID
        public var seriesTitle: String?
        public var folderID: UUID?

        public init(bookID: UUID, seriesTitle: String?, folderID: UUID?) {
            self.bookID = bookID
            self.seriesTitle = seriesTitle
            self.folderID = folderID
        }

        /// The storage key of the book's series or folder layer.
        public var middleKey: String? {
            ViewerSettingsScope.middle(seriesTitle: seriesTitle, folderID: folderID)?.storageKey
        }
    }

    public struct Plan: Sendable, Equatable {
        /// Old storage key → new key, for a series whose books were all renamed to one other series.
        public var moves: [String: String] = [:]
        public var removals: Set<String> = []
        /// The books now using a kept or moved series or folder layer, where that changed; recorded
        /// so a later rename can be followed.
        public var members: [String: Set<UUID>] = [:]

        public init() {}

        public var changesLayers: Bool { !moves.isEmpty || !removals.isEmpty }
    }

    /// The books using each series or folder layer key.
    public static func members(_ books: [BookPlacement]) -> [String: Set<UUID>] {
        var result: [String: Set<UUID>] = [:]
        for book in books {
            if let key = book.middleKey { result[key, default: []].insert(book.bookID) }
        }
        return result
    }

    /// The storage keys of every scope in use: each book's own and each series or folder a book uses.
    public static func liveKeys(_ books: [BookPlacement]) -> Set<String> {
        var keys = Set(members(books).keys)
        for book in books { keys.insert(ViewerSettingsScope.book(book.bookID).storageKey) }
        return keys
    }

    /// The backup's series and folder layers that `books` use. Pass only the books this restore
    /// restored and may touch (no vault books without authorization), so a layer only other books
    /// use (such as a vault-only series) never replaces a same-named one here.
    public static func restorableGroups(
        _ groups: [String: ViewerSettingsOverride], usedBy books: [BookPlacement]
    ) -> [String: ViewerSettingsOverride] {
        let used = Set(members(books).keys)
        return groups.filter { used.contains($0.key) }
    }

    /// `layers` maps each saved layer's storage key to the books recorded as using it.
    public static func plan(layers: [String: Set<UUID>], books: [BookPlacement]) -> Plan {
        let users = members(books)
        let placements = Dictionary(books.map { ($0.bookID, $0) }, uniquingKeysWith: { first, _ in first })
        var taken = Set(layers.keys)
        var plan = Plan()
        for (key, recorded) in layers.sorted(by: { $0.key < $1.key }) {
            switch ViewerSettingsScope(storageKey: key) {
            case let .book(id)?:
                if placements[id] == nil { plan.removals.insert(key) }
            case .series?, .folder?:
                if let current = users[key] {
                    if current != recorded { plan.members[key] = current }
                    continue
                }
                let surviving = recorded.compactMap { placements[$0] }
                let destinations = Set(surviving.map(\.middleKey))
                if case .series? = ViewerSettingsScope(storageKey: key), destinations.count == 1,
                   let destination = destinations.first ?? nil, case .series? = ViewerSettingsScope(storageKey: destination),
                   !taken.contains(destination) {
                    plan.moves[key] = destination
                    plan.members[destination] = users[destination] ?? []
                    taken.insert(destination)
                } else {
                    plan.removals.insert(key)
                }
            case nil:
                continue
            }
        }
        return plan
    }
}
