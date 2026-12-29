import Foundation

/// A transient index for one ordered shelf. Positions always refer to the
/// original input, even when some books are out of scope.
public struct LibrarySearchIndex: Sendable {
    private struct Record: Sendable {
        let index: Int
        let title: String
        let author: String?
        let series: String?
        let prepared: Bool
        let span: Range<Int>?

        init(index: Int, book: Book, remaining: inout Int, bytes: inout [UInt8]) {
            self.index = index
            let inputSize = book.title.utf8.count + (book.author?.utf8.count ?? 0) + (book.seriesTitle?.utf8.count ?? 0)
            // Never allocate a second copy of unusually large imported metadata.
            if inputSize <= remaining {
                let title = ReadingSearchTerm.fold(book.title)
                let author = book.author.map(ReadingSearchTerm.fold)
                let series = book.seriesTitle.map(ReadingSearchTerm.fold)
                let size = title.utf8.count + (author?.utf8.count ?? 0) + (series?.utf8.count ?? 0)
                if size <= remaining {
                    self.title = title
                    self.author = author
                    self.series = series
                    prepared = true
                    remaining -= size
                    // A printable needle cannot cross the NUL separators. All other
                    // searches use the separate strings and Foundation's Unicode rules.
                    if size + 2 <= remaining,
                       ReadingFold.printableLowercased(title) != nil,
                       ReadingFold.printableLowercased(author ?? "") != nil,
                       ReadingFold.printableLowercased(series ?? "") != nil {
                        let start = bytes.count
                        bytes.append(contentsOf: title.utf8)
                        if let author { bytes.append(0); bytes.append(contentsOf: author.utf8) }
                        if let series { bytes.append(0); bytes.append(contentsOf: series.utf8) }
                        span = start..<bytes.count
                        remaining -= bytes.count - start
                    } else {
                        span = nil
                    }
                    return
                }
            }
            title = book.title
            author = book.author
            series = book.seriesTitle
            prepared = false
            span = nil
        }

        func matches(_ term: ReadingSearchTerm) -> Bool {
            guard prepared else { return term.matches(title, author, series) }
            return term.matchesFolded(title) || author.map(term.matchesFolded) == true || series.map(term.matchesFolded) == true
        }
    }

    private let records: [Record]
    private let bytes: [UInt8]

    public init<S: Sequence>(_ ordered: S, scope: LibraryOrganizer.Scope = .library) where S.Element == Book {
        self.init(ordered, scope: scope, byteBudget: 4 * 1024 * 1024)
    }

    init<S: Sequence>(_ ordered: S, scope: LibraryOrganizer.Scope, byteBudget: Int) where S.Element == Book {
        var fields: [Record] = []
        var packed: [UInt8] = []
        fields.reserveCapacity(ordered.underestimatedCount)
        var remaining = max(0, byteBudget)
        for (index, book) in ordered.enumerated() where scope.includes(book) {
            fields.append(Record(index: index, book: book, remaining: &remaining, bytes: &packed))
        }
        records = fields
        bytes = packed
    }

    public func positions(matching input: String) -> [Int] {
        let term = ReadingSearchTerm(input)
        var matches: [Int] = []
        bytes.withUnsafeBufferPointer { buffer in
            for record in records {
                if let needle = term.printableNeedle, let span = record.span {
                    let row = UnsafeBufferPointer(rebasing: buffer[span])
                    if !ReadingFold.containsBytes(row, needle, prefixTable: term.printablePrefixTable) { continue }
                } else if !record.matches(term) {
                    continue
                }
                matches.append(record.index)
            }
        }
        return matches
    }
}
