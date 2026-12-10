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
            case .unreadableFile: return Self.couldNotCopy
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
        guard scalars > 0, suspicious * 50 <= scalars else { throw notText }
    }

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
            for chapter in package.chapters {
                try Task.checkCancellation()
                try autoreleasepool { _ = try package.chapterData(at: chapter.index) }
            }
            var checkedPaths = Set(package.chapters.map(\.path))
            let cap = EPUBServePolicy.resourceCap(package.limits)
            for item in package.manifest {
                try Task.checkCancellation()
                let mimeType = EPUBMediaType.mimeType(forPath: item.path, declared: item.mediaType)
                guard EPUBServePolicy.servesResource(mimeType), checkedPaths.insert(item.path).inserted else { continue }
                do {
                    try autoreleasepool { _ = try package.resource(atPath: item.path, maxBytes: cap) }
                } catch EPUBError.resourceNotFound, EPUBError.unsafeResourcePath {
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
        private let transaction: UUID

        fileprivate init(
            original: URL, originalIdentity: FileIdentity,
            content: ImportContentValidator.VerifiedContent, transaction: UUID
        ) {
            self.original = original
            self.originalIdentity = originalIdentity
            self.content = content
            self.transaction = transaction
        }

        /// Call once the snapshot is saved or abandoned; until then replay cleanup keeps its staged copy.
        func discard() {
            ImportJournal.removeRegularFile(content.file)
            ImportTransactions.end(transaction)
        }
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
        let transaction = ImportTransactions.begin()
        let staged = ImportJournal.stagingFile(for: transaction, in: staging)
        let conflict = FileImportError.recoveryConflict(book.id)
        var copied = false
        var handedOff = false
        defer {
            if !handedOff {
                if copied { ImportJournal.removeRegularFile(staged) }
                ImportTransactions.end(transaction)
            }
        }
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
        let content = try ImportContentValidator.verifyStaged(
            staged, format: book.format, expectedDigest: expectedDigest, changed: conflict
        )
        guard content.identity.size == originalIdentity.size else { throw conflict }
        handedOff = true
        return VerifiedFile(
            original: original, originalIdentity: originalIdentity, content: content, transaction: transaction
        )
    }
}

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
            case .unreadableFile:
                return FileImportError.couldNotCopy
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
