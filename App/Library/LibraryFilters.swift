import Foundation
import ReaderCore

extension LibraryView {
    enum LibrarySort: String, CaseIterable {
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

        @MainActor
        func ordered(_ records: [LibraryCatalogRow]) -> [LibraryCatalogRow] {
            let ranks = self == .progress
                ? Dictionary(uniqueKeysWithValues: records.map { ($0.id, Self.progressRank($0)) })
                : [:]
            return records.sorted { lhs, rhs in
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
                    switch (Self.authorKey(left), Self.authorKey(right)) {
                    case let (leftAuthor?, rightAuthor?):
                        let order = leftAuthor.localizedStandardCompare(rightAuthor)
                        if order != .orderedSame { return order == .orderedAscending }
                    case (.some, nil): return true
                    case (nil, .some): return false
                    case (nil, nil): break
                    }
                    let order = left.title.localizedStandardCompare(right.title)
                    if order != .orderedSame { return order == .orderedAscending }
                }
                if left.addedAt != right.addedAt { return left.addedAt > right.addedAt }
                return left.id.uuidString < right.id.uuidString
            }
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
        private struct QueryKey: Equatable {
            let catalogVersion: Int
            let readingRevision: Int?
            let searchTerm: String
            let sort: LibrarySort
            let storedFormat: BookFormat?
            let organization: OrganizationQuery
            let groupSeries: Bool
        }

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
            groupSeries: Bool
        ) -> FilteredLibrary {
            let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = QueryKey(
                catalogVersion: catalog.version,
                readingRevision: sort == .progress ? catalog.progressVersion
                    : (organization.usesReadingState ? catalog.readingStateVersion : nil),
                searchTerm: term,
                sort: sort,
                storedFormat: storedFormat,
                organization: organization,
                groupSeries: groupSeries
            )
            let now = organization.smart == .recent ? Date() : nil
            let cachedTimeIsValid = now.map { time in
                recentEvaluatedAt.map { time >= $0 } == true && (recentRecheckAt.map { time < $0 } ?? true)
            } ?? true
            if key == cachedQueryKey, cachedTimeIsValid, let cachedResult {
                return cachedResult
            }

            let records = catalog.rows
            let formatCounts: [FormatCount]
            if cachedCountsVersion == key.catalogVersion, cachedCountsScope == organization.scope {
                formatCounts = cachedFormatCounts
            } else {
                var counts: [BookFormat: Int] = [:]
                var folderCounts: [UUID: Int] = [:]
                var rowsByID: [UUID: LibraryCatalogRow] = [:]
                rowsByID.reserveCapacity(records.count)
                for record in records {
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
            if let storedFormat, formatCounts.count >= 2, formatCounts.contains(where: { $0.format == storedFormat }) {
                effectiveFormat = storedFormat
            } else {
                effectiveFormat = nil
            }

            let byID = cachedRowsByID
            let collectionRecords = organization.collectionBookIDs.map { ids in ids.compactMap { byID[$0] } }
            let candidates = (collectionRecords ?? records).filter { record in
                (organization.folderID == nil || organization.folderID == record.book.folderID) &&
                    (effectiveFormat == nil || record.book.format == effectiveFormat)
            }
            let progress: [UUID: ReadingProgress] = organization.usesReadingState
                ? Dictionary(uniqueKeysWithValues: candidates.compactMap { record in
                    record.savedProgress.map { (record.id, $0) }
                })
                : [:]
            let visibleBooks = LibraryOrganizer.books(
                candidates.map(\.book), in: organization.smart, progressByBookID: progress,
                tagIDs: Array(organization.tagIDs), tagMatch: organization.tagMatch, search: term,
                scope: organization.scope, now: now ?? Date()
            )
            let matching = visibleBooks.compactMap { byID[$0.id] }
            let visible = organization.smart == .recent || collectionRecords != nil ? matching : sort.ordered(matching)
            let seriesRows: [SeriesRow]? = groupSeries
                ? LibraryOrganizer.groupSeries(visible.map(\.book), scope: organization.scope).compactMap { item -> SeriesRow? in
                    switch item {
                    case let .standalone(book): return byID[book.id].map { .standalone($0) }
                    case let .series(key, title, volumes):
                        return .series(key: key, title: title, volumes: volumes.compactMap { byID[$0.id] })
                    }
                }
                : nil
            let result = FilteredLibrary(
                formatCounts: formatCounts,
                effectiveFormat: effectiveFormat,
                visible: visible,
                visibleIDs: Set(visible.map(\.id)),
                seriesRows: seriesRows,
                hasOrganizationFilter: organization.isFiltered,
                folderBookCounts: cachedFolderBookCounts
            )
            cachedQueryKey = key
            cachedResult = result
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
