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

    public static let recentInterval: TimeInterval = 30 * 24 * 60 * 60

    public static func readingState(for book: Book, progress: ReadingProgress? = nil) -> ReadingState {
        if let progress, progress.bookID == book.id {
            if progress.isFinished(format: book.format, fileSize: book.fileSizeBytes) { return .finished }
            if progress.fraction > 0 { return .reading }
        }
        return book.lastOpenedAt == nil ? .unread : .reading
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
        let folded = ReadingFold.asciiHangulLowercased(title)
            ?? title.folding(options: [.caseInsensitive, .widthInsensitive], locale: ReadingSearchTerm.locale)
        return folded.split(whereSeparator: \.isWhitespace).joined()
    }

    static func seriesKeys(_ books: [Book]) -> [String] {
        var memo: [[UInt8]: String] = [:]
        return books.map { book in
            guard let title = book.seriesTitle, !title.isEmpty else { return "" }
            let bytes = Array(title.utf8)
            if let key = memo[bytes] { return key }
            let key = normalizedSeriesTitle(title)
            memo[bytes] = key
            return key
        }
    }

    public static func groupSeries(_ books: [Book], scope: Scope = .library) -> [SeriesItem] {
        let visible = books.filter(scope.includes)
        let keyed = Array(zip(visible, seriesKeys(visible)))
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
                siblings.map { folder in
                    (key: (folder.sortOrder, ReadingSearchTerm.fold(folder.name), folder.name, folder.id.uuidString),
                     folder: folder)
                }
                .sorted { $0.key < $1.key }
                .map(\.folder)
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
    let printableNeedle: [UInt8]?
    let printablePrefixTable: [Int]

    init(_ query: String) {
        needle = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let bytes = ReadingFold.printableLowercased(needle).map { Array($0.utf8) }
        printableNeedle = bytes
        printablePrefixTable = bytes.map(ReadingFold.prefixTable(for:)) ?? []
    }

    func matches(_ fields: String?...) -> Bool {
        needle.isEmpty || fields.contains { field in field.map(contains) ?? false }
    }

    func matchesFolded(_ field: String) -> Bool {
        // A canonical match can fall inside an extended grapheme cluster.
        // Only test the UTF-16 result. Constructing a Swift range is unnecessary.
        needle.isEmpty || (field as NSString).range(of: needle).location != NSNotFound
    }

    // Both sides hold only single-scalar precomposed graphemes, so byte search agrees with Foundation's `contains`.
    private func contains(_ field: String) -> Bool {
        if let printableNeedle, var folded = ReadingFold.printableLowercased(field) {
            return folded.withUTF8 { ReadingFold.containsBytes($0, printableNeedle, prefixTable: printablePrefixTable) }
        }
        return matchesFolded(Self.fold(field))
    }

    static func fold(_ text: String) -> String {
        ReadingFold.asciiHangulLowercased(text)
            ?? text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
    }
}

enum ReadingFold {
    // Matches Foundation's case, width and diacritic folding only for ASCII plus precomposed Hangul syllables.
    static func asciiHangulLowercased(_ text: String) -> String? {
        lowercased(text, allowingControls: true)
    }

    static func printableLowercased(_ text: String) -> String? {
        lowercased(text, allowingControls: false)
    }

    static func prefixTable(for needle: [UInt8]) -> [Int] {
        guard needle.count > 1 else { return [] }
        var table = [Int](repeating: 0, count: needle.count)
        var matched = 0
        for index in 1..<needle.count {
            while matched > 0, needle[index] != needle[matched] { matched = table[matched - 1] }
            if needle[index] == needle[matched] { matched += 1 }
            table[index] = matched
        }
        return table
    }

    static func containsBytes(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8], prefixTable: [Int]) -> Bool {
        guard let first = needle.first else { return true }
        guard haystack.count >= needle.count else { return false }
        // For short shelf queries the last byte (e.g. the last byte of a
        // Hangul syllable) is usually more selective than a shared UTF-8 lead.
        // Cap this path so repeated prefixes still have a linear-time bound.
        if needle.count <= 32 {
            return needle.withUnsafeBufferPointer { pattern in
                guard let source = haystack.baseAddress, let bytes = pattern.baseAddress else { return false }
                let last = pattern.count - 1
                var cursor = last
                while cursor < haystack.count,
                      let hit = memchr(source + cursor, Int32(bytes[last]), haystack.count - cursor) {
                    let end = UnsafeRawPointer(source).distance(to: UnsafeRawPointer(hit))
                    let start = source + (end - last)
                    if start.pointee == first && memcmp(start, bytes, last) == 0 { return true }
                    cursor = end + 1
                }
                return false
            }
        }
        var matched = 0
        var index = 0
        let count = haystack.count
        let limit = count - needle.count
        while index < count {
            if matched == 0 {
                while index <= limit, haystack[index] != first { index += 1 }
                if index > limit { return false }
                matched = 1
                index += 1
            } else if haystack[index] == needle[matched] {
                matched += 1
                if matched == needle.count { return true }
                index += 1
            } else {
                matched = prefixTable[matched - 1]
            }
        }
        return false
    }

    private static func lowercased(_ text: String, allowingControls: Bool) -> String? {
        var hasUppercase = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x41...0x5A: hasUppercase = true
            case 0x20..<0x7F, 0xAC00...0xD7A3: continue
            case 0..<0x80 where allowingControls: continue
            default: return nil
            }
        }
        guard hasUppercase else { return text }
        return String(decoding: text.utf8.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }, as: UTF8.self)
    }
}
