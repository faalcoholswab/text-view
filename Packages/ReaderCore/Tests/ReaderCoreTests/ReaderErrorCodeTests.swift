import ReaderCore
import XCTest

final class ReaderErrorCodeTests: XCTestCase {
    private let expected: [(code: ReaderErrorCode, rawValue: String, domain: ReaderErrorDomain, permanent: Bool)] = [
        (.importUnsupported, "E_IMPORT_UNSUPPORTED", .fileImport, true),
        (.importInvalidFile, "E_IMPORT_INVALID_FILE", .fileImport, false),
        (.importEmptyFile, "E_IMPORT_EMPTY_FILE", .fileImport, true),
        (.importCouldNotCopy, "E_IMPORT_COULD_NOT_COPY", .fileImport, false),
        (.importCouldNotSave, "E_IMPORT_COULD_NOT_SAVE", .fileImport, false),
        (.importAlreadyPresent, "E_IMPORT_ALREADY_PRESENT", .fileImport, false),
        (.importInsufficientStorage, "E_IMPORT_INSUFFICIENT_STORAGE", .fileImport, false),
        (.importRecoveryConflict, "E_IMPORT_RECOVERY_CONFLICT", .fileImport, false),
        (.importUnsupportedArchive, "E_IMPORT_UNSUPPORTED_ARCHIVE", .fileImport, true),
        (.importComicWithoutImages, "E_IMPORT_COMIC_WITHOUT_IMAGES", .fileImport, true),
        (.importComicImagesUnreadable, "E_IMPORT_COMIC_IMAGES_UNREADABLE", .fileImport, true),
        (.importDamagedArchive, "E_IMPORT_DAMAGED_ARCHIVE", .fileImport, true),
        (.importArchiveLimitExceeded, "E_IMPORT_ARCHIVE_LIMIT_EXCEEDED", .fileImport, true),
        (.importEncryptedArchive, "E_IMPORT_ENCRYPTED_ARCHIVE", .fileImport, true),
        (.importComicPageTooLarge, "E_IMPORT_COMIC_PAGE_TOO_LARGE", .fileImport, true),
        (.importDamagedPDF, "E_IMPORT_DAMAGED_PDF", .fileImport, true),
        (.importPasswordProtectedPDF, "E_IMPORT_PASSWORD_PROTECTED_PDF", .fileImport, true),
        (.importEmptyPDF, "E_IMPORT_EMPTY_PDF", .fileImport, true),
        (.importDRMProtectedEPUB, "E_IMPORT_DRM_PROTECTED_EPUB", .fileImport, true),
        (.importDamagedEPUB, "E_IMPORT_DAMAGED_EPUB", .fileImport, true),
        (.importEPUBLimitExceeded, "E_IMPORT_EPUB_LIMIT_EXCEEDED", .fileImport, true),
        (.importHTMLTooLarge, "E_IMPORT_HTML_TOO_LARGE", .fileImport, true),
        (.importDRMProtectedDocument, "E_IMPORT_DRM_PROTECTED_DOCUMENT", .fileImport, true),
        (.importMarkdownTooLarge, "E_IMPORT_MARKDOWN_TOO_LARGE", .fileImport, true),
        (.importDamagedDocument, "E_IMPORT_DAMAGED_DOCUMENT", .fileImport, true),
        (.importDocumentLimitExceeded, "E_IMPORT_DOCUMENT_LIMIT_EXCEEDED", .fileImport, true),
        (.importUnsupportedDocument, "E_IMPORT_UNSUPPORTED_DOCUMENT", .fileImport, true),
        (.importFormatMismatch, "E_IMPORT_FORMAT_MISMATCH", .fileImport, true),
        (.importFolderUnsupported, "E_IMPORT_FOLDER_UNSUPPORTED", .fileImport, true),
        (.importUnknownType, "E_IMPORT_UNKNOWN_TYPE", .fileImport, true),
        (.importFailed, "E_IMPORT_FAILED", .fileImport, false),
        (.importRequiresPro, "E_IMPORT_REQUIRES_PRO", .fileImport, false),
        (.libraryUnavailable, "E_LIBRARY_UNAVAILABLE", .libraryStore, false),
        (.libraryBookNotFound, "E_LIBRARY_BOOK_NOT_FOUND", .libraryStore, false),
        (.libraryDuplicateID, "E_LIBRARY_DUPLICATE_ID", .libraryStore, false),
        (.libraryEmptyTitle, "E_LIBRARY_EMPTY_TITLE", .libraryStore, false),
        (.libraryTextRecoveryPending, "E_LIBRARY_TEXT_RECOVERY_PENDING", .libraryStore, false),
        (.fileAccessOriginalUnavailable, "E_FILE_ACCESS_ORIGINAL_UNAVAILABLE", .bookFileAccess, false),
        (.fileAccessBookmarkUnavailable, "E_FILE_ACCESS_BOOKMARK_UNAVAILABLE", .bookFileAccess, false),
        (.fileAccessOriginalChanged, "E_FILE_ACCESS_ORIGINAL_CHANGED", .bookFileAccess, false),
        (.fileAccessNotLinked, "E_FILE_ACCESS_NOT_LINKED", .bookFileAccess, false),
        (.cancelled, "E_CANCELLED", .system, false),
        (.unknown, "E_UNKNOWN", .system, false),
    ]

    func testEveryCodeHasItsOwnStableIdentifier() {
        XCTAssertEqual(Set(ReaderErrorCode.allCases), Set(expected.map(\.code)))
        XCTAssertEqual(Set(ReaderErrorCode.allCases.map(\.rawValue)).count, expected.count)
        for row in expected {
            XCTAssertEqual(row.code.rawValue, row.rawValue)
        }
    }

    func testCodeDomainMatchesItsIdentifierPrefix() {
        let prefixes: [ReaderErrorDomain: String] = [
            .fileImport: "E_IMPORT_", .libraryStore: "E_LIBRARY_", .bookFileAccess: "E_FILE_ACCESS_",
        ]
        for row in expected {
            XCTAssertEqual(row.code.domain, row.domain, row.rawValue)
            if let prefix = prefixes[row.domain] {
                XCTAssertTrue(row.code.rawValue.hasPrefix(prefix), row.rawValue)
            }
        }
    }

    func testInboxRejectionAndCancellationMatchTheirPolicies() {
        for row in expected {
            XCTAssertEqual(row.code.isPermanentInboxRejection, row.permanent, row.rawValue)
            XCTAssertEqual(row.code.isCancellation, row.rawValue == "E_CANCELLED", row.rawValue)
        }
    }
}
