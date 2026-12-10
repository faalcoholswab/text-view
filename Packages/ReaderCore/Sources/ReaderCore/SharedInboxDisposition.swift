import Foundation

public enum SharedInboxDisposition: Equatable, Sendable {
    case remove, retainForRetry

    public init(sharedErrorCode: ReaderErrorCode?) {
        self = sharedErrorCode?.isPermanentInboxRejection == false ? .retainForRetry : .remove
    }
}

public extension ReaderErrorCode {
    var isPermanentInboxRejection: Bool {
        switch self {
        case .importUnsupported, .importUnknownType, .importFolderUnsupported, .importEmptyFile, .importUnsupportedArchive,
             .importComicWithoutImages, .importComicImagesUnreadable, .importDamagedArchive, .importArchiveLimitExceeded,
             .importEncryptedArchive, .importComicPageTooLarge, .importDamagedPDF, .importPasswordProtectedPDF, .importEmptyPDF,
             .importDamagedEPUB, .importDRMProtectedEPUB, .importEPUBLimitExceeded, .importHTMLTooLarge, .importDamagedDocument,
             .importDRMProtectedDocument, .importMarkdownTooLarge, .importDocumentLimitExceeded, .importUnsupportedDocument,
             .importFormatMismatch:
            return true
        case .importInvalidFile, .importCouldNotCopy, .importCouldNotSave, .importAlreadyPresent, .importInsufficientStorage,
             .importRecoveryConflict, .importFailed, .importRequiresPro, .libraryUnavailable, .libraryBookNotFound,
             .libraryDuplicateID, .libraryEmptyTitle, .libraryTextRecoveryPending, .fileAccessOriginalUnavailable,
             .fileAccessBookmarkUnavailable, .fileAccessOriginalChanged, .fileAccessNotLinked, .cancelled, .unknown:
            return false
        }
    }

    var openURLInboxDisposition: SharedInboxDisposition { SharedInboxDisposition(sharedErrorCode: self) }
}
