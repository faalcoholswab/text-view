import Foundation
import ReaderCore

extension LibraryView {
    enum LibrarySort: String, CaseIterable, Sendable {
        case recent
        case added
        case title
        case progress
        case author

        var displayTitle: String {
            switch self {
            case .recent: return String(localized: "최근 읽은 순")
            case .added: return String(localized: "추가일 순")
            case .title: return String(localized: "제목 순")
            case .progress: return String(localized: "진행률 순")
            case .author: return String(localized: "저자 순")
            }
        }

        @MainActor
        private static func progressRank(_ record: LibraryCatalogRow) -> (state: Int, fraction: Double) {
            let fraction = record.savedProgress.flatMap { $0.bookID == record.id ? $0.fraction : nil } ?? 0
            switch LibraryOrganizer.readingState(for: record.book, progress: record.savedProgress) {
            case .reading: return (0, fraction)
            case .finished: return (1, fraction)
            case .unread: return (2, fraction)
            }
        }

        private static func authorKey(_ book: Book) -> String? {
            let author = book.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return author.isEmpty ? nil : author
        }

        // Rank each distinct author once so the comparison loop performs no trimming
        // or repeated locale-aware author comparisons. Preserve exact spelling in the keys.
        private static func authorRanks(
            _ records: [LibraryCatalogRow], check: () throws -> Void
        ) rethrows -> [UUID: Int] {
            var ids: [[UInt8]: Int] = [:]
            var names: [String] = []
            var authorByBook: [UUID: Int] = [:]
            authorByBook.reserveCapacity(records.count)
            for (offset, record) in records.enumerated() {
                if offset.isMultiple(of: 256) { try check() }
                guard let name = authorKey(record.book) else { continue }
                let key = Array(name.utf8)
                if let id = ids[key] {
                    authorByBook[record.id] = id
                } else {
                    ids[key] = names.count
                    authorByBook[record.id] = names.count
                    names.append(name)
                }
            }
            var comparisons = 0
            let order = try names.indices.sorted {
                comparisons += 1
                if comparisons.isMultiple(of: 256) { try check() }
                return names[$0].localizedStandardCompare(names[$1]) == .orderedAscending
            }
            var rank = Array(repeating: 0, count: names.count)
            for (previous, current) in zip(order, order.dropFirst()) {
                let tied = names[previous].localizedStandardCompare(names[current]) == .orderedSame
                rank[current] = rank[previous] + (tied ? 0 : 1)
            }
            return authorByBook.mapValues { rank[$0] }
        }

        @MainActor
        func ordered(_ records: [LibraryCatalogRow]) -> [LibraryCatalogRow] {
            let ranks = self == .progress
                ? Dictionary(uniqueKeysWithValues: records.map { ($0.id, Self.progressRank($0)) })
                : [:]
            return ordered(records, ranks: ranks, check: {})
        }

        fileprivate func ordered(
            _ records: [LibraryCatalogRow], ranks: [UUID: (state: Int, fraction: Double)], check: () throws -> Void
        ) rethrows -> [LibraryCatalogRow] {
            let authors = self == .author ? try Self.authorRanks(records, check: check) : [:]
            var comparisons = 0
            return try records.sorted { lhs, rhs in
                comparisons += 1
                if comparisons.isMultiple(of: 256) { try check() }
                let left = lhs.book
                let right = rhs.book
                switch self {
                case .recent:
                    if left.lastOpenedAt != right.lastOpenedAt {
                        return (left.lastOpenedAt ?? .distantPast) > (right.lastOpenedAt ?? .distantPast)
                    }
                case .added:
                    break
                case .title:
                    let order = left.title.localizedStandardCompare(right.title)
                    if order != .orderedSame { return order == .orderedAscending }
                case .progress:
                    if let leftRank = ranks[lhs.id], let rightRank = ranks[rhs.id] {
                        if leftRank.state != rightRank.state { return leftRank.state < rightRank.state }
                        if leftRank.fraction != rightRank.fraction { return leftRank.fraction > rightRank.fraction }
                    }
                    if left.lastOpenedAt != right.lastOpenedAt {
                        return (left.lastOpenedAt ?? .distantPast) > (right.lastOpenedAt ?? .distantPast)
                    }
                case .author:
                    let a = authors[left.id] ?? .max
                    let b = authors[right.id] ?? .max
                    if a != b { return a < b }
                    let order = left.title.localizedStandardCompare(right.title)
                    if order != .orderedSame { return order == .orderedAscending }
                }
                if left.addedAt != right.addedAt { return left.addedAt > right.addedAt }
                return left.id.uuidString < right.id.uuidString
            }
        }
    }

    /// Locale-aware comparison can take hundreds of milliseconds for thousands
    /// of books. Keep the previous ordering available while sorting this snapshot.
    struct PreparedOrder: Sendable {
        struct Request: Equatable, Sendable {
            let source: ObjectIdentifier
            let version: Int
            let sort: LibrarySort
            let locale: String

            @MainActor
            init?(catalog: LibraryCatalogScope, sort: LibrarySort, organization: OrganizationQuery) {
                guard organization.scope == .library, catalog.rows.count >= 300,
                      organization.smart != .recent, organization.collectionBookIDs == nil,
                      sort == .title || sort == .author else { return nil }
                source = ObjectIdentifier(catalog)
                version = catalog.version
                self.sort = sort
                locale = Locale.current.identifier
            }

            // A switch between title and author should reorder the grid only
            // once. An old catalog, scope or locale must never supply rows.
            func displayOrder(whilePreparing previous: PreparedOrder?) -> PreparedOrder? {
                guard let previous, previous.request.source == source, previous.request.version == version,
                      previous.request.locale == locale else { return nil }
                return previous
            }
        }

        let request: Request
        let ids: [UUID]

        @MainActor
        static func prepare(_ request: Request, catalog: LibraryCatalogScope) async throws -> PreparedOrder {
            try Task.checkCancellation()
            guard request.source == ObjectIdentifier(catalog), request.version == catalog.version else {
                throw CancellationError()
            }
            let rows = catalog.rows
            let worker = Task.detached(priority: .userInitiated) {
                let visible = rows.filter { !$0.book.isSecretVault }
                let sorted = try request.sort.ordered(visible, ranks: [:], check: { try Task.checkCancellation() })
                return sorted.map(\.id)
            }
            let ids = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            guard request.version == catalog.version else { throw CancellationError() }
            return PreparedOrder(request: request, ids: ids)
        }
    }

    struct FormatCount: Identifiable, Equatable {
        let format: BookFormat
        let count: Int
        var id: BookFormat { format }
    }

    struct FilteredLibrary {
        let formatCounts: [FormatCount]
        let effectiveFormat: BookFormat?
        let visible: [LibraryCatalogRow]
        let visibleIDs: Set<UUID>
        let seriesRows: [SeriesRow]?
        let hasOrganizationFilter: Bool
        let folderBookCounts: [UUID: Int]
    }

    enum SeriesRow: Identifiable {
        case standalone(LibraryCatalogRow)
        case series(key: String, title: String, volumes: [LibraryCatalogRow])

        var id: String {
            switch self {
            case let .standalone(row): return "book:\(row.id)"
            case let .series(key, _, _): return "series:\(key)"
            }
        }
    }

    struct OrganizationQuery: Equatable {
        var scope: LibraryOrganizer.Scope
        var folderID: UUID?
        var smart: LibraryOrganizer.SmartCollection
        var collectionBookIDs: [UUID]?
        var tagIDs: Set<UUID>
        var tagMatch: LibraryOrganizer.TagMatch

        var usesReadingState: Bool {
            switch smart {
            case .reading, .finished, .unread: return true
            default: return false
            }
        }

        var isFiltered: Bool {
            folderID != nil || smart != .all || collectionBookIDs != nil || !tagIDs.isEmpty
        }
    }

    @MainActor
    final class LibraryFilterCache {
        private struct ShelfKey: Equatable {
            let catalogVersion: Int
            let readingRevision: Int?
            let sort: LibrarySort
            let storedFormat: BookFormat?
            let organization: OrganizationQuery
            let locale: String
        }

        private struct QueryKey: Equatable {
            let shelf: ShelfKey
            let term: String
            let groupSeries: Bool
        }

        private weak var source: LibraryCatalogScope?
        private var shelfKey: ShelfKey?
        private var shelf: FilteredLibrary?
        private var groupedShelf: FilteredLibrary?
        private var searchIndex: LibrarySearchIndex?

        private var cachedCountsVersion: Int?
        private var cachedCountsScope: LibraryOrganizer.Scope?
        private var cachedFormatCounts: [FormatCount] = []
        private var cachedFolderBookCounts: [UUID: Int] = [:]
        private var cachedRowsByID: [UUID: LibraryCatalogRow] = [:]
        private var cachedQueryKey: QueryKey?
        private var cachedResult: FilteredLibrary?
        private var recentEvaluatedAt: Date?
        private var recentRecheckAt: Date?

        func clear() {
            source = nil
            shelfKey = nil
            shelf = nil
            groupedShelf = nil
            searchIndex = nil
            cachedCountsScope = nil
            cachedCountsVersion = nil
            cachedFormatCounts = []
            cachedFolderBookCounts = [:]
            cachedRowsByID = [:]
            cachedQueryKey = nil
            cachedResult = nil
            recentEvaluatedAt = nil
            recentRecheckAt = nil
        }

        func resolve(
            catalog: LibraryCatalogScope,
            search: String,
            sort: LibrarySort,
            storedFormat: BookFormat?,
            organization: OrganizationQuery,
            groupSeries: Bool,
            prepared: PreparedOrder? = nil
        ) -> FilteredLibrary {
            if source !== catalog {
                clear()
                source = catalog
            }
            let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = ShelfKey(
                catalogVersion: catalog.version,
                readingRevision: sort == .progress ? catalog.progressVersion
                    : (organization.usesReadingState ? catalog.readingStateVersion : nil),
                sort: sort, storedFormat: storedFormat,
                organization: organization, locale: Locale.current.identifier
            )
            let key = QueryKey(shelf: base, term: term, groupSeries: groupSeries)
            let now = organization.smart == .recent ? Date() : nil
            let cachedTimeIsValid = now.map { time in
                recentEvaluatedAt.map { time >= $0 } == true && (recentRecheckAt.map { time < $0 } ?? true)
            } ?? true
            if key == cachedQueryKey, cachedTimeIsValid, let cachedResult {
                return cachedResult
            }

            // All shelf predicates and ordering are independent of the text filter.
            // A cleared search restores the same snapshot, including its selection set.
            let ordered: FilteredLibrary
            if base == shelfKey, cachedTimeIsValid, let shelf {
                ordered = shelf
            } else {
                let request = PreparedOrder.Request(catalog: catalog, sort: sort, organization: organization)
                let order = request == prepared?.request ? prepared : nil
                ordered = makeShelf(catalog: catalog, key: base, now: now, order: order)
                shelfKey = base
                shelf = ordered
                groupedShelf = nil
                searchIndex = nil
            }
            let result: FilteredLibrary
            if term.isEmpty && groupSeries {
                result = groupedShelf ?? display(ordered.visible, from: ordered, key: key)
                groupedShelf = result
            } else if term.isEmpty {
                result = ordered
            } else {
                let index = searchIndex ?? LibrarySearchIndex(ordered.visible.lazy.map(\.book), scope: organization.scope)
                searchIndex = index
                let visible = index.positions(matching: term).map { ordered.visible[$0] }
                result = display(visible, from: ordered, key: key)
            }
            cachedQueryKey = key
            cachedResult = result
            return result
        }

        private func display(_ visible: [LibraryCatalogRow], from base: FilteredLibrary, key: QueryKey) -> FilteredLibrary {
            let byID = cachedRowsByID
            let seriesRows = key.groupSeries
                ? LibraryOrganizer.groupSeries(visible.map(\.book), scope: key.shelf.organization.scope).compactMap { item -> SeriesRow? in
                    switch item {
                    case let .standalone(book): return byID[book.id].map { .standalone($0) }
                    case let .series(key, title, volumes):
                        return .series(key: key, title: title, volumes: volumes.compactMap { byID[$0.id] })
                    }
                }
                : nil
            return FilteredLibrary(
                formatCounts: base.formatCounts, effectiveFormat: base.effectiveFormat, visible: visible,
                visibleIDs: key.term.isEmpty ? base.visibleIDs : Set(visible.lazy.map(\.id)),
                seriesRows: seriesRows, hasOrganizationFilter: base.hasOrganizationFilter,
                folderBookCounts: base.folderBookCounts
            )
        }

        private func makeShelf(
            catalog: LibraryCatalogScope, key: ShelfKey, now: Date?, order: PreparedOrder?
        ) -> FilteredLibrary {
            let organization = key.organization
            let records = catalog.rows
            let formatCounts: [FormatCount]
            if cachedCountsVersion == key.catalogVersion, cachedCountsScope == organization.scope {
                formatCounts = cachedFormatCounts
            } else {
                var counts: [BookFormat: Int] = [:]
                var folderCounts: [UUID: Int] = [:]
                var rowsByID: [UUID: LibraryCatalogRow] = [:]
                rowsByID.reserveCapacity(records.count)
                for record in records where organization.scope.includes(record.book) {
                    rowsByID[record.id] = record
                    counts[record.book.format, default: 0] += 1
                    if let folderID = record.book.folderID { folderCounts[folderID, default: 0] += 1 }
                }
                formatCounts = BookFormat.allCases.compactMap { format in
                    guard let count = counts[format], count > 0 else { return nil }
                    return FormatCount(format: format, count: count)
                }
                cachedCountsVersion = key.catalogVersion
                cachedCountsScope = organization.scope
                cachedFormatCounts = formatCounts
                cachedFolderBookCounts = folderCounts
                cachedRowsByID = rowsByID
            }

            let effectiveFormat: BookFormat?
            if let storedFormat = key.storedFormat, formatCounts.count >= 2, formatCounts.contains(where: { $0.format == storedFormat }) {
                effectiveFormat = storedFormat
            } else {
                effectiveFormat = nil
            }

            let byID = cachedRowsByID
            let collectionRecords = organization.collectionBookIDs.map { ids in ids.compactMap { byID[$0] } }
            let sourceRows = collectionRecords ?? order?.ids.compactMap { byID[$0] } ?? records
            let candidates = sourceRows.filter { record in
                (organization.folderID == nil || organization.folderID == record.book.folderID) &&
                    (effectiveFormat == nil || record.book.format == effectiveFormat)
            }
            let matching: [LibraryCatalogRow]
            if organization.smart == .all && organization.tagIDs.isEmpty {
                matching = candidates.filter { organization.scope.includes($0.book) }
            } else {
                let progress: [UUID: ReadingProgress] = organization.usesReadingState
                    ? Dictionary(uniqueKeysWithValues: candidates.compactMap { record in
                        record.savedProgress.map { (record.id, $0) }
                    })
                    : [:]
                let visibleBooks = LibraryOrganizer.books(
                    candidates.map(\.book), in: organization.smart, progressByBookID: progress,
                    tagIDs: Array(organization.tagIDs), tagMatch: organization.tagMatch,
                    scope: organization.scope, now: now ?? Date()
                )
                matching = visibleBooks.compactMap { byID[$0.id] }
            }
            let preordered = order != nil || organization.smart == .recent || collectionRecords != nil
            let visible = preordered ? matching : key.sort.ordered(matching)
            let result = FilteredLibrary(
                formatCounts: formatCounts, effectiveFormat: effectiveFormat, visible: visible,
                visibleIDs: Set(visible.lazy.map(\.id)), seriesRows: nil,
                hasOrganizationFilter: organization.isFiltered, folderBookCounts: cachedFolderBookCounts
            )
            recentEvaluatedAt = now
            recentRecheckAt = now.flatMap { time in
                candidates.lazy.compactMap { record -> Date? in
                    guard let opened = record.book.lastOpenedAt else { return nil }
                    if opened > time { return opened }
                    let expiration = opened.addingTimeInterval(LibraryOrganizer.recentInterval)
                    return expiration >= time
                        ? Date(timeIntervalSinceReferenceDate: expiration.timeIntervalSinceReferenceDate.nextUp) : nil
                }.min()
            }
            return result
        }
    }
}
