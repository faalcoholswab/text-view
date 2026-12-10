import Foundation
import ReaderCore
import XCTest

final class ImportCommitPolicyTests: XCTestCase {
    func testDuplicateReturnsExistingBookWithoutAdmissionOrWriting() async throws {
        let existing = Book(title: "Original", format: .plainText, relativePath: "Library/original.txt", fileSizeBytes: 12)
        let result = try await ImportCommitPolicy.commit(
            replacing: false,
            duplicate: { existing },
            admit: { XCTFail("Duplicate should bypass admission"); return nil },
            checkCancellation: { XCTFail("Duplicate should return before checking cancellation") },
            persistJournal: { XCTFail("Duplicate should not write a journal") },
            install: { XCTFail("Duplicate should not replace the existing book"); return existing }
        )
        XCTAssertEqual(result.book, existing)
        XCTAssertTrue(result.reused)
    }

    func testAdmissionMayReuseABookInTheOtherStorageMode() async throws {
        let existing = Book(
            title: "Linked", format: .pdf, relativePath: "", fileSizeBytes: 12, storageMode: .linked
        )
        var events: [String] = []
        let result = try await ImportCommitPolicy.commit(
            replacing: false,
            duplicate: { events.append("duplicate"); return nil },
            admit: { events.append("admit"); return existing },
            checkCancellation: { XCTFail("Reuse should return without a write") },
            persistJournal: { XCTFail("Reuse should not write a journal") },
            install: { XCTFail("Reuse should not create another book"); return existing }
        )
        XCTAssertEqual(result.book, existing)
        XCTAssertTrue(result.reused)
        XCTAssertEqual(events, ["duplicate", "admit"])
    }

    func testNewBookIsAdmittedThenJournaledBeforeInstall() async throws {
        let book = Book(title: "New", format: .pdf, relativePath: "Library/new.pdf", fileSizeBytes: 20)
        var events: [String] = []
        let result = try await ImportCommitPolicy.commit(
            replacing: false,
            duplicate: { events.append("duplicate"); return nil },
            admit: { events.append("admit"); return nil },
            checkCancellation: { events.append("cancellation") },
            persistJournal: { events.append("journal") },
            install: { events.append("install"); return book }
        )
        XCTAssertEqual(events, ["duplicate", "admit", "cancellation", "journal", "install"])
        XCTAssertEqual(result.book, book)
        XCTAssertFalse(result.reused)
    }

    func testCancelledReplacementNeverWritesAJournalOrInstalls() async {
        do {
            _ = try await ImportCommitPolicy.commit(
                replacing: true,
                duplicate: { XCTFail("Replacement should not search for duplicates"); return nil },
                admit: { XCTFail("Replacement should not require new-book admission"); return nil },
                checkCancellation: { throw CancellationError() },
                persistJournal: { XCTFail("Cancelled import left a replayable journal") },
                install: { throw TestFailure.unexpectedInstall }
            )
            XCTFail("Cancellation was swallowed")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testJournalFailureDoesNotInstallTheBook() async {
        do {
            _ = try await ImportCommitPolicy.commit(
                replacing: true, duplicate: { nil }, admit: { nil }, checkCancellation: {},
                persistJournal: { throw TestFailure.journalWrite },
                install: { throw TestFailure.unexpectedInstall }
            )
            XCTFail("The failed journal was ignored")
        } catch TestFailure.journalWrite {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private enum TestFailure: Error { case journalWrite, unexpectedInstall }
}
