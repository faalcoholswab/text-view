import Foundation
import ReaderCore
import XCTest

final class ImportCommitPolicyTests: XCTestCase {
    func testDuplicateReturnsExistingBookWithoutWriting() async throws {
        let existing = Book(title: "Original", format: .plainText, relativePath: "Library/original.txt", fileSizeBytes: 12)
        let result = try await ImportCommitPolicy.commit(
            replacing: false,
            duplicate: { existing },
            checkCancellation: { XCTFail("Duplicate should return before checking cancellation") },
            persistJournal: { XCTFail("Duplicate should not write a journal") },
            install: { XCTFail("Duplicate should not replace the existing book"); return existing }
        )
        XCTAssertEqual(result.book, existing)
        XCTAssertTrue(result.reused)
    }

    func testNewBookIsJournaledBeforeInstall() async throws {
        let book = Book(title: "New", format: .pdf, relativePath: "Library/new.pdf", fileSizeBytes: 20)
        var events: [String] = []
        let result = try await ImportCommitPolicy.commit(
            replacing: false,
            duplicate: { events.append("duplicate"); return nil },
            checkCancellation: { events.append("cancellation") },
            persistJournal: { events.append("journal") },
            install: { events.append("install"); return book }
        )
        XCTAssertEqual(events, ["duplicate", "cancellation", "journal", "install"])
        XCTAssertEqual(result.book, book)
        XCTAssertFalse(result.reused)
    }

    func testCancelledReplacementNeverWritesAJournalOrInstalls() async {
        do {
            _ = try await ImportCommitPolicy.commit(
                replacing: true,
                duplicate: { XCTFail("Replacement should not search for duplicates"); return nil },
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
                replacing: true, duplicate: { nil }, checkCancellation: {},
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
