import ReaderCore

extension FileImportError {
    var errorCode: ReaderErrorCode {
        switch self {
        case .unsupported: return .importUnsupported
        case .invalidFile: return .importInvalidFile
        case .emptyFile: return .importEmptyFile
        case .couldNotCopy: return .importCouldNotCopy
        case .couldNotSave: return .importCouldNotSave
        case .alreadyPresent: return .importAlreadyPresent
        case .insufficientStorage: return .importInsufficientStorage
        case .recoveryConflict: return .importRecoveryConflict
        case .unsupportedArchive: return .importUnsupportedArchive
        case .comicWithoutImages: return .importComicWithoutImages
        case .comicImagesUnreadable: return .importComicImagesUnreadable
        case .damagedArchive: return .importDamagedArchive
        case .archiveLimitExceeded: return .importArchiveLimitExceeded
        case .encryptedArchive: return .importEncryptedArchive
        case .comicPageTooLarge: return .importComicPageTooLarge
        case .damagedPDF: return .importDamagedPDF
        case .passwordProtectedPDF: return .importPasswordProtectedPDF
        case .emptyPDF: return .importEmptyPDF
        case .drmProtectedEPUB: return .importDRMProtectedEPUB
        case .damagedEPUB: return .importDamagedEPUB
        case .epubLimitExceeded: return .importEPUBLimitExceeded
        case .htmlTooLarge: return .importHTMLTooLarge
        case .drmProtectedDocument: return .importDRMProtectedDocument
        case .markdownTooLarge: return .importMarkdownTooLarge
        case .damagedDocument: return .importDamagedDocument
        case .documentLimitExceeded: return .importDocumentLimitExceeded
        case .unsupportedDocument: return .importUnsupportedDocument
        case .formatMismatch: return .importFormatMismatch
        case .folderUnsupported: return .importFolderUnsupported
        case .unknownType: return .importUnknownType
        case .failed: return .importFailed
        case .requiresPro: return .importRequiresPro
        }
    }
}

extension LibraryStoreError {
    var errorCode: ReaderErrorCode {
        switch self {
        case .unavailable: return .libraryUnavailable
        case .bookNotFound: return .libraryBookNotFound
        case .duplicateID: return .libraryDuplicateID
        case .emptyTitle: return .libraryEmptyTitle
        case .textRecoveryPending: return .libraryTextRecoveryPending
        }
    }
}

extension BookFileAccessError {
    var errorCode: ReaderErrorCode {
        switch self {
        case .originalUnavailable: return .fileAccessOriginalUnavailable
        case .bookmarkUnavailable: return .fileAccessBookmarkUnavailable
        case .originalChanged: return .fileAccessOriginalChanged
        case .notLinked: return .fileAccessNotLinked
        }
    }
}
