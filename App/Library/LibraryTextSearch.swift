import ArchiveKit
import Foundation
import PDFKit
import ReaderCore
import TextEngine

enum LibraryTextSearchTarget: Sendable {
    case text(UInt64)
    case chapter(Int, EPUBScrollTarget)
    case pdf(PDFSearchLocation)
}

struct LibraryTextSearchMatch: Identifiable, Sendable {
    let id = UUID()
    let book: Book
    let file: FileIdentity
    let target: LibraryTextSearchTarget
    let label: String
    let snippet: SearchExcerpt
}

@MainActor
final class LibraryTextSearchIndex {
    struct Entry: Sendable {
        let book: Book
        let file: FileIdentity
        let limit: Int
        let matches: [LibraryTextSearchMatch]

        func reusable(for current: Book, file identity: FileIdentity, remaining: Int) -> Bool {
            book == current && file == identity &&
                (limit == remaining || (matches.count < limit && matches.count < remaining))
        }
    }

    private var term = ""
    private var entries: [UUID: Entry] = [:]

    func begin(_ query: String) -> [UUID: Entry] {
        let previous = term.utf8.elementsEqual(query.utf8) ? entries : [:]
        term = query
        entries = [:]
        return previous
    }

    func record(_ entry: Entry) {
        let book = entry.book
        guard !book.isSecretVault, book.storageMode == .copied, book.format != .html else { return }
        entries[book.id] = entry
    }
}

enum LibraryTextSearch {
    static let limit = TextSearchEngine.defaultMaxResults

    static func search(
        _ query: String, book: Book, store: LibraryStoreActor, remaining: Int,
        authorization: VaultAuthorization?, previous: LibraryTextSearchIndex.Entry?
    ) async throws -> LibraryTextSearchIndex.Entry {
        let checkpoint: @Sendable () async throws -> Void = {
            try await waitForPower()
            try authorize(book, using: authorization)
        }
        try await checkpoint()
        let access = book.storageMode == .linked ? try await BookFileAccess.openLocalForSearch(book, in: store) : nil
        defer { withExtendedLifetime(access) {} }
        try authorize(book, using: authorization)
        let selection = ReadingSelection(book: book, progress: nil, fileAccess: access)
        let (url, size) = try PageReaderFile.locate(selection)
        guard let file = try FileIdentity(of: url), file.size == size else { throw PageReaderError.fileUnavailable }
        if let previous, previous.reusable(for: book, file: file, remaining: remaining) { return previous }
        let encoding = book.preferredEncodingID.flatMap(TextEncodingKind.init(rawValue:))
        let known = LibrarySearchSignatureStore.load(for: book, file: file)
        let scalars = LibrarySearchSignatureStore.covers(book) ? try signatureScalars(for: query, format: book.format) : []
        if let known, !known.mayContain(scalars) {
            return .init(book: book, file: file, limit: remaining, matches: [])
        }
        // Engines return without reading the book when nothing of the query is left after folding.
        let recorder = known == nil && !scalars.isEmpty ? SignatureRecorder() : nil
        let hits: [ReaderSearchHit<LibraryTextSearchTarget>]
        switch book.format {
        case .plainText:
            let result = try await TextSearchEngine.search(
                fileURL: url, query: query, encodingOverride: encoding, maxResults: remaining,
                recordsSignature: recorder != nil, beforeChunk: checkpoint
            )
            recorder?.signature = result.signature
            hits = result.matches.enumerated().map { index, match in
                ReaderSearchHit(id: index, location: .text(match.byteOffset),
                                label: String(localized: "\(match.lineNumber)번째 줄"),
                                snippet: SearchExcerpt(match.snippet, match: match.matchRange))
            }
        case .html:
            if size <= UInt64(SharedInboxFormat.maximumWebBookmarkBytes),
               let data = SharedEcosystemStore.readRegularFile(url, maximumBytes: SharedInboxFormat.maximumWebBookmarkBytes),
               await SharedWebLinkOriginStore.matches(book.id, data: data),
               SharedInboxManifest.webBookmarkURL(in: data) != nil {
                return .init(book: book, file: file, limit: remaining, matches: [])
            }
            let markup = try await HTMLBookDocument.decode(url, encodingOverride: encoding, beforeChunk: checkpoint)
            try await checkpoint()
            let results = try EPUBSearchEngine.search(
                query, chapterCount: 1, chapterTitle: { _ in book.title },
                chapterText: { _ in try EPUBTextExtractor.plainText(fromMarkup: markup, maxCharacters: .max) },
                maxResults: remaining
            )
            hits = chapterHits(results, query: query, limit: remaining, label: { _ in "" })
        case .epub:
            let package = try EPUBParser.open(fileURL: url)
            let results = try await EPUBSearchEngine.search(
                query, in: package, maxResults: remaining, didReadChapter: recorder?.record
            ) { _ in
                try await checkpoint()
            }
            if results.count < remaining { recorder?.finish() }
            hits = chapterHits(results, query: query, limit: remaining) { result in
                package.chapters[result.chapterIndex].title ?? String(localized: "\(result.chapterIndex + 1)번째 장")
            }
        case .markdown, .mobi, .fb2, .docx:
            let source = try await convertedSource(url, size: size, format: book.format, encoding: encoding, checkpoint: checkpoint)
            let results = try await EPUBSearchEngine.search(
                query, in: source, maxResults: remaining, didReadChapter: recorder?.record
            ) { _ in
                try await checkpoint()
            }
            if results.count < remaining { recorder?.finish() }
            hits = chapterHits(results, query: query, limit: remaining, label: \.chapterTitle)
        case .pdf:
            hits = try await pdfHits(query, url: url, limit: remaining, recorder: recorder, checkpoint: checkpoint)
        case .comicArchive:
            return .init(book: book, file: file, limit: remaining, matches: [])
        }
        try Task.checkCancellation()
        try authorize(book, using: authorization)
        guard try FileIdentity(of: url) == file else { throw PageReaderError.fileUnavailable }
        if let signature = recorder?.signature {
            LibrarySearchSignatureStore.save(signature, for: book, file: file, at: url)
        }
        let matches = hits.map {
            LibraryTextSearchMatch(book: book, file: file, target: $0.location, label: $0.label, snippet: $0.snippet)
        }
        return .init(book: book, file: file, limit: remaining, matches: matches)
    }

    private final class SignatureRecorder {
        var builder: SearchSignature.Builder? = SearchSignature.Builder()
        var signature: SearchSignature?

        func record(_ foldedChapter: String) {
            builder?.append(utf16Of: foldedChapter)
            builder?.endSection()
        }

        func finish() { signature = builder?.finish() }
    }

    private static func signatureScalars(for query: String, format: BookFormat) throws -> [UInt32] {
        switch format {
        case .plainText: return TextSearchEngine.signatureScalars(for: query)
        case .pdf: return try PDFSearchMatcher(query: query).signatureScalars
        case .epub, .markdown, .mobi, .fb2, .docx, .html, .comicArchive:
            return SearchSignature.scalars(inUTF16Of: try EPUBSearchEngine.foldedQuery(query))
        }
    }

    private static func convertedSource(
        _ url: URL, size: UInt64, format: BookFormat, encoding: TextEncodingKind?,
        checkpoint: @escaping @Sendable () async throws -> Void
    ) async throws -> ConvertedChapterSource {
        try await checkpoint()
        switch format {
        case .markdown:
            guard size <= MarkdownDocumentLimits.maxBytes else { throw FileImportError.markdownTooLarge }
            let markdown = try await HTMLBookDocument.decode(url, encodingOverride: encoding, beforeChunk: checkpoint)
            try await checkpoint()
            let next = try MarkdownRenderer.chapterSource(markdown, chapterFileName: ConvertedBook.chapterFileName)
            return ConvertedChapterSource(next: {
                try next().map { ConvertedBook.Chapter(title: $0.title, body: $0.body) }
            })
        case .mobi: return try await MOBIParser.chapterSource(fileURL: url, checkpoint: checkpoint)
        case .fb2: return try await FB2Parser.chapterSource(fileURL: url, checkpoint: checkpoint)
        case .docx: return try await DOCXParser.chapterSource(fileURL: url, checkpoint: checkpoint)
        case .epub, .plainText, .pdf, .html, .comicArchive: throw ConvertedBookError.notRecognized
        }
    }

    static func authorize(_ book: Book, using authorization: VaultAuthorization?) throws {
        guard book.isSecretVault else { return }
        guard let authorization else { throw LibraryOrganizationError.vaultLocked }
        try authorization.check()
    }

    static func verify(_ selection: ReadingSelection, file: FileIdentity) async throws {
        let (url, _) = try PageReaderFile.locate(selection)
        guard try FileIdentity(of: url) == file else { throw PageReaderError.fileUnavailable }
    }

    private static func chapterHits(
        _ results: [EPUBSearchResult], query: String, limit: Int, label: (EPUBSearchResult) -> String
    ) -> [ReaderSearchHit<LibraryTextSearchTarget>] {
        let counts = Dictionary(grouping: results, by: \.chapterIndex).mapValues(\.count)
        let cappedChapter = results.count == limit ? results.last?.chapterIndex : nil
        return results.map { result in
            let target = EPUBScrollTarget.text(
                query: query, occurrence: result.occurrenceIndex,
                expectedCount: result.chapterIndex == cappedChapter ? nil : counts[result.chapterIndex]
            )
            return ReaderSearchHit(id: result.id, location: .chapter(result.chapterIndex, target),
                                   label: label(result),
                                   snippet: SearchExcerpt(result.snippet, match: result.matchRange))
        }
    }

    private static func pdfHits(
        _ query: String, url: URL, limit: Int, recorder: SignatureRecorder?,
        checkpoint: @Sendable () async throws -> Void
    ) async throws -> [ReaderSearchHit<LibraryTextSearchTarget>] {
        let matcher = try PDFSearchMatcher(query: query)
        var pdf: PDFDocument?
        func open() throws -> PDFDocument {
            if let pdf { return pdf }
            guard let document = PDFDocument(url: url), !document.isLocked else {
                throw PageReaderError.fileUnavailable
            }
            pdf = document
            return document
        }

        let totalPages = try autoreleasepool { try open().pageCount }
        var hits: [ReaderSearchHit<LibraryTextSearchTarget>] = []
        var builder = recorder?.builder
        var isComplete = true
        for pageIndex in 0..<totalPages {
            try await checkpoint()
            if pageIndex > 0, pageIndex.isMultiple(of: 120) { pdf = nil }
            try autoreleasepool {
                guard let page = try open().page(at: pageIndex) else {
                    isComplete = false
                    return
                }
                guard let text = page.string else { return }
                let matches = try matcher.matches(in: text, maxResults: limit - hits.count, recordingInto: &builder)
                if matches.isTruncated { isComplete = false }
                for range in matches.ranges {
                    hits.append(ReaderSearchHit(
                        id: hits.count, location: .pdf(PDFSearchLocation(pageIndex: pageIndex, range: range)),
                        label: String(localized: "\(pageIndex + 1)쪽"), snippet: SearchExcerpt(page: text, match: range)
                    ))
                }
            }
            if hits.count == limit { return hits }
        }
        if isComplete { recorder?.signature = builder?.finish() }
        return hits
    }

    private static func waitForPower() async throws {
        if ReaderPowerPolicy.current.reduced { try await Task.sleep(for: .milliseconds(40)) }
        while ReaderPowerPolicy.current.critical { try await Task.sleep(for: .milliseconds(400)) }
        try Task.checkCancellation()
    }
}

extension Book {
    func hasSameLibrarySearchSource(as other: Book) -> Bool {
        id == other.id && format == other.format && relativePath == other.relativePath &&
            storageMode == other.storageMode && isSecretVault == other.isSecretVault &&
            preferredEncodingID == other.preferredEncodingID &&
            fileSizeBytes == other.fileSizeBytes && contentSHA256 == other.contentSHA256
    }
}
