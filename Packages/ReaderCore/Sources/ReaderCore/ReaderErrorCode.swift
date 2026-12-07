public enum ReaderErrorDomain: String, Codable, Sendable, Hashable {
    case fileImport, libraryStore, bookFileAccess, system
}

public enum ReaderErrorCode: String, Codable, CaseIterable, Sendable, Hashable {
    case importUnsupported = "E_IMPORT_UNSUPPORTED"
    case importInvalidFile = "E_IMPORT_INVALID_FILE"
    case importEmptyFile = "E_IMPORT_EMPTY_FILE"
    case importCouldNotCopy = "E_IMPORT_COULD_NOT_COPY"
    case importCouldNotSave = "E_IMPORT_COULD_NOT_SAVE"
    case importAlreadyPresent = "E_IMPORT_ALREADY_PRESENT"
    case importInsufficientStorage = "E_IMPORT_INSUFFICIENT_STORAGE"
    case importRecoveryConflict = "E_IMPORT_RECOVERY_CONFLICT"
    case importUnsupportedArchive = "E_IMPORT_UNSUPPORTED_ARCHIVE"
    case importComicWithoutImages = "E_IMPORT_COMIC_WITHOUT_IMAGES"
    case importComicImagesUnreadable = "E_IMPORT_COMIC_IMAGES_UNREADABLE"
    case importDamagedArchive = "E_IMPORT_DAMAGED_ARCHIVE"
    case importArchiveLimitExceeded = "E_IMPORT_ARCHIVE_LIMIT_EXCEEDED"
    case importEncryptedArchive = "E_IMPORT_ENCRYPTED_ARCHIVE"
    case importComicPageTooLarge = "E_IMPORT_COMIC_PAGE_TOO_LARGE"
    case importDamagedPDF = "E_IMPORT_DAMAGED_PDF"
    case importPasswordProtectedPDF = "E_IMPORT_PASSWORD_PROTECTED_PDF"
    case importEmptyPDF = "E_IMPORT_EMPTY_PDF"
    case importDRMProtectedEPUB = "E_IMPORT_DRM_PROTECTED_EPUB"
    case importDamagedEPUB = "E_IMPORT_DAMAGED_EPUB"
    case importEPUBLimitExceeded = "E_IMPORT_EPUB_LIMIT_EXCEEDED"
    case importHTMLTooLarge = "E_IMPORT_HTML_TOO_LARGE"
    case importDRMProtectedDocument = "E_IMPORT_DRM_PROTECTED_DOCUMENT"
    case importMarkdownTooLarge = "E_IMPORT_MARKDOWN_TOO_LARGE"
    case importDamagedDocument = "E_IMPORT_DAMAGED_DOCUMENT"
    case importDocumentLimitExceeded = "E_IMPORT_DOCUMENT_LIMIT_EXCEEDED"
    case importUnsupportedDocument = "E_IMPORT_UNSUPPORTED_DOCUMENT"
    case importFormatMismatch = "E_IMPORT_FORMAT_MISMATCH"
    case importFolderUnsupported = "E_IMPORT_FOLDER_UNSUPPORTED"
    case importUnknownType = "E_IMPORT_UNKNOWN_TYPE"
    case importFailed = "E_IMPORT_FAILED"
    case importRequiresPro = "E_IMPORT_REQUIRES_PRO"

    case libraryUnavailable = "E_LIBRARY_UNAVAILABLE"
    case libraryBookNotFound = "E_LIBRARY_BOOK_NOT_FOUND"
    case libraryDuplicateID = "E_LIBRARY_DUPLICATE_ID"
    case libraryEmptyTitle = "E_LIBRARY_EMPTY_TITLE"
    case libraryTextRecoveryPending = "E_LIBRARY_TEXT_RECOVERY_PENDING"

    case fileAccessOriginalUnavailable = "E_FILE_ACCESS_ORIGINAL_UNAVAILABLE"
    case fileAccessBookmarkUnavailable = "E_FILE_ACCESS_BOOKMARK_UNAVAILABLE"
    case fileAccessOriginalChanged = "E_FILE_ACCESS_ORIGINAL_CHANGED"
    case fileAccessNotLinked = "E_FILE_ACCESS_NOT_LINKED"

    case cancelled = "E_CANCELLED"
    case unknown = "E_UNKNOWN"

    public var domain: ReaderErrorDomain {
        switch self {
        case .importUnsupported, .importInvalidFile, .importEmptyFile, .importCouldNotCopy, .importCouldNotSave,
             .importAlreadyPresent, .importInsufficientStorage, .importRecoveryConflict, .importUnsupportedArchive,
             .importComicWithoutImages, .importComicImagesUnreadable, .importDamagedArchive, .importArchiveLimitExceeded,
             .importEncryptedArchive, .importComicPageTooLarge, .importDamagedPDF, .importPasswordProtectedPDF,
             .importEmptyPDF, .importDRMProtectedEPUB, .importDamagedEPUB, .importEPUBLimitExceeded, .importHTMLTooLarge,
             .importDRMProtectedDocument, .importMarkdownTooLarge, .importDamagedDocument, .importDocumentLimitExceeded,
             .importUnsupportedDocument, .importFormatMismatch, .importFolderUnsupported, .importUnknownType,
             .importFailed, .importRequiresPro:
            return .fileImport
        case .libraryUnavailable, .libraryBookNotFound, .libraryDuplicateID, .libraryEmptyTitle, .libraryTextRecoveryPending:
            return .libraryStore
        case .fileAccessOriginalUnavailable, .fileAccessBookmarkUnavailable, .fileAccessOriginalChanged, .fileAccessNotLinked:
            return .bookFileAccess
        case .cancelled, .unknown:
            return .system
        }
    }

    public var isPermanentInboxRejection: Bool {
        switch self {
        case .importUnsupported, .importUnknownType, .importFolderUnsupported, .importEmptyFile, .importUnsupportedArchive,
             .importComicWithoutImages, .importComicImagesUnreadable, .importDamagedArchive, .importArchiveLimitExceeded,
             .importEncryptedArchive, .importComicPageTooLarge, .importDamagedPDF, .importPasswordProtectedPDF, .importEmptyPDF,
             .importDamagedEPUB, .importDRMProtectedEPUB, .importEPUBLimitExceeded, .importHTMLTooLarge, .importDamagedDocument,
             .importDRMProtectedDocument, .importMarkdownTooLarge, .importDocumentLimitExceeded, .importUnsupportedDocument,
             .importFormatMismatch:
            return true
        default:
            return false
        }
    }

    public var isCancellation: Bool { self == .cancelled }
}
