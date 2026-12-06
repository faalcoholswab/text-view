import Foundation

public enum LibraryOrganizer {
    // The app must authenticate before choosing `vaultUnlocked`; this value grants no access on its own.
    public enum Scope: String, Codable, Sendable, Hashable {
        case library, vaultUnlocked

        public func includes(_ book: Book) -> Bool { book.isSecretVault == (self == .vaultUnlocked) }
    }

    public enum SmartCollection: Codable, Sendable, Hashable {
        case all, reading, finished, unread, recent
        case format(BookFormat)
    }

    public enum ReadingState: String, Codable, Sendable, Hashable {
        case unread, reading, finished
    }

    public enum TagMatch: String, Codable, Sendable, Hashable {
        case all, any
    }

    public static let finishedFraction = 0.99
    public static let recentInterval: TimeInterval = 30 * 24 * 60 * 60

    public static func readingState(for book: Book, progress: ReadingProgress? = nil) -> ReadingState {
        let fraction = progress.flatMap { $0.bookID == book.id ? $0.fraction : nil } ?? 0
        if fraction >= finishedFraction { return .finished }
        return fraction > 0 || book.lastOpenedAt != nil ? .reading : .unread
    }

    public static func books(
        _ books: [Book], in collection: SmartCollection = .all,
        progressByBookID: [UUID: ReadingProgress] = [:], tagIDs: [UUID] = [], tagMatch: TagMatch = .all,
        search query: String = "", scope: Scope = .library, now: Date = Date()
    ) -> [Book] {
        let tags = Set(tagIDs)
        let search = ReadingSearchTerm(query)
        let cutoff = now.addingTimeInterval(-recentInterval)
        var result = books.filter { book in
            guard scope.includes(book) else { return false }
            if !tags.isEmpty {
                let bookTags = Set(book.tagIDs)
                guard tagMatch == .all ? tags.isSubset(of: bookTags) : !tags.isDisjoint(with: bookTags)
                else { return false }
            }
            guard search.matches(book.title, book.author, book.seriesTitle) else { return false }
            switch collection {
            case .all: return true
            case .reading: return readingState(for: book, progress: progressByBookID[book.id]) == .reading
            case .finished: return readingState(for: book, progress: progressByBookID[book.id]) == .finished
            case .unread: return readingState(for: book, progress: progressByBookID[book.id]) == .unread
            case .recent: return book.lastOpenedAt.map { $0 >= cutoff && $0 <= now } ?? false
            case let .format(format): return book.format == format
            }
        }
        if collection == .recent {
            result.sort { ($0.lastOpenedAt ?? .distantPast) > ($1.lastOpenedAt ?? .distantPast) }
        }
        return result
    }

    public enum SeriesItem: Codable, Sendable, Hashable {
        case standalone(Book)
        case series(key: String, title: String, volumes: [Book])
    }

    public static func normalizedSeriesTitle(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .widthInsensitive], locale: ReadingSearchTerm.locale)
            .split(whereSeparator: \.isWhitespace).joined()
    }

    public static func groupSeries(_ books: [Book], scope: Scope = .library) -> [SeriesItem] {
        let visible = books.filter(scope.includes)
        let keyed = visible.map { book in (book, normalizedSeriesTitle(book.seriesTitle ?? "")) }
        let grouped = Dictionary(grouping: keyed.filter { !$0.1.isEmpty }, by: \.1)
        var emitted = Set<String>()
        return keyed.compactMap { book, key in
            guard let group = grouped[key], group.count > 1 else { return .standalone(book) }
            guard emitted.insert(key).inserted else { return nil }
            let title = (book.seriesTitle ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return .series(key: key, title: title, volumes: group.map(\.0).sorted(by: volumePrecedes))
        }
    }

    static func volumePrecedes(_ lhs: Book, _ rhs: Book) -> Bool {
        let a = lhs.seriesIndex.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        let b = rhs.seriesIndex.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        if a != b { return a < b }
        return naturalTitlePrecedes(lhs, rhs)
    }

    static func naturalTitlePrecedes(_ lhs: Book, _ rhs: Book) -> Bool {
        let order = lhs.title.localizedStandardCompare(rhs.title)
        if order != .orderedSame { return order == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    public struct FolderTree: Sendable {
        public static let maxDepth = 5
        private let byID: [UUID: BookFolder]
        private let byParent: [UUID?: [BookFolder]]

        public init(_ folders: [BookFolder]) {
            byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            byParent = Dictionary(grouping: byID.values, by: \.parentID).mapValues { siblings in
                siblings.sorted {
                    ($0.sortOrder, ReadingSearchTerm.fold($0.name), $0.name, $0.id.uuidString)
                        < ($1.sortOrder, ReadingSearchTerm.fold($1.name), $1.name, $1.id.uuidString)
                }
            }
        }

        public func children(of parentID: UUID? = nil) -> [BookFolder] { byParent[parentID] ?? [] }

        public func breadcrumb(for folderID: UUID) -> [BookFolder] {
            var path: [BookFolder] = []
            var seen = Set<UUID>()
            var cursor: UUID? = folderID
            while let id = cursor {
                guard seen.insert(id).inserted, let folder = byID[id] else { return [] }
                path.append(folder)
                cursor = folder.parentID
            }
            return path.reversed()
        }

        public func descendants(of folderID: UUID) -> [BookFolder] {
            subtree(of: folderID).dropFirst().map(\.folder)
        }

        public func canMoveFolder(_ folderID: UUID, to newParentID: UUID?) -> Bool {
            guard byID[folderID] != nil else { return false }
            let parentPath = newParentID.map(breadcrumb) ?? []
            if newParentID != nil && parentPath.isEmpty { return false }
            guard !parentPath.contains(where: { $0.id == folderID }) else { return false }
            let height = subtree(of: folderID).map(\.depth).max() ?? 0
            return parentPath.count + height <= Self.maxDepth
        }

        public func recursiveBookCount(in folderID: UUID? = nil, books: [Book], scope: Scope = .library) -> Int {
            let folderIDs = folderID.map { Set(subtree(of: $0).map { $0.folder.id }) }
            return books.reduce(into: 0) { count, book in
                guard scope.includes(book) else { return }
                if folderIDs.map({ ids in book.folderID.map(ids.contains) ?? false }) ?? true { count += 1 }
            }
        }

        private func subtree(of folderID: UUID) -> [(folder: BookFolder, depth: Int)] {
            guard let root = byID[folderID] else { return [] }
            var stack = [(folder: root, depth: 1)]
            var result: [(folder: BookFolder, depth: Int)] = []
            var seen = Set<UUID>()
            while let node = stack.popLast() {
                guard seen.insert(node.folder.id).inserted else { continue }
                result.append(node)
                stack.append(contentsOf: children(of: node.folder.id).reversed().map { ($0, node.depth + 1) })
            }
            return result
        }
    }
}

struct ReadingSearchTerm {
    static let locale = Locale(identifier: "en_US_POSIX")
    private let needle: String

    init(_ query: String) {
        needle = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func matches(_ fields: String?...) -> Bool {
        needle.isEmpty || fields.compactMap { $0 }.contains { Self.fold($0).contains(needle) }
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
    }
}
