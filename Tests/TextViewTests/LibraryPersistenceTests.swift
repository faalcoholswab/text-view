import ReaderCore
import SwiftData
import XCTest
@testable import TextView

final class LibraryPersistenceTests: XCTestCase {
    private func store() throws -> LibraryStoreActor {
        let schema = Schema(versionedSchema: LibraryCurrentSchema.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try LibraryStoreActor(modelContainer: ModelContainer(for: schema, configurations: [config]))
    }

    func testReimportPreservesTheOriginalBookAndBookmark() async throws {
        let writer = try store()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("A book for reimport.\n".utf8).write(to: source, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try await FileImportService.importFile(source, origin: .picker, replacing: nil, into: writer)
        let managed = try BookFileAccess.managedURL(for: original)
        defer { try? FileManager.default.removeItem(at: managed) }
        let mark = Bookmark(bookID: original.id, byteOffset: 2, previewText: "book")
        _ = try await writer.addBookmark(mark)
        let duplicate = try await FileImportService.importFile(source, origin: .picker, replacing: nil, into: writer)
        if duplicate.id != original.id {
            try FileManager.default.removeItem(at: BookFileAccess.managedURL(for: duplicate))
        }
        XCTAssertEqual(duplicate.id, original.id)
        let bookmarks = try await writer.savedBookmarks(for: original.id)
        XCTAssertEqual(bookmarks, [mark])
    }

    func testPendingTextReplacementBlocksBothOpeningAndSaving() async throws {
        let writer = try store()
        let book = Book(title: "Pending", format: .plainText, relativePath: "", fileSizeBytes: 42, storageMode: .linked)
        _ = try await writer.commitLinkedImport(book, bookmarkData: Data())
        let backups = try TextConversionPaths.store(create: true)
        try backups.writeJournal(.init(
            kind: .convert, bookID: book.id.uuidString, transactionID: UUID(), fromByteCount: 42,
            fromSHA256: "before", toByteCount: 50, toSHA256: "after", toEncodingID: nil
        ))
        defer { try? backups.removeJournal(bookID: book.id.uuidString) }
        do {
            _ = try await writer.readingSelection(book.id)
            XCTFail("Opened during text replacement")
        } catch LibraryStoreError.textRecoveryPending {}
        do {
            _ = try await writer.updateProgress(
                ReadingProgress(bookID: book.id, byteOffset: 21, fraction: 0.5), checkingCompletion: false
            )
            XCTFail("Saved during text replacement")
        } catch LibraryStoreError.textRecoveryPending {}
    }

    func testFailedCloudBatchDoesNotPersistOrRetainPartialDeletes() async throws {
        let writer = try store()
        let folder = BookFolder(name: "Books")
        let tag = BookTag(name: "Travel")
        let collection = BookCollection(name: "Summer")
        try await writer.saveFolder(folder)
        try await writer.saveTag(tag)
        try await writer.saveCollection(collection)
        do {
            try await writer.interruptDeletion(folder.id, tag.id, collection.id)
            XCTFail("Expected interrupted batch")
        } catch is CancellationError {}
        try await writer.saveTag(BookTag(name: "Later"))
        let snapshot = try await writer.catalogSnapshot()
        XCTAssertEqual(snapshot.folders.map(\.id), [folder.id])
        XCTAssertTrue(snapshot.tags.contains { $0.id == tag.id })
        XCTAssertEqual(snapshot.collections.map(\.id), [collection.id])
    }

    func testRepeatedBookmarkDoesNotReportAnotherInsertion() async throws {
        let writer = try store()
        let book = Book(title: "A", format: .pdf, relativePath: "A.pdf", fileSizeBytes: 100, storageMode: .linked)
        _ = try await writer.commitLinkedImport(book, bookmarkData: Data())
        let inserted = try await writer.addBookmark(Bookmark(bookID: book.id, pageIndex: 3, previewText: "A"))
        let repeated = try await writer.addBookmark(Bookmark(bookID: book.id, pageIndex: 3, previewText: "B"))
        XCTAssertTrue(inserted)
        XCTAssertFalse(repeated)
    }
}

private extension LibraryStoreActor {
    func savedBookmarks(for id: UUID) throws -> [Bookmark] {
        try recordedProgressBook(id).bookmarks.map { $0.snapshot(bookID: id) }
    }

    func interruptDeletion(_ folder: UUID, _ tag: UUID, _ collection: UUID) throws {
        try withCloudBatch {
            try deleteFolder(folder)
            try deleteTag(tag)
            try deleteCollection(collection)
            throw CancellationError()
        }
    }
}
