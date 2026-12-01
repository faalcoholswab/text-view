import ArchiveKit
import Foundation
import PDFKit
import ReaderCore
import TextEngine

enum HTMLDocumentLimits {
    static let maxBytes: UInt64 = 16 * 1_024 * 1_024

    static func validate(size: UInt64) throws {
        guard size > 0 else { throw FileImportError.emptyFile }
        guard size <= maxBytes else { throw FileImportError.htmlTooLarge }
    }
}

extension FileImportError {
    static func epubError(for error: Error) -> Error {
        switch error {
        case is CancellationError, is FileImportError:
            return error
        case let epubError as EPUBError:
            switch epubError {
            case .drmProtected: return Self.drmProtectedEPUB
            case .resourceTooLarge: return Self.epubLimitExceeded
            case let .archive(cause): return Self.epubError(for: cause)
            case let .read(cause): return Self.epubError(for: cause)
            default: return Self.damagedEPUB
            }
        case let archiveError as ArchiveOpenError:
            switch archiveError {
            case .encryptedArchive: return Self.drmProtectedEPUB
            case .entryCountLimitExceeded, .totalUncompressedLimitExceeded, .pathByteLimitExceeded,
                 .pathComponentLimitExceeded, .indexNameByteLimitExceeded, .entryTooLarge, .compressionRatioExceeded:
                return Self.epubLimitExceeded
            default: return Self.damagedEPUB
            }
        case let readError as ArchiveReadError:
            switch readError {
            case .outputLimitExceeded, .entryTooLarge, .compressionRatioExceeded:
                return Self.epubLimitExceeded
            default: return Self.damagedEPUB
            }
        default:
            return Self.damagedEPUB
        }
    }
}

/// Content checks for a staged copy; runs synchronously on the caller's background task.
enum ImportContentValidator {
    struct VerifiedContent: Sendable {
        let file: URL
        let identity: FileIdentity
        let digest: Data
        let coverJPEG: Data?
    }

    static func offWriter<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let worker = Task.detached(priority: .userInitiated, operation: operation)
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func verifyStaged(
        _ file: URL, format: BookFormat, expectedDigest: Data? = nil, changed: FileImportError
    ) throws -> VerifiedContent {
        try CoordinatedFileRead.read(file) { input, _ in
            guard LibraryPaths.isSameLocation(input, file) else { throw changed }
            let verified = try verifyReadable(
                input, format: format, expectedDigest: expectedDigest, changed: changed
            )
            // The journal expects the staged spelling, not the coordinator's equivalent URL.
            return VerifiedContent(file: file, identity: verified.identity, digest: verified.digest, coverJPEG: verified.coverJPEG)
        }
    }

    /// Caller owns coordination and, for externally picked URLs, the security scope.
    static func verifyReadable(
        _ input: URL, format: BookFormat, expectedDigest: Data? = nil, changed: FileImportError,
        extractCover: Bool = true
    ) throws -> VerifiedContent {
        try Task.checkCancellation()
        guard let before = try FileIdentity(of: input), before.size > 0 else { throw FileImportError.emptyFile }
        if format == .markdown, before.size > MarkdownDocumentLimits.maxBytes { throw FileImportError.markdownTooLarge }
        if format.convertsToEPUB, format != .markdown, before.size > ConvertedBookLimits.standard.maxInputBytes {
            throw FileImportError.documentLimitExceeded(format)
        }
        guard let digest = try FileDigest.sha256(at: input, byteCount: before.size),
              expectedDigest == nil || expectedDigest == digest,
              try FileIdentity(of: input) == before else { throw changed }
        let epub = try validate(input, format: format)
        let cover = extractCover ? epub.flatMap { CoverStore.makeJPEG(from: $0) } : nil
        try Task.checkCancellation()
        guard try FileIdentity(of: input) == before else { throw changed }
        return VerifiedContent(file: input, identity: before, digest: digest, coverJPEG: cover)
    }

    /// For a text format derived from type metadata rather than the file name: the first chunk (64 KiB),
    /// decoded with the reader's own encoding detection and decoder, must read as text. Binary data
    /// decodes into replacement characters and control characters; real text has almost none (tab,
    /// line feed, carriage return and form feed are ordinary text and not counted).
    static func validateInferredText(_ file: URL) async throws {
        let notText = FileImportError.failed(stage: .validate, detail: ImportFailureDetail(
            "파일 형식 정보는 텍스트 문서라고 되어 있지만 내용을 텍스트로 읽을 수 없어요. 텍스트 문서가 맞다면 파일 앱에서 이름 끝에 .txt를 붙인 뒤 다시 가져와 주세요."
        ))
        let sample: TextChunk
        do {
            let loader = try FileTextChunkLoader(fileURL: file)
            sample = try await loader.chunk(at: 0)
            guard !sample.text.isEmpty else { throw FileImportError.emptyFile }
        } catch let error as FileImportError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch TextLoadingError.decoderUnavailable {
            throw notText
        } catch {
            throw FileImportError.failed(stage: .validate, detail: ImportFailureDetail("임시 사본을 읽지 못했어요.", error: error))
        }
        var scalars = 0
        var suspicious = 0
        for scalar in sample.text.unicodeScalars {
            scalars += 1
            switch scalar.value {
            case 0x09, 0x0A, 0x0C, 0x0D: break
            case 0x00...0x1F, 0x7F...0x9F, 0xFFFD: suspicious += 1
            default: break
            }
        }
        // More than 2% replacement or control characters: not text in any encoding the reader knows.
        guard scalars > 0, suspicious * 50 <= scalars else { throw notText }
    }

    /// Returns an already validated EPUB package so the caller can extract its cover without reopening the ZIP.
    private static func validate(_ file: URL, format: BookFormat) throws -> EPUBPackage? {
        switch format {
        case .comicArchive: try validateComic(file)
        case .pdf: try validatePDF(file)
        case .epub: return try validateEPUB(file)
        case .html:
            guard let size = try LibraryPaths.regularSize(file) else { throw FileImportError.invalidFile }
            try HTMLDocumentLimits.validate(size: size)
        case .markdown:
            guard let size = try LibraryPaths.regularSize(file) else { throw FileImportError.invalidFile }
            guard size <= MarkdownDocumentLimits.maxBytes else { throw FileImportError.markdownTooLarge }
        case .fb2, .docx, .mobi:
            // The whole conversion runs once, so DRM, damage or an exceeded limit rejects the import.
            try autoreleasepool {
                do { try ConvertedBookEPUBWriter.validate(ConvertedBookStore.convertPackaged(file, format: format)) }
                catch { throw FileImportError.convertedBookError(for: error, format: format) }
            }
        case .plainText: break
        }
        return nil
    }

    private static func validateEPUB(_ file: URL) throws -> EPUBPackage {
        do {
            let package = try EPUBParser.open(fileURL: file)
            // Read even non-linear spine items; a bad stream or CRC in any chapter rejects the import.
            for chapter in package.chapters {
                try Task.checkCancellation()
                try autoreleasepool { _ = try package.chapterData(at: chapter.index) }
            }
            // Exactly the files the viewer would serve, under the viewer's caps; a file it never
            // serves (such as a BMP or a non-spine document) cannot make a valid book unreadable.
            var checkedPaths = Set(package.chapters.map(\.path))
            let cap = EPUBServePolicy.resourceCap(package.limits)
            for item in package.manifest {
                try Task.checkCancellation()
                let mimeType = EPUBMediaType.mimeType(forPath: item.path, declared: item.mediaType)
                guard EPUBServePolicy.servesResource(mimeType), checkedPaths.insert(item.path).inserted else { continue }
                do {
                    try autoreleasepool { _ = try package.resource(atPath: item.path, maxBytes: cap) }
                } catch EPUBError.resourceNotFound, EPUBError.unsafeResourcePath {
                    // A stale manifest entry or an intentionally unserved path (e.g. an obfuscated font) is not corruption.
                    continue
                }
            }
            return package
        } catch {
            throw FileImportError.epubError(for: error)
        }
    }

    private static func validateComic(_ file: URL) throws {
        #if canImport(libarchive)
        do {
            if let result = try LibArchiveReader.validateRAR5Comic(
                fileURL: file, limits: .comicBook, maxPageBytes: ComicImageDecoder.maxEntryBytes,
                canDecode: ComicImageDecoder.canDecode
            ) {
                switch result {
                case .readable: return
                case .noPages: throw FileImportError.comicWithoutImages
                case .unreadablePages: throw FileImportError.comicImagesUnreadable
                case .pageTooLarge: throw FileImportError.comicPageTooLarge
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ComicArchive.importError(for: error)
        }
        #endif
        let archive = try ComicArchive(fileURL: file, allowsDiskCache: false)
        var decoded = false
        // Display order is natural filename order; validation must follow archive order
        // so a solid codec can advance without restarting for out-of-order names.
        let pageIDs = Set(archive.pages.map(\.id))
        for entry in try archive.reader.listEntries() where pageIDs.contains(entry.id) {
            try Task.checkCancellation()
            try autoreleasepool {
                let data: Data
                do {
                    data = try archive.reader.readEntry(id: entry.id, maxOutputBytes: ComicImageDecoder.maxEntryBytes)
                } catch ArchiveReadError.outputLimitExceeded {
                    throw FileImportError.comicPageTooLarge
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ComicArchive.importError(for: error)
                }
                if !decoded { decoded = ComicImageDecoder.canDecode(data) }
            }
        }
        guard decoded else { throw FileImportError.comicImagesUnreadable }
    }

    private static func validatePDF(_ file: URL) throws {
        try autoreleasepool {
            guard let document = PDFDocument(url: file) else { throw FileImportError.damagedPDF }
            // PDFKit already tried the empty password; a locked document needs a real one.
            if document.isLocked { throw FileImportError.passwordProtectedPDF }
            guard document.pageCount > 0 else { throw FileImportError.emptyPDF }
        }
    }
}

enum RecoveryContentCheck {
    struct VerifiedFile: Sendable {
        let original: URL
        let originalIdentity: FileIdentity
        let content: ImportContentValidator.VerifiedContent

        fileprivate init(
            original: URL, originalIdentity: FileIdentity,
            content: ImportContentValidator.VerifiedContent
        ) {
            self.original = original
            self.originalIdentity = originalIdentity
            self.content = content
        }

        func discard() { ImportJournal.removeRegularFile(content.file) }
    }

    static func verify(_ book: Book) async throws -> VerifiedFile {
        try await snapshot(try BookFileAccess.managedURL(for: book), for: book)
    }

    static func snapshot(_ original: URL, for book: Book, expectedDigest: Data? = nil) async throws -> VerifiedFile {
        try await ImportContentValidator.offWriter {
            try verifySynchronously(original, for: book, expectedDigest: expectedDigest)
        }
    }

    private static func verifySynchronously(_ original: URL, for book: Book, expectedDigest: Data?) throws -> VerifiedFile {
        try Task.checkCancellation()
        let staging = try LibraryPaths.privateStaging(create: true)
        let staged = ImportJournal.stagingFile(for: UUID(), in: staging)
        let conflict = FileImportError.recoveryConflict(book.id)
        var copied = false
        defer { if copied { ImportJournal.removeRegularFile(staged) } }
        let originalIdentity = try CoordinatedFileRead.read(original) { input, _ in
            try Task.checkCancellation()
            guard input.standardizedFileURL == original.standardizedFileURL else { throw conflict }
            guard let before = try FileIdentity(of: input), before.size > 0 else {
                throw FileImportError.invalidFile
            }
            try StagingCopy.copy(input, to: staged, reportedSize: before.size, format: book.format)
            copied = true
            guard try FileIdentity(of: input) == before else { throw conflict }
            return before
        }
        // No journal is needed: until atomic replacement, the original is still recoverable.
        let content = try ImportContentValidator.verifyStaged(
            staged, format: book.format, expectedDigest: expectedDigest, changed: conflict
        )
        guard content.identity.size == originalIdentity.size else { throw conflict }
        copied = false
        return VerifiedFile(original: original, originalIdentity: originalIdentity, content: content)
    }
}

/// An opened comic archive with its naturally ordered image pages; entries are read on demand.
struct ComicArchive: Sendable {
    let reader: any ArchiveReading
    let pages: [ArchiveEntry]

    init(fileURL: URL, allowsDiskCache: Bool = true) throws {
        do {
            reader = try ArchiveOpener(fileURL: fileURL, allowsDiskCache: allowsDiskCache).open(limits: .comicBook)
            pages = try reader.imagePages()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.importError(for: error)
        }
        guard !pages.isEmpty else { throw FileImportError.comicWithoutImages }
    }

    static func importError(for error: Error) -> Error {
        switch error {
        case let error as FileImportError:
            return error
        case is CancellationError:
            return error
        case is ArchiveFormatError:
            return FileImportError.unsupportedArchive
        case let error as ArchiveOpenError:
            switch error {
            case .encryptedArchive:
                return FileImportError.encryptedArchive
            case .unsupportedArchive, .unsupportedEntryExtraField, .unsupportedEntryType:
                return FileImportError.unsupportedArchive
            case .entryCountLimitExceeded, .totalUncompressedLimitExceeded, .entryTooLarge, .compressionRatioExceeded,
                 .pathByteLimitExceeded, .pathComponentLimitExceeded, .indexNameByteLimitExceeded:
                return FileImportError.archiveLimitExceeded
            default:
                return FileImportError.damagedArchive
            }
        case let error as ArchiveReadError:
            switch error {
            case .entryTooLarge, .compressionRatioExceeded, .outputLimitExceeded:
                return FileImportError.archiveLimitExceeded
            case .entryNotFound, .entryIsNotFile:
                return FileImportError.comicImagesUnreadable
            case .unsupportedCompressionMethod, .unsupportedEntryExtraField:
                return FileImportError.unsupportedArchive
            default:
                return FileImportError.damagedArchive
            }
        default:
            return FileImportError.damagedArchive
        }
    }
}
