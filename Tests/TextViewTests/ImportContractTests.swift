import ReaderCore
import XCTest
@testable import TextView

final class ImportContractTests: XCTestCase {
    func testLegacyJournalCannotAdoptOrDiscardUnverifiedFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transaction = UUID()
        let book = UUID()
        let metadata = ImportJournal.metadataFile(for: transaction, in: folder)
        let legacy = Data("""
        {"transaction":"\(transaction)","bookID":"\(book)","replacesMissing":false,"originalFilename":"old.txt",
         "title":"Old","extensionName":"txt","size":4,"addedAt":0}
        """.utf8)
        try legacy.write(to: metadata)
        let journal = try ImportJournal.read(metadata, transaction: transaction)
        let part = journal.part(in: folder)
        let bytes = Data("keep".utf8)
        try bytes.write(to: part)
        XCTAssertThrowsError(try journal.verifiedIdentity(at: part)) { error in
            guard case let FileImportError.recoveryConflict(id) = error else { return XCTFail("Expected conflict") }
            XCTAssertEqual(id, book)
        }
        XCTAssertEqual(try Data(contentsOf: part), bytes)
    }

    func testInboxDispositionDoesNotDependOnLocalizedFailureText() {
        let retry = FileImportError.failed(
            stage: .copy, detail: ImportFailureDetail(FileImportError.emptyFile.wireDescription)
        )
        let cases: [(FileImportError, ReaderErrorCode, SharedInboxDisposition)] = [
            (.emptyFile, .importEmptyFile, .remove),
            (.recoveryConflict(UUID()), .importRecoveryConflict, .retainForRetry),
            (.formatMismatch(expected: .pdf), .importFormatMismatch, .remove),
            (retry, .importFailed, .retainForRetry)
        ]
        for (error, code, disposition) in cases {
            XCTAssertEqual(error.errorCode, code)
            XCTAssertEqual(SharedInboxDisposition(sharedErrorCode: error.errorCode), disposition)
        }
        XCTAssertEqual(LibraryStoreError.textRecoveryPending.errorCode, .libraryTextRecoveryPending)
        XCTAssertEqual(BookFileAccessError.originalChanged.errorCode, .fileAccessOriginalChanged)
    }

    func testWiFiRejectionsKeepTheLegacyKoreanPayload() {
        XCTAssertEqual(FileImportError.emptyFile.wireDescription, "내용이 없는 파일은 서재에 추가할 수 없어요.")
        XCTAssertEqual(FileImportError.recoveryConflict(UUID()).wireDescription,
                       "파일 복구 충돌이 생겼어요. 확인할 수 없는 파일은 그대로 보관했어요.")
    }
}
