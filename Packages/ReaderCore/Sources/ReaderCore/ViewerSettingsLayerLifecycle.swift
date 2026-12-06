import Foundation

public enum ViewerSettingsLayerLifecycle {
    public struct BookPlacement: Sendable, Hashable {
        public var bookID: UUID
        public var seriesTitle: String?
        public var folderID: UUID?

        public init(bookID: UUID, seriesTitle: String?, folderID: UUID?) {
            self.bookID = bookID
            self.seriesTitle = seriesTitle
            self.folderID = folderID
        }

        public var middleKey: String? {
            ViewerSettingsScope.middle(seriesTitle: seriesTitle, folderID: folderID)?.storageKey
        }
    }

    public struct Plan: Sendable, Equatable {
        public var moves: [String: String] = [:]
        public var removals: Set<String> = []
        public var members: [String: Set<UUID>] = [:]

        public init() {}

        public var changesLayers: Bool { !moves.isEmpty || !removals.isEmpty }
    }

    public static func members(_ books: [BookPlacement]) -> [String: Set<UUID>] {
        var result: [String: Set<UUID>] = [:]
        for book in books {
            if let key = book.middleKey { result[key, default: []].insert(book.bookID) }
        }
        return result
    }

    public static func liveKeys(_ books: [BookPlacement]) -> Set<String> {
        var keys = Set(members(books).keys)
        for book in books { keys.insert(ViewerSettingsScope.book(book.bookID).storageKey) }
        return keys
    }

    // Pass only books this restore may modify; vault books require authorization.
    public static func restorableGroups(
        _ groups: [String: ViewerSettingsOverride], usedBy books: [BookPlacement]
    ) -> [String: ViewerSettingsOverride] {
        let used = Set(members(books).keys)
        return groups.filter { used.contains($0.key) }
    }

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
