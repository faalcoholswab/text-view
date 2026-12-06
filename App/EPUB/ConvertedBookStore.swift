import ArchiveKit
import Foundation
import ReaderCore
import TextEngine

extension BookFormat {
    var convertsToEPUB: Bool {
        switch self {
        case .markdown, .fb2, .docx, .mobi: return true
        case .plainText, .pdf, .epub, .comicArchive, .html: return false
        }
    }
}

enum MarkdownDocumentLimits {
    static let maxBytes = UInt64(MarkdownLimits.standard.maxSourceBytes)
}

enum PublicBookCacheFence {
    struct Reservation {
        fileprivate let id: UUID
        fileprivate let bookIDs: Set<UUID>
    }

    private static let lock = NSLock()
    private static var reservations: [UUID: Set<UUID>] = [:]

    static func reserve(bookIDs: Set<UUID>) -> Reservation {
        let reservation = Reservation(id: UUID(), bookIDs: bookIDs)
        lock.withLock {
            for bookID in bookIDs { reservations[bookID, default: []].insert(reservation.id) }
        }
        return reservation
    }

    static func release(_ reservation: Reservation) {
        lock.withLock {
            for bookID in reservation.bookIDs {
                reservations[bookID]?.remove(reservation.id)
                if reservations[bookID]?.isEmpty == true { reservations[bookID] = nil }
            }
        }
    }

    static func allowsPublication(for bookID: UUID) -> Bool {
        lock.withLock { reservations[bookID] == nil }
    }
}

enum ConvertedBookStore {
    // Bump when any ArchiveKit or TextEngine converter output changes so cached packages are rebuilt.
    static let converterVersion = 3
    static let directoryName = "ConvertedBooks"
    private static let maxCacheBytes: UInt64 = 1_024 * 1_024 * 1_024
    private static let maxCachedBooks = 64
    private static let diskLock = NSLock()

    static func open(for file: URL, size: UInt64, book: Book) async throws -> EPUBPackage {
        let format = book.format
        do {
            try Task.checkCancellation()
            guard size <= (format == .markdown ? MarkdownDocumentLimits.maxBytes : ConvertedBookLimits.standard.maxInputBytes) else {
                throw format == .markdown ? FileImportError.markdownTooLarge : FileImportError.documentLimitExceeded(format)
            }
            guard let before = try FileIdentity(of: file), before.size == size else { throw PageReaderError.fileUnavailable }
            let encoding = book.preferredEncodingID.flatMap(TextEncodingKind.init(rawValue:))
            if book.isSecretVault {
                let converted = try await convert(file, size: size, format: format, title: book.title, encodingOverride: encoding)
                try Task.checkCancellation()
                guard try FileIdentity(of: file) == before else { throw PageReaderError.fileUnavailable }
                return try ConvertedBookEPUBWriter.openInMemory(converted)
            }

            guard PublicBookCacheFence.allowsPublication(for: book.id) else { throw CancellationError() }
            guard let digest = try FileDigest.sha256(at: file, byteCount: size),
                  try FileIdentity(of: file) == before else { throw PageReaderError.fileUnavailable }
            let directory = try cacheDirectory()
            let url = cacheURL(directory: directory, bookID: book.id, digest: digest, format: format, encodingOverride: encoding)
            if let cached = try cachedPackage(at: url, bookID: book.id) { return cached }
            let converted = try await convert(file, size: size, format: format, title: book.title, encodingOverride: encoding)
            let staging = directory.appendingPathComponent(".\(book.id.uuidString)-\(UUID().uuidString).staging", isDirectory: true)
            try diskLock.withLock {
                try checkPublication(bookID: book.id, source: file, identity: before)
                _ = try cacheDirectory()
                try FileManager.default.createDirectory(
                    at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete]
                )
            }
            defer { try? CacheDiskPath.removeIfPresent(staging, as: .directory) }
            let staged = staging.appendingPathComponent("book.pending")
            try await ConvertedBookEPUBWriter.write(converted, to: staged)
            guard try CacheDiskPath.exists(staged, as: .regularFile) else { throw PageReaderError.fileUnavailable }
            try protect(staged)
            let package = try validatedPackage(at: staged)
            return try diskLock.withLock {
                try checkPublication(bookID: book.id, source: file, identity: before)
                guard try CacheDiskPath.exists(staged, as: .regularFile) else { throw PageReaderError.fileUnavailable }
                try CacheDiskPath.removeIfPresent(url, as: .regularFile)
                try FileManager.default.moveItem(at: staged, to: url)
                prune(keeping: url, in: directory)
                return package
            }
        } catch {
            throw FileImportError.convertedBookError(for: error, format: format)
        }
    }

    private static func checkPublication(bookID: UUID, source: URL, identity: FileIdentity) throws {
        try Task.checkCancellation()
        guard PublicBookCacheFence.allowsPublication(for: bookID) else { throw CancellationError() }
        guard try FileIdentity(of: source) == identity else { throw PageReaderError.fileUnavailable }
    }

    private static func cachedPackage(at url: URL, bookID: UUID) throws -> EPUBPackage? {
        try diskLock.withLock {
            guard PublicBookCacheFence.allowsPublication(for: bookID) else { throw CancellationError() }
            guard try CacheDiskPath.exists(url, as: .regularFile) else { return nil }
            do {
                // Validate the same open ZIP the reader will use, not a remembered pathname.
                let package = try validatedPackage(at: url)
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                return package
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                ImportJournal.removeRegularFile(url)
                return nil
            }
        }
    }

    private static func validatedPackage(at url: URL) throws -> EPUBPackage {
        let package = try EPUBParser.open(fileURL: url)
        for chapter in package.chapters {
            try Task.checkCancellation()
            try autoreleasepool { _ = try package.chapterData(at: chapter.index) }
        }
        for resource in package.manifest where EPUBServePolicy.servesResource(resource.mediaType) {
            try Task.checkCancellation()
            try autoreleasepool { _ = try package.resource(atPath: resource.path) }
        }
        return package
    }

    static func convert(
        _ file: URL, size: UInt64, format: BookFormat, title: String, encodingOverride: TextEncodingKind?
    ) async throws -> ConvertedBook {
        if format == .markdown {
            guard size <= MarkdownDocumentLimits.maxBytes else { throw FileImportError.markdownTooLarge }
            let text = try await HTMLBookDocument.decode(file, encodingOverride: encodingOverride)
            try Task.checkCancellation()
            do {
                return try markdownBook(text, title: title)
            } catch {
                throw FileImportError.convertedBookError(for: error, format: format)
            }
        }
        return try convertPackaged(file, format: format)
    }

    static func convertPackaged(_ file: URL, format: BookFormat) throws -> ConvertedBook {
        do {
            switch format {
            case .fb2: return try FB2Parser.convert(fileURL: file)
            case .docx: return try DOCXParser.convert(fileURL: file)
            case .mobi: return try MOBIParser.convert(fileURL: file)
            case .plainText, .pdf, .epub, .comicArchive, .html, .markdown:
                throw ConvertedBookError.notRecognized
            }
        } catch {
            throw FileImportError.convertedBookError(for: error, format: format)
        }
    }

    static func markdownBook(_ text: String, title: String) throws -> ConvertedBook {
        let document = try MarkdownRenderer.render(text, chapterFileName: ConvertedBook.chapterFileName)
        let topLevel = document.headings.map(\.level).min() ?? 1
        return ConvertedBook(
            title: document.title ?? title,
            chapters: document.chapters.map { ConvertedBook.Chapter(title: $0.title, body: $0.body) },
            toc: document.headings.map {
                ConvertedBook.TOCEntry(title: $0.title, depth: $0.level - topLevel, chapterIndex: $0.chapterIndex, fragment: $0.fragment)
            },
            stylesheet: MarkdownRenderer.stylesheet
        )
    }

    static func coverImageData(for file: URL, size: UInt64, format: BookFormat, maxBytes: UInt64) -> Data? {
        guard format == .fb2 || format == .mobi, !Task.isCancelled else { return nil }
        if let digest = try? FileDigest.sha256(at: file, byteCount: size), let directory = try? cacheDirectory(create: false) {
            let suffix = cacheName(digest: digest, format: format, encodingOverride: nil)
            let url = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
                .first { $0.lastPathComponent.hasSuffix("-" + suffix) }
            if let url, let package = try? EPUBParser.open(fileURL: url), let cover = try? package.coverImage(),
               UInt64(cover.data.count) <= maxBytes {
                return cover.data
            }
        }
        guard !Task.isCancelled, let book = try? convertPackaged(file, format: format),
              let path = book.coverPath, let cover = book.resources.first(where: { $0.path == path }),
              UInt64(cover.data.count) <= maxBytes else { return nil }
        return cover.data
    }

    static func removePublicCopies(for books: [Book]) throws {
        let converted = books.filter { $0.format.convertsToEPUB }
        let prefixes = Set(converted.map { $0.id.uuidString.lowercased() + "-" })
        let hashes = Set(converted.compactMap(\.contentSHA256).map { $0.lowercased() })
        guard !prefixes.isEmpty else { return }
        try diskLock.withLock {
            let directory = try cacheDirectory(create: false)
            guard try CacheDiskPath.exists(directory, as: .directory) else { return }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            var failure: Error?
            for file in files {
                let name = file.lastPathComponent.lowercased()
                let owner = String((name.first == "." ? name.dropFirst() : name[...]).prefix(37))
                let kind: CacheDiskPath.Kind
                switch file.pathExtension.lowercased() {
                case "staging" where name.first == "." && prefixes.contains(owner):
                    kind = .directory
                case "epub", "pending":
                    let digest = name.first == "." ? "" : String(name.dropFirst(37).prefix(64))
                    guard prefixes.contains(owner) || hashes.contains(digest) || hashes.contains(String(name.prefix(64)))
                    else { continue }
                    kind = .regularFile
                case "tmp" where name.hasPrefix(".archivekit-"):
                    kind = .regularFile
                default:
                    continue
                }
                do { try CacheDiskPath.removeIfPresent(file, as: kind) }
                catch { if failure == nil { failure = error } }
            }
            if let failure { throw failure }
        }
    }

    static func clearCache() throws {
        try diskLock.withLock {
            let manager = FileManager.default
            let entries: [URL]
            do {
                let directory = try cacheDirectory(create: false)
                entries = try manager.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                )
            } catch let error as NSError where LibraryPaths.isMissing(error) {
                return
            }
            var failure: Error?
            for entry in entries where entry.pathExtension == "epub" {
                do {
                    guard try LibraryPaths.regularSize(entry) != nil else { continue }
                    try manager.removeItem(at: entry)
                } catch let error as NSError where LibraryPaths.isMissing(error) {
                    continue
                } catch {
                    failure = error
                }
            }
            if let failure { throw failure }
        }
    }

    private static func cacheURL(
        directory: URL, bookID: UUID, digest: Data, format: BookFormat, encodingOverride: TextEncodingKind?
    ) -> URL {
        directory.appendingPathComponent(bookID.uuidString + "-" + cacheName(
            digest: digest, format: format, encodingOverride: encodingOverride
        ))
    }

    private static func cacheName(digest: Data, format: BookFormat, encodingOverride: TextEncodingKind?) -> String {
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let encoding = format == .markdown ? (encodingOverride.map { "-" + $0.rawValue } ?? "") : ""
        return "\(hex)-\(format.rawValue)\(encoding)-v\(converterVersion).epub"
    }

    private static func protect(_ url: URL) throws {
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    }

    private static func cacheDirectory(create: Bool = true) throws -> URL {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileReadUnknown)
        }
        let directory = caches.appendingPathComponent(directoryName, isDirectory: true)
        let exists = try CacheDiskPath.exists(directory, as: .directory)
        if create {
            if !exists {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete]
                )
                guard try CacheDiskPath.exists(directory, as: .directory) else { throw FileImportError.invalidFile }
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = directory
            try? excluded.setResourceValues(values)
        }
        return directory
    }

    private static func prune(keeping kept: URL, in directory: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var packages: [(url: URL, date: Date, size: UInt64)] = []
        for file in files where file.pathExtension == "epub" {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            packages.append((file, values.contentModificationDate ?? .distantPast, UInt64(values.fileSize ?? 0)))
        }
        packages.sort { $0.date < $1.date }
        var total = packages.reduce(UInt64(0)) { $0 + $1.size }
        var count = packages.count
        for package in packages where total > maxCacheBytes || count > maxCachedBooks {
            guard package.url.lastPathComponent != kept.lastPathComponent else { continue }
            guard (try? FileManager.default.removeItem(at: package.url)) != nil else { continue }
            total -= package.size
            count -= 1
        }
    }
}

extension FileImportError {
    static func convertedBookError(for error: Error, format: BookFormat) -> Error {
        switch error {
        case is CancellationError, is FileImportError, is PageReaderError:
            return error
        case let converted as ConvertedBookError:
            switch converted {
            case .drmProtected: return FileImportError.drmProtectedDocument
            case let .unsupported(feature): return FileImportError.unsupportedDocument(format, feature)
            case .limitExceeded: return FileImportError.documentLimitExceeded(format)
            case .empty: return FileImportError.emptyFile
            case .notRecognized, .damaged: return FileImportError.damagedDocument(format)
            }
        case is MarkdownError:
            return FileImportError.markdownTooLarge
        case is ZipArchiveWriter.WriteError:
            return FileImportError.couldNotCopy
        case let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError:
            return FileImportError.insufficientStorage
        default:
            return FileImportError.damagedDocument(format)
        }
    }
}
