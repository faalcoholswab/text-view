import ArchiveKit
import Darwin
import Foundation
import MonetizationKit
import OSLog
import os
import ReaderCore
import UniformTypeIdentifiers

enum LibraryPaths {
    static func documents(create: Bool) throws -> URL {
        try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
    }

    static func directory(create: Bool) throws -> URL {
        let documents = try Self.documents(create: create)
        let library = documents.appendingPathComponent("Library", isDirectory: true)
        guard library.resolvingSymlinksInPath().path == library.path else { throw FileImportError.invalidFile }
        if create { try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true) }
        return library
    }

    static func incoming(create: Bool) throws -> URL {
        let directory = try directory(create: create).appendingPathComponent(".incoming", isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw FileImportError.invalidFile }
        if create { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return directory
    }

    static func privateStaging(create: Bool) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
        let directory = support.appendingPathComponent("LibraryImportStaging", isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw FileImportError.invalidFile }
        if create { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return directory
    }

    static func regularSize(_ url: URL) throws -> UInt64? {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
                return nil
            }
            return UInt64(clamping: size)
        } catch let error as NSError where isMissing(error) {
            return nil
        }
    }

    static func isMissing(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
    }

    static func itemExists(_ url: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return true
        } catch let error as NSError where isMissing(error) {
            return false
        }
    }

    /// A coordinator may hand back another spelling of the same path (e.g. `/private/var` vs `/var`).
    static func isSameLocation(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL == rhs.standardizedFileURL ||
            lhs.resolvingSymlinksInPath().standardizedFileURL.path == rhs.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func secretDirectory(create: Bool) throws -> URL {
        // The public library is exposed through Files. Its private tier belongs in Application Support.
        guard let location = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw FileImportError.invalidFile
        }
        let support = location.resolvingSymlinksInPath().standardizedFileURL
        let secret = support.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(".secret", isDirectory: true)
        guard secret.resolvingSymlinksInPath().path == secret.path else { throw FileImportError.invalidFile }
        if create {
            try FileManager.default.createDirectory(
                at: secret, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete]
            )
        }
        return secret
    }
}

extension BookFormat {
    static let importableExtensions = Self.allCases.flatMap(\.fileExtensions)

    /// Matches a lowercase extension exactly, as stored in library file names and journals.
    init?(importableExtension name: String) {
        guard Self.importableExtensions.contains(name), let format = BookFormat(fileExtension: name) else { return nil }
        self = format
    }

    /// Whether a library file with extension `name` can hold a book of this format. Markdown files
    /// imported before Phase 3 are plain-text books stored as `.md` / `.markdown`.
    func acceptsStoredExtension(_ name: String) -> Bool {
        let stored = BookFormat(importableExtension: name)
        return stored == self || (self == .plainText && stored == .markdown)
    }
}

// Only fixed source messages are keys; do not look up interpolated diagnostic text.
private func localizedImportMessage(_ source: String) -> String {
    Bundle.main.localizedString(forKey: source, value: source, table: nil)
}

/// Where an import failed, shown to the user next to the OS error so a report is diagnosable.
enum ImportStage: Sendable {
    case access, download, copy, validate, save

    var title: String {
        switch self {
        case .access: return "파일 열기"
        case .download: return "iCloud 내려받기"
        case .copy: return "앱 저장소로 복사"
        case .validate: return "내용 확인"
        case .save: return "서재에 저장"
        }
    }
}

/// A user-facing reason plus the underlying OS error (domain, code, description).
struct ImportFailureDetail: Sendable {
    private let sourceReason: String
    private let causes: [(label: String?, error: Error)]

    init(_ reason: String, error: Error? = nil) {
        sourceReason = reason
        causes = error.map { [(nil, $0)] } ?? []
    }

    /// Keeps every error of a multi-step failure (e.g. a refused coordinated read and the direct read after it).
    init(_ reason: String, errors: [(label: String, error: Error)]) {
        sourceReason = reason
        causes = errors.map { ($0.label, $0.error) }
    }

    func reason(localized: Bool) -> String {
        localized ? localizedImportMessage(sourceReason) : sourceReason
    }

    func underlying(localized: Bool) -> String? {
        guard !causes.isEmpty else { return nil }
        return causes.map { cause in
            let summary = Self.summary(cause.error, localized: localized)
            guard let label = cause.label else { return summary }
            return "\(localized ? localizedImportMessage(label) : label): \(summary)"
        }.joined(separator: " / ")
    }

    static func summary(_ error: Error, localized: Bool = false) -> String {
        if case let FileImportError.failed(_, detail) = error {
            let reason = detail.reason(localized: localized)
            return detail.underlying(localized: localized).map { "\(reason) (\($0))" } ?? reason
        }
        let ns = error as NSError
        var text = diagnostic(error, bridged: ns, localized: localized)
        if let cause = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            text += " / \(diagnostic(cause, bridged: cause as NSError, localized: localized))"
        }
        return text
    }

    private static func diagnostic(_ error: Error, bridged: NSError, localized: Bool) -> String {
        // Keep the original Swift error for app-owned descriptions; NSError's description
        // already reflects the app language by the time it is read.
        let description: String
        if !localized, let storeError = error as? LibraryStoreError {
            description = storeError.wireDescription
        } else if !localized, let importError = error as? FileImportError {
            description = importError.wireDescription
        } else {
            description = bridged.localizedDescription
        }
        return "\(bridged.domain) \(bridged.code): \(description)"
    }
}

enum FileImportError: LocalizedError {
    case unsupported, invalidFile, emptyFile, couldNotCopy, couldNotSave, alreadyPresent
    case insufficientStorage
    case recoveryConflict(UUID)
    case unsupportedArchive, comicWithoutImages, comicImagesUnreadable, damagedArchive, archiveLimitExceeded, encryptedArchive
    case comicPageTooLarge
    case damagedPDF, passwordProtectedPDF, emptyPDF
    case drmProtectedEPUB, damagedEPUB, epubLimitExceeded, htmlTooLarge
    case drmProtectedDocument, markdownTooLarge
    case damagedDocument(BookFormat), documentLimitExceeded(BookFormat), unsupportedDocument(BookFormat, String)
    case formatMismatch(expected: BookFormat)
    case folderUnsupported
    case unknownType
    case failed(stage: ImportStage, detail: ImportFailureDetail)
    /// A new book needs Pro (a Pro-only format, or a linked original); existing books are unaffected.
    case requiresPro(ProFeature, extensionName: String)

    var errorDescription: String? { description(localized: true) }

    /// The browser receives legacy Korean app text, regardless of the app language.
    var wireDescription: String { description(localized: false) }

    private func description(localized: Bool) -> String {
        func message(_ source: String) -> String { localized ? localizedImportMessage(source) : source }
        switch self {
        case let .requiresPro(feature, extensionName):
            switch feature {
            case .openInPlace:
                return message("원본 연결로 가져오기는 Pro 기능이에요. 복사해서 가져오면 무료로 추가할 수 있어요. 이미 서재에 있는 책은 그대로 읽을 수 있어요.")
            default:
                let format = extensionName.uppercased()
                return localized
                    ? String(localized: "\(format) 파일을 새로 가져오는 건 Pro 기능이에요. TXT, EPUB, PDF, HTML, CBZ·ZIP은 무료로 가져올 수 있고, 이미 서재에 있는 책은 그대로 읽을 수 있어요.")
                    : "\(format) 파일을 새로 가져오는 건 Pro 기능이에요. TXT, EPUB, PDF, HTML, CBZ·ZIP은 무료로 가져올 수 있고, 이미 서재에 있는 책은 그대로 읽을 수 있어요."
            }
        case .folderUnsupported: return message("폴더는 가져올 수 없어요. 폴더 안의 파일을 선택해 주세요.")
        case .unknownType:
            return message("파일 이름에 확장자가 없고 파일 형식 정보도 없어 어떤 문서인지 알 수 없어요. 파일 앱에서 이름 끝에 .txt, .epub, .pdf, .cbz 같은 확장자를 붙인 뒤 다시 가져와 주세요.")
        case let .failed(stage, detail):
            let cause = detail.underlying(localized: localized).map { "\n(\($0))" } ?? ""
            let reason = detail.reason(localized: localized)
            return localized
                ? String(localized: "‘\(localizedImportMessage(stage.title))’ 단계에서 실패했어요. \(reason)\(cause)")
                : "‘\(stage.title)’ 단계에서 실패했어요. \(reason)\(cause)"
        case let .formatMismatch(expected):
            return localized
                ? String(localized: "원래 문서와 같은 형식(\(expected.localizedDisplayName))의 파일로만 다시 가져올 수 있어요.")
                : "원래 문서와 같은 형식(\(expected.displayName))의 파일로만 다시 가져올 수 있어요."
        case .unsupported:
            return message("텍스트(.txt, .text, .smi), Markdown(.md, .markdown), 만화(.cbz, .zip, .cbr, .rar, .cb7, .7z), PDF(.pdf), EPUB(.epub), HTML(.html, .htm), FB2(.fb2), Word(.docx), Kindle(.mobi, .azw3, .azw, .prc, .pdb) 파일을 가져올 수 있어요.")
        case .drmProtectedDocument:
            return message("DRM으로 보호된 전자책은 읽을 수 없어요. 보호되지 않은 사본을 가져와 주세요.")
        case .markdownTooLarge: return message("16 MiB를 넘는 Markdown 문서는 열 수 없어요. 문서를 나눠서 가져와 주세요.")
        case let .damagedDocument(format):
            return localized
                ? String(localized: "\(format.localizedDisplayName) 파일의 내용을 읽을 수 없어요. 손상되지 않은 사본을 가져와 주세요.")
                : "\(format.displayName) 파일의 내용을 읽을 수 없어요. 손상되지 않은 사본을 가져와 주세요."
        case let .documentLimitExceeded(format):
            return localized
                ? String(localized: "\(format.localizedDisplayName) 파일의 크기나 구성이 안전하게 열 수 있는 한도를 넘어 열지 않았어요.")
                : "\(format.displayName) 파일의 크기나 구성이 안전하게 열 수 있는 한도를 넘어 열지 않았어요."
        case let .unsupportedDocument(format, feature):
            return localized
                ? String(localized: "이 \(format.localizedDisplayName) 파일은 지원하지 않는 기능(\(feature))을 써서 열 수 없어요.")
                : "이 \(format.displayName) 파일은 지원하지 않는 기능(\(feature))을 써서 열 수 없어요."
        case .unsupportedArchive: return message("이 압축 형식이나 압축 방식은 읽을 수 없어요. 이미지를 일반 ZIP으로 다시 압축한 뒤 가져와 주세요.")
        case .comicWithoutImages: return message("압축 파일 안에 만화로 볼 수 있는 이미지가 없어요.")
        case .comicImagesUnreadable: return message("압축 파일 안의 이미지를 하나도 표시할 수 없어요. 지원하지 않는 이미지 형식이거나 이미지 자체가 손상되었어요.")
        case .damagedArchive: return message("압축 파일이 손상되었거나 안전하게 열 수 없어요. 원본 파일을 다시 받아 주세요.")
        case .archiveLimitExceeded: return message("압축을 풀었을 때 크기나 파일 수가 너무 많거나 압축 비율이 너무 높아 안전을 위해 열지 않았어요.")
        case .encryptedArchive: return message("암호가 걸린 압축 파일은 읽을 수 없어요. 암호를 풀거나 암호 없이 다시 압축한 파일을 가져와 주세요.")
        case .comicPageTooLarge:
            return message("압축 파일 안에 한 장이 64MB를 넘는 이미지가 있어 표시할 수 없어요. 이미지를 줄여서 다시 압축해 주세요.")
        case .damagedPDF: return message("PDF 파일이 손상되어 열 수 없어요.")
        case .passwordProtectedPDF: return message("암호로 보호된 PDF는 열 수 없어요.")
        case .emptyPDF: return message("쪽이 하나도 없는 PDF는 서재에 추가할 수 없어요.")
        case .drmProtectedEPUB: return message("DRM이나 암호로 보호된 EPUB은 읽을 수 없어요. 보호되지 않은 사본을 가져와 주세요.")
        case .damagedEPUB: return message("EPUB의 본문이나 구성 정보를 읽을 수 없어요. 손상되지 않은 사본을 가져와 주세요.")
        case .epubLimitExceeded: return message("EPUB의 압축 해제 크기, 압축률 또는 구성 한도가 초과되어 열 수 없어요.")
        case .htmlTooLarge: return message("16 MiB를 넘는 HTML 문서는 열 수 없어요. 문서를 나눠서 가져와 주세요.")
        case .invalidFile: return message("선택한 항목은 읽을 수 있는 파일이 아니에요.")
        case .emptyFile: return message("내용이 없는 파일은 서재에 추가할 수 없어요.")
        case .insufficientStorage: return message("기기 저장 공간이 부족해요. 여유 공간을 확보한 뒤 다시 시도해 주세요.")
        case .couldNotCopy: return message("파일을 복사하지 못했어요. 파일 접근 권한과 기기의 여유 공간을 확인해 주세요.")
        case .couldNotSave: return message("서재에 문서 정보를 저장하지 못했어요.")
        case .alreadyPresent: return message("이 문서의 파일이 이미 서재에 있어요.")
        case .recoveryConflict: return message("파일 복구 충돌이 생겼어요. 확인할 수 없는 파일은 그대로 보관했어요.")
        }
    }
}

enum StagingCopy {
    private static let reserveBytes: UInt64 = 64 * 1_024 * 1_024
    private static let chunkBytes = 1_024 * 1_024
    private static let capacityCheckInterval: UInt64 = 64 * 1_024 * 1_024

    private static func sizeLimit(for format: BookFormat) -> (UInt64, FileImportError) {
        switch format {
        case .html: return (HTMLDocumentLimits.maxBytes, .htmlTooLarge)
        case .markdown: return (MarkdownDocumentLimits.maxBytes, .markdownTooLarge)
        case .fb2, .docx, .mobi: return (ConvertedBookLimits.standard.maxInputBytes, .documentLimitExceeded(format))
        case .plainText, .pdf, .epub, .comicArchive: return (.max, .invalidFile)
        }
    }

    private static func availableBudget(in directory: URL) throws -> UInt64 {
        var uncached = directory
        uncached.removeAllCachedResourceValues()
        let values = try uncached.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let capacity = values.volumeAvailableCapacityForImportantUsage, capacity > Int64(reserveBytes) else {
            throw FileImportError.insufficientStorage
        }
        return UInt64(capacity) - reserveBytes
    }

    /// Called within the coordinated read of the source, with security-scoped access held.
    static func copy(_ source: URL, to destination: URL, reportedSize: UInt64, format: BookFormat) throws {
        try Task.checkCancellation()
        let (maximum, limitError) = sizeLimit(for: format)
        guard reportedSize > 0 else { throw FileImportError.emptyFile }
        guard reportedSize <= maximum else { throw limitError }
        let directory = destination.deletingLastPathComponent()
        let diskBudget = try availableBudget(in: directory)
        if try cloneIfPossible(source, to: destination, maximum: maximum, limitError: limitError) { return }
        guard reportedSize <= diskBudget else { throw FileImportError.insufficientStorage }
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: source)
        } catch {
            // Some providers refuse a raw open but still serve FileManager's copy.
            try fileManagerCopy(source, to: destination, maximum: maximum, limitError: limitError, openError: error)
            return
        }
        defer { try? input.close() }
        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else {
            let code = errno
            if code == ENOSPC || code == EDQUOT { throw FileImportError.insufficientStorage }
            throw FileImportError.failed(stage: .copy, detail: ImportFailureDetail(
                "임시 파일을 만들지 못했어요.", error: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            ))
        }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var complete = false
        defer {
            if !complete {
                try? output.close()
                ImportJournal.removeRegularFile(destination)
            }
        }
        var written: UInt64 = 0
        var nextCapacityCheck = capacityCheckInterval
        do {
            while true {
                try Task.checkCancellation()
                guard let block = try input.read(upToCount: chunkBytes), !block.isEmpty else { break }
                try Task.checkCancellation()
                let count = UInt64(block.count)
                guard count <= maximum - written else { throw limitError }
                guard count <= diskBudget - written else { throw FileImportError.insufficientStorage }
                // Other writers share the volume; between checks the write's own ENOSPC is the backstop.
                if written + count >= nextCapacityCheck {
                    guard capacityCheckInterval <= (try availableBudget(in: directory)) else {
                        throw FileImportError.insufficientStorage
                    }
                    nextCapacityCheck = written + count + capacityCheckInterval
                }
                try output.write(contentsOf: block)
                written += count
            }
            try Task.checkCancellation()
            guard written > 0 else { throw FileImportError.emptyFile }
            try output.close()
            complete = true
        } catch let error as NSError where isOutOfSpace(error) {
            throw FileImportError.insufficientStorage
        }
    }

    /// Same-volume sources become an APFS clone: no extra space and no byte copy. A clone is a
    /// separate inode whose blocks are copy-on-write, so later writes to the source cannot change
    /// the bytes that are verified and installed. Returns false when cloning is not possible
    /// (another volume, a file provider, or a file system without clones) so the caller copies.
    private static func cloneIfPossible(
        _ source: URL, to destination: URL, maximum: UInt64, limitError: FileImportError
    ) throws -> Bool {
        guard clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
            switch errno {
            case EEXIST:
                throw FileImportError.failed(stage: .copy, detail: ImportFailureDetail(
                    "임시 파일 이름이 이미 사용 중이에요.", error: POSIXError(.EEXIST)
                ))
            case ENOSPC, EDQUOT: throw FileImportError.insufficientStorage
            default: return false
            }
        }
        try finishWholeFileCopy(at: destination, maximum: maximum, limitError: limitError)
        return true
    }

    private static func fileManagerCopy(
        _ source: URL, to destination: URL, maximum: UInt64, limitError: FileImportError, openError: Error
    ) throws {
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch let error as NSError where isOutOfSpace(error) {
            ImportJournal.removeRegularFile(destination)
            throw FileImportError.insufficientStorage
        } catch {
            ImportJournal.removeRegularFile(destination)
            throw FileImportError.failed(stage: .access, detail: ImportFailureDetail(
                "파일을 읽지 못했어요. 파일 접근 권한을 확인하거나 파일을 다시 선택해 주세요.", error: openError
            ))
        }
        try finishWholeFileCopy(at: destination, maximum: maximum, limitError: limitError)
    }

    private static func finishWholeFileCopy(at destination: URL, maximum: UInt64, limitError: FileImportError) throws {
        do {
            guard chmod(destination.path, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
                throw FileImportError.failed(stage: .copy, detail: ImportFailureDetail(
                    "임시 파일 권한을 바꾸지 못했어요.", error: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                ))
            }
            try Task.checkCancellation()
            guard let size = try LibraryPaths.regularSize(destination), size > 0 else {
                throw FileImportError.emptyFile
            }
            guard size <= maximum else { throw limitError }
        } catch {
            ImportJournal.removeRegularFile(destination)
            throw error
        }
    }

    private static func isOutOfSpace(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) || error.code == Int(EDQUOT) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isOutOfSpace) ?? false
    }

    static func writeJournal(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch let error as NSError where isOutOfSpace(error) {
            throw FileImportError.insufficientStorage
        }
    }
}

enum CoordinatedFileRead {
    private static let logger = Logger(subsystem: "com.local.textview", category: "import")

    // The accessor is synchronous and uses the coordinator-supplied URL, not the original URL.
    // `startAccessingSecurityScopedResource()` returning false is normal for picker copies, Inbox
    // files and app-owned files (and unreliable under LiveContainer), so the read is attempted anyway.
    static func read<T>(_ url: URL, accessor: (URL, Bool) throws -> T) throws -> T {
        var refusal: NSError?
        return try read(url, refusal: &refusal, accessor: accessor)
    }

    /// Like `read`, and sets `refusal` when the coordinator refused and the accessor ran on `url` directly,
    /// so a caller can report both errors when that direct read fails too.
    static func read<T>(_ url: URL, refusal: inout NSError?, accessor: (URL, Bool) throws -> T) throws -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            result = Result { try accessor(coordinatedURL, scoped) }
        }
        if let result { return try result.get() }
        // The coordinator refused before running the accessor; the file may still be directly readable.
        if let coordinationError {
            logger.error("Coordinated read failed (\(coordinationError.domain, privacy: .public) \(coordinationError.code)); reading directly.")
            refusal = coordinationError
        }
        return try accessor(url, scoped)
    }
}

enum FileImportService {
    enum Origin: Equatable, Sendable { case picker, openURL }

    /// The imported book; `reused` when the file matched a book already in the library.
    struct Outcome: Sendable {
        let book: Book
        let reused: Bool
    }

    private static let logger = Logger(subsystem: "com.local.textview", category: "import")
    /// Serializes duplicate detection and commit, so two deliveries of the same file (a repeated
    /// Open In, or the same file picked twice) resolve to one book instead of both adding a copy.
    private static let commitGate = ImportCommitGate()

    /// Secures files the picker or Open In just delivered in app-owned storage. Call it synchronously
    /// inside the delivering callback, before any `Task`: picker copies, Documents/Inbox files and
    /// LiveContainer's redirected Inbox may be removed or revoked once the callback returns.
    ///
    /// Only constant-time work runs here (on the main thread): a picker copy verified to be in this
    /// app's own delivery folders is moved (rename), anything else on the same volume becomes an
    /// APFS clone. A file that needs a real byte copy (another volume, a file provider, an evicted or
    /// dataless file) is left at its URL with its security scope held, and the asynchronous import
    /// copies it off the main thread under file coordination; the reason the fast path failed is
    /// kept in `stagingFailure` so a later failure is diagnosable.
    static func stageDeliveries(_ urls: [URL], origin: Origin, mode: BookStorageMode = .copied) -> [DeliveredFile] {
        if mode == .linked && origin == .picker { return urls.map { stageLink($0) } }
        return urls.map { stageDelivery($0, origin: origin) }
    }

    private static func stageLink(_ url: URL) -> DeliveredFile {
        let scoped = url.startAccessingSecurityScopedResource()
        return DeliveredFile(
            source: url, file: url, displayName: url.lastPathComponent, isStaged: false, stagingFailure: nil,
            origin: .picker, inbox: nil, holdsScope: scoped,
            declaredType: (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier,
            mode: .linked, bookmarkData: try? BookFileAccess.bookmark(for: url)
        )
    }

    private static func stageDelivery(_ url: URL, origin: Origin) -> DeliveredFile {
        let component = url.lastPathComponent
        let name = component.isEmpty || component == "." || component == ".." || component == "/" ? "문서" : component
        guard url.isFileURL else {
            return DeliveredFile(
                source: url, file: url, displayName: name, isStaged: false, stagingFailure: nil,
                origin: origin, inbox: nil, holdsScope: false, declaredType: nil
            )
        }
        // false is normal for picker copies and Inbox files (and LiveContainer may report true
        // regardless); the import decides whether the file is readable.
        let scoped = url.startAccessingSecurityScopedResource()
        let inbox = origin == .openURL ? InboxDelivery.identify(url) : nil
        // Read before the move: a provider's type for an extensionless item is only known here.
        let declaredType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier
        let failure: DeliveryStagingFailure
        do {
            let owned = origin == .picker ? ownedPickerEntry(url) : nil
            switch try DeliveryStaging.secure(url, named: name, ownedEntry: owned) {
            case let .secured(copy, moved):
                if scoped { url.stopAccessingSecurityScopedResource() }
                if origin == .picker, !moved { discardPickerCopy(url) }
                return DeliveredFile(
                    source: url, file: copy, displayName: name, isStaged: true, stagingFailure: nil,
                    origin: origin, inbox: inbox, holdsScope: false, declaredType: declaredType
                )
            case let .deferred(reason):
                failure = reason
            }
        } catch {
            failure = .diagnostic(ImportFailureDetail.summary(error))
        }
        logger.notice("Delivered file not secured in the callback; copying asynchronously: \(failure.diagnostic, privacy: .private)")
        // The scope stays held until `discardDelivery`, i.e. until the asynchronous copy has finished.
        return DeliveredFile(
            source: url, file: url, displayName: name, isStaged: false, stagingFailure: failure,
            origin: origin, inbox: inbox, holdsScope: scoped, declaredType: declaredType
        )
    }

    /// Releases a delivery's staged copy, security scope and picker copy. Call exactly once.
    static func discardDelivery(_ delivery: DeliveredFile) {
        if delivery.holdsScope { delivery.source.stopAccessingSecurityScopedResource() }
        if delivery.isStaged {
            _ = DeliveryStaging.removeDirectory(containing: delivery.file)
        } else if delivery.origin == .picker && delivery.mode == .copied {
            // A staged picker copy was already moved or removed in the callback; touching its old
            // path now could delete a newer pick that reused the name.
            discardPickerCopy(delivery.source)
        }
    }

    /// Staged deliveries left by an earlier process. Folders owned by a live delivery of this process
    /// (queued Open In, picks being imported) are skipped regardless of age; the age limit only spares
    /// folders another running instance of the app (e.g. a second LiveContainer launch) may own.
    static func removeDeliveryLeftovers() {
        DeliveryStaging.removeLeftovers(olderThan: 3_600)
    }

    /// Reject only non-file deliveries here; an unknown filename may still contain an archive.
    static func unsupportedReason(for delivery: DeliveredFile) -> String? {
        delivery.file.isFileURL ? nil : FileImportError.invalidFile.errorDescription
    }

    /// One entry of a per-file report: file name, failing stage and reason, and the OS error.
    static func failureReport(for delivery: DeliveredFile, error: Error) -> String {
        let reason = (error as? LocalizedError)?.errorDescription
            ?? String(localized: "가져오지 못했어요. (\(ImportFailureDetail.summary(error, localized: true)))")
        let note = delivery.stagingFailure.map { String(localized: "\n· 전달 직후 앱 저장소로 옮기지 못해 나중에 복사했어요: \($0.localizedMessage)") } ?? ""
        return "\(delivery.displayName): \(reason)\(note)"
    }

    /// The extension a file imports under: its own when importable, otherwise one derived from
    /// trusted type metadata (`inferred`). Nil when neither identifies an importable format.
    fileprivate static func importExtension(for displayName: String, declaredType: String?) -> (name: String, inferred: Bool)? {
        let own = (displayName as NSString).pathExtension.lowercased()
        if BookFormat(importableExtension: own) != nil { return (own, false) }
        guard let declaredType, let type = UTType(declaredType) else { return nil }
        if let preferred = type.preferredFilenameExtension?.lowercased(), BookFormat(importableExtension: preferred) != nil {
            return (preferred, true)
        }
        if let declared = BookDocumentTypes.preferredExtension(for: type) { return (declared, true) }
        // Most specific first: EPUB and DOCX conform to ZIP, FB2 and Markdown to plain text.
        let ordered = ["epub", "docx", "cbz", "cbr", "cb7", "pdf", "html", "fb2", "mobi", "azw3", "md", "txt", "zip", "rar", "7z"]
        return ordered.first { candidate in
            UTType(filenameExtension: candidate).map { type.conforms(to: $0) } ?? false
        }.map { ($0, true) }
    }

    private static func unsupportedError(for displayName: String) -> FileImportError {
        let own = (displayName as NSString).pathExtension.lowercased()
        return own.isEmpty ? .unknownType : .unsupported
    }

    static func discardPickerCopy(_ source: URL) {
        guard source.isFileURL else { return }
        if DeliveryStaging.removeDirectory(containing: source) { return }
        // Only use the resolved target to check containment; unlink the delivered entry itself.
        guard let entry = ownedPickerEntry(source) else { return }
        try? FileManager.default.removeItem(at: entry)
    }

    static func isTemporaryPickerCopy(_ url: URL) -> Bool { ownedPickerEntry(url) != nil }

    /// The delivered entry when it lies, both as spelled and resolved, in a folder where the system
    /// puts this app's own picker copies; nil for anything else (which is never moved or deleted).
    private static func ownedPickerEntry(_ source: URL) -> URL? {
        guard source.isFileURL else { return nil }
        let files = FileManager.default
        func canonicalPath(_ url: URL) -> String? {
            url.withUnsafeFileSystemRepresentation { path in
                guard let path, let resolved = realpath(path, nil) else { return nil }
                defer { free(resolved) }
                return files.string(withFileSystemRepresentation: resolved, length: strlen(resolved))
            }
        }
        let name = source.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
              let parent = canonicalPath(source.deletingLastPathComponent()) else { return nil }
        // Picker copies live in tmp/<bundle id>-Inbox; LiveContainer's legacy picker fix symlinks
        // that folder to <home>/Inbox, so both are delivery folders this app may clean.
        let roots = [
            files.temporaryDirectory,
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Inbox", isDirectory: true),
        ].compactMap(canonicalPath).map { $0 + "/" }
        let entry = URL(fileURLWithPath: parent, isDirectory: true).appendingPathComponent(name, isDirectory: false)
        guard let target = canonicalPath(entry),
              roots.contains(where: { entry.path.hasPrefix($0) && target.hasPrefix($0) }) else { return nil }
        return entry
    }

    static func importFile(_ url: URL, origin: Origin, replacing id: UUID?, into store: LibraryStoreActor) async throws -> Book {
        let inbox = origin == .openURL ? InboxDelivery.identify(url) : nil
        return try await importSource(
            url, displayName: url.lastPathComponent, declaredType: nil, inbox: inbox, replacing: id, into: store
        ).book
    }

    /// Imports a file from `stageDeliveries` (replacing a missing book's file when `id` is set). The
    /// delivery stays owned by the caller, which may retry it and must `discardDelivery` it once.
    static func importDelivered(
        _ delivery: DeliveredFile, replacing id: UUID? = nil, into store: LibraryStoreActor
    ) async throws -> Outcome {
        if delivery.mode == .linked {
            guard let bookmarkData = delivery.bookmarkData else { throw BookFileAccessError.bookmarkUnavailable }
            let expected: BookFormat?
            if let id { expected = try await store.bookFormat(id, mode: .linked) } else { expected = nil }
            let (book, verified, extensionName) = try await validateLinked(delivery, expectedFormat: expected)
            return try await commitGate.run {
                if let id {
                    let relinked = try await store.relinkOriginal(id, to: book, bookmarkData: bookmarkData)
                    return Outcome(book: relinked, reused: true)
                }
                let match = try await duplicate(
                    size: book.fileSizeBytes, format: book.format, digest: verified.digest, mode: .linked, in: store
                )
                if let existing = match {
                    return Outcome(book: existing, reused: true)
                }
                if let existing = try await admitNewBook(
                    extensionName: extensionName, linked: true, size: book.fileSizeBytes, format: book.format,
                    digest: verified.digest, in: store
                ) {
                    return Outcome(book: existing, reused: true)
                }
                let linked = try await store.commitLinkedImport(book, bookmarkData: bookmarkData)
                return Outcome(book: linked, reused: false)
            }
        }
        return try await importSource(
            delivery.file, displayName: delivery.displayName, declaredType: delivery.declaredType,
            inbox: delivery.inbox, replacing: id, into: store
        )
    }

    /// Only a brand-new book is gated: a duplicate of a library book, a replacement, a relink and
    /// journal recovery never reach this. Reads the nonisolated Pro snapshot. Before refusing, the
    /// other storage mode is searched too (vault books are never candidates), so a book already in
    /// the library, shared back as a copy or picked as a link, opens as that book instead.
    /// - Returns: The existing book to reuse, or nil when the new book may be added.
    private static func admitNewBook(
        extensionName: String, linked: Bool, size: UInt64, format: BookFormat, digest: Data, in store: LibraryStoreActor
    ) async throws -> Book? {
        let access = ProAccessSnapshot.shared
        let feature: ProFeature
        if linked, !access.allows(.openInPlace) {
            feature = .openInPlace
        } else if let required = ProPolicy.importDecision(
            extension: extensionName, intent: .newBook, isPro: access.allows(.extendedFormats)
        ).requiredFeature {
            feature = required
        } else {
            return nil
        }
        if let existing = try await duplicate(size: size, format: format, digest: digest, mode: linked ? .copied : .linked, in: store) {
            return existing
        }
        throw FileImportError.requiresPro(feature, extensionName: extensionName)
    }

    private static func validateLinked(
        _ delivery: DeliveredFile, expectedFormat: BookFormat?
    ) async throws -> (Book, ImportContentValidator.VerifiedContent, String) {
        let (resolved, verified) = try await ImportContentValidator.offWriter {
            let download = requestDownloadIfNeeded(delivery.file)
            var refusal: NSError?
            do {
                return try CoordinatedFileRead.read(delivery.file, refusal: &refusal) { input, _ in
                    _ = try deliveredSize(input)
                    let hint = importExtension(for: delivery.displayName, declaredType: delivery.declaredType)
                    let resolved = try resolveFormat(input, displayName: delivery.displayName, hint: hint, expected: expectedFormat)
                    if let expectedFormat, expectedFormat != resolved.format {
                        throw FileImportError.formatMismatch(expected: expectedFormat)
                    }
                    let changed = FileImportError.failed(stage: .validate, detail: ImportFailureDetail(
                        "확인하는 동안 원본이 바뀌었어요. 다시 선택해 주세요."
                    ))
                    let verified = try ImportContentValidator.verifyReadable(
                        input, format: resolved.format, changed: changed, extractCover: false
                    )
                    return (resolved, verified)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw readFailure(error, source: delivery.file, download: download, refusal: refusal)
            }
        }
        if resolved.format == .markdown || (resolved.inferred && resolved.format == .plainText) {
            try await ImportContentValidator.validateInferredText(verified.file)
        }
        let series = FilenameSeriesParser.parse(delivery.displayName)
        let title = resolved.inferred ? delivery.displayName : (delivery.displayName as NSString).deletingPathExtension
        let book = Book(
            title: title.isEmpty ? "제목 없는 문서" : title, format: resolved.format,
            relativePath: "", fileSizeBytes: verified.identity.size,
            contentSHA256: verified.digest.map { String(format: "%02x", $0) }.joined(),
            seriesTitle: series?.seriesTitle, seriesIndex: series.flatMap { $0.volumeNumber.isFinite ? $0.volumeNumber : nil },
            storageMode: .linked
        )
        return (book, verified, resolved.name)
    }

    private static func importSource(
        _ source: URL, displayName: String, declaredType: String?, inbox: InboxDelivery?, replacing id: UUID?,
        into store: LibraryStoreActor
    ) async throws -> Outcome {
        // The private snapshot provides the final format for a replacement.
        let expected: BookFormat?
        if let id { expected = try await store.bookFormat(id) } else { expected = nil }
        let staged = try await ImportContentValidator.offWriter {
            try stage(
                source, displayName: displayName, declaredType: declaredType, replacing: id, expectedFormat: expected
            )
        }
        if staged.checksInferredText {
            do {
                // `.txt` is only assigned (by the commit) once the decoded sample reads as text.
                try await ImportContentValidator.validateInferredText(staged.content.file)
            } catch {
                await Task.detached(priority: .utility) { staged.journal.discard() }.value
                throw error
            }
        }
        let outcome = try await commitGate.run {
            try await commit(staged, replacing: id, into: store)
        }
        if let inbox {
            await Task.detached(priority: .utility) {
                do { try inbox.removeIfUnchanged() }
                catch { logger.error("Could not remove the delivered Inbox copy.") }
            }.value
        }
        return outcome
    }

    /// Runs inside `commitGate`. Duplicate detection happens before the journal is written, so an
    /// interruption here can never be replayed into a second copy of an existing book on next launch.
    private static func commit(_ staged: StagedImport, replacing id: UUID?, into store: LibraryStoreActor) async throws -> Outcome {
        do {
            // Re-importing a file that is already in the library (Open In, picker, Wi-Fi, remote) reuses
            // the existing book so its reading position and bookmarks are kept instead of adding a copy.
            if id == nil {
                let match = try await duplicate(
                    size: staged.content.identity.size, format: staged.journal.book.format,
                    digest: staged.content.digest, mode: .copied, in: store
                )
                if let existing = match {
                    await Task.detached(priority: .utility) { staged.journal.discard() }.value
                    return Outcome(book: existing, reused: true)
                }
                // The catch below discards the staged copy and passes a refusal through.
                if let existing = try await admitNewBook(
                    extensionName: staged.journal.extensionName, linked: false, size: staged.content.identity.size,
                    format: staged.journal.book.format, digest: staged.content.digest, in: store
                ) {
                    await Task.detached(priority: .utility) { staged.journal.discard() }.value
                    return Outcome(book: existing, reused: true)
                }
            }
            try Task.checkCancellation()
            try await ImportContentValidator.offWriter { try persistJournal(staged.journal) }
            let book = try await store.commitImport(staged.journal, verified: staged.content)
            return Outcome(book: book, reused: false)
        } catch FileImportError.recoveryConflict(let conflictID) {
            throw FileImportError.recoveryConflict(conflictID)
        } catch {
            await Task.detached(priority: .utility) { staged.journal.discard() }.value
            if error is CancellationError || error is FileImportError { throw error }
            throw FileImportError.failed(stage: .save, detail: ImportFailureDetail(
                "서재에 문서 정보를 저장하지 못했어요.", error: error
            ))
        }
    }

    /// A duplicate confirmed by the writer at decision time (`LibraryStoreActor.confirmDuplicate`).
    /// A match deleted, moved into the vault or replaced while candidates were hashed restarts the
    /// search, so an import is never answered with a book that no longer has a readable public row.
    private static func duplicate(
        size: UInt64, format: BookFormat, digest: Data, mode: BookStorageMode, in store: LibraryStoreActor
    ) async throws -> Book? {
        for _ in 0..<3 {
            guard let match = try await unconfirmedDuplicate(size: size, format: format, digest: digest, mode: mode, in: store)
            else { return nil }
            let confirmed = try await store.confirmDuplicate(
                match.book, identity: match.identity, fileURL: match.lease.url, bookmarkData: match.bookmarkData
            )
            // The security scope of a linked original stays open until the writer has checked it.
            withExtendedLifetime(match.lease) {}
            if let confirmed { return confirmed }
            logger.notice("A duplicate match changed during the import; searching again.")
        }
        return nil
    }

    /// A hashed duplicate candidate: the file identity and (for a linked book) the bookmark the
    /// writer revalidates, and the open lease whose URL it checks.
    private struct DuplicateMatch {
        let book: Book
        let identity: FileIdentity
        let bookmarkData: Data?
        let lease: BookFileAccess.Lease
    }

    /// An existing book whose stored file has the same format, size and SHA-256 as the staged import.
    /// The staged digest was already computed during validation; only same-size candidates are hashed.
    /// A failed catalog lookup fails the import rather than silently adding a second copy; only a
    /// candidate that is gone or whose file cannot be read is passed over.
    private static func unconfirmedDuplicate(
        size: UInt64, format: BookFormat, digest: Data, mode: BookStorageMode, in store: LibraryStoreActor
    ) async throws -> DuplicateMatch? {
        var candidates = try await store.duplicateCandidates(size: size, format: format, mode: mode)
        if format == .markdown {
            // Linked rows do not store an extension; inspect their resolved source after opening.
            let legacy = try await store.duplicateCandidates(size: size, format: .plainText, mode: mode)
            candidates = legacy + candidates
        }
        for book in candidates {
            try Task.checkCancellation()
            let legacy = format == .markdown && book.format == .plainText
            if legacy, book.storageMode == .copied,
               BookFormat(importableExtension: (book.relativePath as NSString).pathExtension) != .markdown { continue }
            let bookmarkData: Data?
            if book.storageMode == .linked {
                do {
                    bookmarkData = try await store.linkedBookmarkData(for: book.id)
                } catch LibraryStoreError.bookNotFound, BookFileAccessError.notLinked {
                    continue
                }
            } else {
                bookmarkData = nil
            }
            let hashed: (lease: BookFileAccess.Lease, identity: FileIdentity)?
            do {
                hashed = try await ImportContentValidator.offWriter { () -> (lease: BookFileAccess.Lease, identity: FileIdentity)? in
                    let lease = try BookFileAccess.open(book, bookmarkData: bookmarkData).lease
                    if legacy, book.storageMode == .linked,
                       BookFormat(fileExtension: lease.url.pathExtension) != .markdown { return nil }
                    let identity = try CoordinatedFileRead.read(lease.url) { url, _ -> FileIdentity? in
                        try Task.checkCancellation()
                        guard let before = try? FileIdentity(of: lease.url), before.size == size,
                              (try? FileDigest.sha256(at: url, byteCount: size)) == digest,
                              (try? FileIdentity(of: lease.url)) == before else { return nil }
                        return before
                    }
                    return identity.map { (lease, $0) }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            if let hashed {
                return DuplicateMatch(book: book, identity: hashed.identity, bookmarkData: bookmarkData, lease: hashed.lease)
            }
        }
        return nil
    }

    private static func persistJournal(_ journal: ImportJournal) throws {
        do {
            let incoming = try LibraryPaths.incoming(create: true)
            let encoded = try JSONEncoder().encode(journal)
            try StagingCopy.writeJournal(encoded, to: journal.metadata(in: incoming))
        } catch let error as FileImportError {
            throw error
        } catch {
            throw FileImportError.failed(stage: .save, detail: ImportFailureDetail("가져오기 기록을 쓰지 못했어요.", error: error))
        }
    }

    /// A validated private copy whose journal is not written yet; `journal.discard()` removes it.
    private struct StagedImport: Sendable {
        let journal: ImportJournal
        let content: ImportContentValidator.VerifiedContent
        /// A type-derived text format has no parser to reject binary data; its decoded sample is
        /// checked before the commit (see `ImportContentValidator.validateInferredText`).
        let checksInferredText: Bool
    }

    private static func stage(
        _ source: URL, displayName: String, declaredType: String?, replacing id: UUID?, expectedFormat: BookFormat?
    ) throws -> StagedImport {
        try Task.checkCancellation()
        guard source.isFileURL else { throw FileImportError.invalidFile }
        let type = declaredType ?? (try? source.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier
        let hint = importExtension(for: displayName, declaredType: type)
        let staging: URL
        do {
            staging = try LibraryPaths.privateStaging(create: true)
        } catch let error as FileImportError {
            throw error
        } catch {
            throw FileImportError.failed(stage: .copy, detail: ImportFailureDetail("앱 임시 폴더를 만들지 못했어요.", error: error))
        }
        let download = requestDownloadIfNeeded(source)
        let transaction = UUID()
        let stagedFile = ImportJournal.stagingFile(for: transaction, in: staging)
        var keep = false
        defer { if !keep { ImportJournal.removeRegularFile(stagedFile) } }
        var refusal: NSError?
        do {
            // A coordinated read also waits for an evicted iCloud file to download.
            try CoordinatedFileRead.read(source, refusal: &refusal) { input, _ in
                try Task.checkCancellation()
                let size = try deliveredSize(input)
                let copyFormat: BookFormat
                do {
                    let signature = try ArchiveFormatDetector.detect(fileURL: input)
                    if signature == nil, hint == nil { throw unsupportedError(for: displayName) }
                    let hinted = hint.flatMap { BookFormat(importableExtension: $0.name) }
                    if signature == nil {
                        copyFormat = expectedFormat == .plainText && hinted == .markdown ? .plainText : hinted ?? .comicArchive
                    } else {
                        copyFormat = signature == .zip && hinted == .docx ? .docx : .comicArchive
                    }
                } catch ArchiveOpenError.unreadableFile {
                    // A provider can refuse direct reads but still supply an app-owned copy.
                    copyFormat = .comicArchive
                }
                try StagingCopy.copy(input, to: stagedFile, reportedSize: size, format: copyFormat)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw readFailure(error, source: source, download: download, refusal: refusal)
        }
        let changed = FileImportError.failed(stage: .validate, detail: ImportFailureDetail(
            "확인하는 동안 임시 사본이 바뀌었어요. 다시 가져와 주세요."
        ))
        let resolved: (name: String, format: BookFormat, inferred: Bool)
        let content: ImportContentValidator.VerifiedContent
        do {
            resolved = try resolveFormat(stagedFile, displayName: displayName, hint: hint, expected: expectedFormat)
            if let expectedFormat, expectedFormat != resolved.format {
                throw FileImportError.formatMismatch(expected: expectedFormat)
            }
            content = try ImportContentValidator.verifyStaged(stagedFile, format: resolved.format, changed: changed)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as FileImportError {
            throw error
        } catch {
            throw FileImportError.failed(stage: .validate, detail: ImportFailureDetail("임시 사본을 읽지 못했어요.", error: error))
        }
        // A derived extension is assigned only now, after the content matched it.
        let title = resolved.inferred ? displayName : (displayName as NSString).deletingPathExtension
        let journal = ImportJournal(
            transaction: transaction, bookID: id ?? UUID(), replacesMissing: id != nil,
            originalFilename: resolved.inferred ? "\(displayName).\(resolved.name)" : displayName,
            title: title.isEmpty ? "제목 없는 문서" : title, extensionName: resolved.name,
            size: content.identity.size, sha256: content.digest, addedAt: Date(), effectiveFormat: resolved.format
        )
        keep = true
        return StagedImport(
            journal: journal, content: content,
            checksInferredText: resolved.format == .markdown || (resolved.inferred && resolved.format == .plainText)
        )
    }

    private static func resolveFormat(
        _ input: URL, displayName: String, hint: (name: String, inferred: Bool)?, expected: BookFormat?
    ) throws -> (name: String, format: BookFormat, inferred: Bool) {
        let format = try ArchiveFormatDetector.detect(fileURL: input)
        let hintedFormat = hint.flatMap { BookFormat(importableExtension: $0.name) }
        let hasSuffix = !(displayName as NSString).pathExtension.isEmpty
        var isZIP = format == .zip
        if isZIP || (format == nil && (hintedFormat == .epub || hintedFormat == .comicArchive || hintedFormat == .docx)) {
            do {
                let isEPUB = try ArchiveFormatDetector.isEPUB(fileURL: input)
                isZIP = true
                if isEPUB { return ("epub", .epub, hint?.name == "epub" ? hint?.inferred == true : !hasSuffix) }
                // Comics are listed under their own (larger) limits; a failed DOCX probe never rejects one.
                if (try? DOCXParser.isDOCX(fileURL: input)) == true {
                    return ("docx", .docx, hint?.name == "docx" ? hint?.inferred == true : !hasSuffix)
                }
                // A file named .docx that is a ZIP without a Word document is not imported as a comic.
                if hintedFormat == .docx { throw FileImportError.damagedDocument(.docx) }
            } catch ArchiveOpenError.notZipArchive where format == nil {
                // The ordinary validator will report a missing or damaged container.
            } catch {
                switch hintedFormat {
                case .epub: throw FileImportError.epubError(for: error)
                case .docx: throw FileImportError.convertedBookError(for: error, format: .docx)
                case .none, .plainText?, .pdf?, .comicArchive?, .html?, .markdown?, .fb2?, .mobi?:
                    throw ComicArchive.importError(for: error)
                }
            }
        }
        let suffixes: [String]
        switch format {
        case .rar4, .rar5: suffixes = ["cbr", "rar"]
        case .sevenZip: suffixes = ["cb7", "7z"]
        default: suffixes = isZIP ? ["cbz", "zip"] : []
        }
        if let preferred = suffixes.first {
            if let hint, suffixes.contains(hint.name) { return (hint.name, .comicArchive, hint.inferred) }
            return (preferred, .comicArchive, !hasSuffix)
        }
        guard let hint, let hintedFormat else {
            throw unsupportedError(for: displayName)
        }
        // A replacement keeps the legacy text viewer and byte offsets. A new import still
        // resolves the same file to Markdown; the replacement journal stores it as plain text.
        if expected == .plainText, expected?.acceptsStoredExtension(hint.name) == true {
            return (hint.name, .plainText, hint.inferred)
        }
        return (hint.name, hintedFormat, hint.inferred)
    }

    private static func deliveredSize(_ input: URL) throws -> UInt64 {
        let values: URLResourceValues
        do {
            values = try input.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
        } catch {
            throw FileImportError.failed(stage: .access, detail: ImportFailureDetail(
                "전달된 파일을 찾거나 열 수 없어요. 원래 앱에서 다시 공유하거나 파일을 다시 선택해 주세요.", error: error
            ))
        }
        if values.isDirectory == true { throw FileImportError.folderUnsupported }
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
            throw FileImportError.invalidFile
        }
        return UInt64(clamping: size)
    }

    /// The error shown when copying the source failed. Content limits pass through; a failed iCloud
    /// download is reported as such; a refused coordinated read keeps both its error and the error of
    /// the direct read after it instead of collapsing into a generic missing-file message.
    private static func readFailure(_ error: Error, source: URL, download: DownloadRequest, refusal: NSError?) -> Error {
        switch error {
        case FileImportError.failed(.access, _), FileImportError.failed(.copy, _): break
        case is FileImportError: return error
        default: break
        }
        var uncached = source
        uncached.removeAllCachedResourceValues()
        let values = try? uncached.resourceValues(
            forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey]
        )
        let ubiquitous = values?.isUbiquitousItem == true
        let freshStatus = ubiquitous ? values?.ubiquitousItemDownloadingStatus : nil
        // A fresh local status means the download already succeeded, so the failure happened after it
        // and must not be blamed on iCloud; the start-time eviction only counts when no fresh status exists.
        let nowLocal = freshStatus == .current || freshStatus == .downloaded
        let downloadError = ubiquitous && !nowLocal ? values?.ubiquitousItemDownloadingError : nil
        let startError = nowLocal ? nil : download.startError
        let evicted = freshStatus.map { $0 == .notDownloaded } ?? download.evicted
        var errors: [(label: String, error: Error)] = []
        if let downloadError { errors.append((label: "iCloud 내려받기", error: downloadError)) }
        if let startError { errors.append((label: "iCloud 내려받기 요청", error: startError)) }
        if let refusal { errors.append((label: "파일 조정", error: refusal)) }
        errors.append((label: refusal == nil ? "읽기" : "직접 읽기", error: error))
        // Known download state is decided before any access/copy wrapper, so an evicted file is never
        // reported as merely inaccessible.
        if downloadError != nil || startError != nil {
            return FileImportError.failed(stage: .download, detail: ImportFailureDetail(
                "iCloud에서 파일을 내려받지 못했어요. 네트워크 연결과 iCloud 저장 공간을 확인하고 파일 앱에서 내려받은 뒤 다시 시도해 주세요.",
                errors: errors
            ))
        }
        if evicted {
            return FileImportError.failed(stage: .download, detail: ImportFailureDetail(
                refusal == nil
                    ? "iCloud에서 아직 내려받지 않은 파일이라 읽지 못했어요. 파일 앱에서 내려받은 뒤 다시 시도해 주세요."
                    : "iCloud 파일을 내려받는 동안 접근이 거절되었고, 직접 읽기도 실패했어요. 파일 앱에서 내려받은 뒤 다시 시도해 주세요.",
                errors: errors
            ))
        }
        if refusal != nil {
            return FileImportError.failed(stage: .access, detail: ImportFailureDetail(
                "파일 제공 앱이 파일 접근을 거절했고, 직접 읽기도 실패했어요. 원래 앱에서 다시 공유하거나 파일을 다시 선택해 주세요.",
                errors: errors
            ))
        }
        if case FileImportError.failed = error { return error }
        return FileImportError.failed(stage: .copy, detail: ImportFailureDetail("파일을 앱 저장소로 복사하지 못했어요.", error: error))
    }

    /// Whether the source was an evicted iCloud file when the import started, and the error of the
    /// download request if it failed immediately.
    private struct DownloadRequest {
        var evicted = false
        var startError: Error?
    }

    /// Starts downloading an evicted iCloud file.
    private static func requestDownloadIfNeeded(_ source: URL) -> DownloadRequest {
        guard let values = try? source.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true,
              values.ubiquitousItemDownloadingStatus == .notDownloaded else { return DownloadRequest() }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: source)
            return DownloadRequest(evicted: true)
        } catch {
            logger.error("Could not start the iCloud download: \(ImportFailureDetail.summary(error), privacy: .public)")
            return DownloadRequest(evicted: true, startError: error)
        }
    }
}

/// A document the picker or Open In handed over, staged by `FileImportService.stageDeliveries`.
struct DeliveredFile: Sendable {
    /// The URL the system delivered.
    let source: URL
    /// The app-owned copy when `isStaged`, otherwise `source`.
    let file: URL
    let displayName: String
    let isStaged: Bool
    /// Why the file could not be moved or cloned in the callback; the import then copies it from
    /// `source` off the main thread, with the security scope held until `discardDelivery`.
    fileprivate let stagingFailure: DeliveryStagingFailure?
    fileprivate let origin: FileImportService.Origin
    fileprivate let inbox: InboxDelivery?
    fileprivate let holdsScope: Bool
    /// The UTType identifier reported for `source` at delivery, used for extensionless names.
    fileprivate let declaredType: String?
    fileprivate var mode: BookStorageMode = .copied
    fileprivate var bookmarkData: Data?
    var isLinkedOriginal: Bool { mode == .linked }
}

fileprivate enum DeliveryStagingFailure: Sendable {
    case notDownloaded
    case downloadRequestFailed(String)
    case nonRegularFile
    case notMaterialized
    case diagnostic(String)

    var diagnostic: String {
        switch self {
        case .notDownloaded: return "iCloud에서 아직 내려받지 않은 파일"
        case let .downloadRequestFailed(error): return "iCloud에서 아직 내려받지 않은 파일 · 내려받기 요청 실패: \(error)"
        case .nonRegularFile: return "일반 파일이 아님"
        case .notMaterialized: return "파일 제공 앱이 아직 내용을 내려받지 않은 파일"
        case let .diagnostic(text): return text
        }
    }

    var localizedMessage: String {
        switch self {
        case let .downloadRequestFailed(error):
            return String(localized: "iCloud에서 아직 내려받지 않은 파일 · 내려받기 요청 실패: \(error)")
        case .diagnostic:
            return diagnostic
        case .notDownloaded, .nonRegularFile, .notMaterialized:
            return localizedImportMessage(diagnostic)
        }
    }
}

/// App-owned copies of delivered files, one UUID folder per file so the original name (the book
/// title) is kept. Lives in Application Support: not visible in Files, not backed up.
fileprivate enum DeliveryStaging {
    enum Secured {
        /// `moved`: the delivered entry itself was renamed into staging and no longer exists.
        case secured(URL, moved: Bool)
        /// Securing needs a real byte copy, which must not run in the (main-thread) callback.
        case deferred(DeliveryStagingFailure)
    }

    /// `SF_DATALESS`: the file's content is not materialized; reading or cloning it would block on
    /// its file provider.
    private static let datalessFlag: UInt32 = 0x4000_0000

    /// UUID folder names of staged deliveries this process still owns: registered before the folder
    /// is created and removed only by `removeDirectory`, so a delivery queued for any length of time
    /// (Open In waiting for the first unlock, a pick being imported) is never taken for a leftover.
    private static let live = OSAllocatedUnfairLock(initialState: Set<String>())

    static func root(create: Bool) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
        var root = support.appendingPathComponent("ImportDeliveries", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)
        }
        return root
    }

    /// Takes ownership of a delivered file in constant time, without reading its bytes: renames
    /// `ownedEntry` (a verified app-owned picker copy) or clones the file. Everything else is deferred.
    static func secure(_ source: URL, named name: String, ownedEntry: URL?) throws -> Secured {
        let values = try source.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: source)
                return .deferred(.notDownloaded)
            } catch {
                return .deferred(.downloadRequestFailed(ImportFailureDetail.summary(error)))
            }
        }
        var attributes = stat()
        guard Darwin.lstat(source.path, &attributes) == 0 else {
            return .deferred(.diagnostic("lstat: \(ImportFailureDetail.summary(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))"))
        }
        // Folders and other non-regular items are reported by the asynchronous import.
        guard attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return .deferred(.nonRegularFile) }
        guard attributes.st_flags & datalessFlag == 0 else { return .deferred(.notMaterialized) }
        let folder = UUID().uuidString
        let directory = try root(create: true).appendingPathComponent(folder, isDirectory: true)
        live.withLock { _ = $0.insert(folder) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            live.withLock { _ = $0.remove(folder) }
            throw error
        }
        let destination = directory.appendingPathComponent(name, isDirectory: false)
        var attempts: [String] = []
        if let ownedEntry {
            if Darwin.rename(ownedEntry.path, destination.path) == 0 { return .secured(destination, moved: true) }
            attempts.append("rename: \(Self.errnoSummary())")
        }
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            return .secured(destination, moved: false)
        }
        attempts.append("clonefile: \(Self.errnoSummary())")
        try? FileManager.default.removeItem(at: directory)
        live.withLock { _ = $0.remove(folder) }
        return .deferred(.diagnostic(attempts.joined(separator: " / ")))
    }

    private static func errnoSummary() -> String {
        ImportFailureDetail.summary(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
    }

    /// Removes the UUID folder holding a staged copy; false when `file` is not a staged copy.
    static func removeDirectory(containing file: URL) -> Bool {
        guard file.isFileURL, let base = try? root(create: false) else { return false }
        let directory = file.deletingLastPathComponent().standardizedFileURL
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              directory.deletingLastPathComponent().standardizedFileURL.path == base.path else { return false }
        try? FileManager.default.removeItem(at: directory)
        live.withLock { _ = $0.remove(directory.lastPathComponent) }
        return true
    }

    /// Removes old staging folders that no live delivery of this process owns. A live folder is
    /// registered before it exists and stays registered until removed, so checking membership
    /// after listing cannot miss one.
    static func removeLeftovers(olderThan age: TimeInterval) {
        guard let base = try? root(create: false),
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: base, includingPropertiesForKeys: [.contentModificationDateKey]
              ) else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            let name = entry.lastPathComponent
            guard !live.withLock({ $0.contains(name) }) else { continue }
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (modified ?? .distantPast) < cutoff { try? FileManager.default.removeItem(at: entry) }
        }
    }
}

/// A system-delivered copy in Documents/Inbox (or `<home>/Inbox`, where LiveContainer redirects
/// Open In deliveries), removed once its content is in the library.
fileprivate struct InboxDelivery: Sendable {
    let file: URL
    let identity: FileIdentity

    /// Identified by location, not by `startAccessingSecurityScopedResource()`: LiveContainer's
    /// picker fix makes that call return true for every URL.
    static func identify(_ source: URL) -> Self? {
        guard source.isFileURL else { return nil }
        var roots: [(original: URL, resolved: URL)] = []
        if let documents = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ), let resolvedDocuments = try? LibraryPaths.documents(create: false) {
            roots.append((
                original: documents.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL,
                resolved: resolvedDocuments.appendingPathComponent("Inbox", isDirectory: true)
            ))
        }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        roots.append((
            original: home.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL,
            resolved: home.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("Inbox", isDirectory: true)
        ))
        let standardized = source.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath()
        for root in roots {
            // The Inbox folder itself must be real: a symlinked one could point anywhere.
            guard root.resolved.resolvingSymlinksInPath().path == root.resolved.path,
                  standardized.path.hasPrefix(root.original.path + "/") ||
                    standardized.path.hasPrefix(root.resolved.path + "/"),
                  resolved.path.hasPrefix(root.resolved.path + "/"),
                  let identity = try? FileIdentity(of: resolved) else { continue }
            return Self(file: resolved, identity: identity)
        }
        return nil
    }

    /// Removes the Inbox file only while it is the same inode with the same size and times as when
    /// it was staged, so a newer delivery under the same name is never deleted.
    func removeIfUnchanged() throws {
        let expected = identity
        func remove(_ url: URL) throws {
            guard try FileIdentity(of: url) == expected else { return }
            try FileManager.default.removeItem(at: url)
        }
        var coordinationError: NSError?
        var removalError: Error?
        var ran = false
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: file, options: .forDeleting, error: &coordinationError
        ) { coordinatedURL in
            ran = true
            do { try remove(coordinatedURL) } catch { removalError = error }
        }
        if let removalError { throw removalError }
        if !ran { try remove(file) }
    }
}

/// Runs operations one at a time, in arrival order.
private actor ImportCommitGate {
    private var tail: Task<Void, Never>?

    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task<T, Error> {
            await previous?.value
            return try await operation()
        }
        tail = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
