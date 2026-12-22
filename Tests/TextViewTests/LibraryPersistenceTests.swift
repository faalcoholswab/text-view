import ReaderCore
import SwiftData
import TextEngine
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

    func testFailedRecoveryKeepsTheOnlyCopyOfTheBook() async throws {
        _ = try LibraryPaths.directory(create: true)
        let bytes = Data("The only copy.\n".utf8)
        let book = copied(size: UInt64(bytes.count))
        let file = try BookFileAccess.managedURL(for: book)
        try bytes.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }

        let verified = try await RecoveryContentCheck.verify(book)
        XCTAssertThrowsError(try LibraryStoreActor.replaceOriginal(with: verified, bookID: book.id) {
            throw CocoaError(.fileWriteOutOfSpace)
        }) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace) }
        verified.discard()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testRestoredRecordFollowsATextFileConvertedAfterTheBackup() async throws {
        let writer = try store()
        let cp949 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x0422)))
        let bytes = try XCTUnwrap("가나다라 마바사\n".data(using: cp949))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try bytes.write(to: source, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try await FileImportService.importFile(source, origin: .picker, replacing: nil, into: writer)
        try await writer.setEncoding(TextEncodingKind.cp949.rawValue, for: original.id)
        _ = try await writer.addBookmark(Bookmark(bookID: original.id, byteOffset: 4, previewText: "다라"))
        let file = try BookFileAccess.managedURL(for: original)
        let backups = try TextConversionPaths.store(create: true)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? backups.discardPreparation(bookID: original.id.uuidString)
        }
        let identity = try XCTUnwrap(FileIdentity(of: file))
        let prepared = try await TextUTF8Converter.prepareConversion(
            of: file, bookID: original.id.uuidString, encoding: .cp949, originalPreferredEncodingID: nil,
            expectedSourceSHA256: XCTUnwrap(original.contentSHA256), store: backups
        )
        let converted = try await writer.commitTextConversion(prepared, replacing: identity)
        let movedMarks = try await writer.savedBookmarks(for: original.id)
        XCTAssertEqual(movedMarks.map(\.byteOffset), [6])
        let readAt = Date(timeIntervalSinceReferenceDate: 1_000)
        try await writer.rewindForTesting(original, bookmarkOffset: 4, readAt: readAt)

        try await writer.reconcileRestoredStore()

        let selection = try await writer.readingSelection(original.id)
        XCTAssertEqual(selection.book.fileSizeBytes, converted.fileSizeBytes)
        XCTAssertEqual(selection.book.contentSHA256, converted.contentSHA256)
        XCTAssertEqual(selection.book.preferredEncodingID, TextEncodingKind.utf8.rawValue)
        XCTAssertEqual(selection.progress?.byteOffset, 6)
        XCTAssertEqual(selection.progress?.updatedAt, readAt)
        let noteDates = try await writer.annotationDatesForTesting(original.id)
        XCTAssertEqual(noteDates, [readAt])
        let restoredMarks = try await writer.savedBookmarks(for: original.id)
        XCTAssertEqual(restoredMarks.map(\.byteOffset), [6])
    }

    func testRestoredStoreFollowsVaultFilesInsteadOfOldFlags() async throws {
        let writer = try store()
        _ = try LibraryPaths.directory(create: true)
        _ = try LibraryPaths.secretDirectory(create: true)
        let hiddenLater = copied(size: 4)
        let shownLater = copied(size: 4, isVault: true)
        let unknown = copied(size: 4, isVault: true)
        var hidden = hiddenLater
        hidden.isSecretVault = true
        hidden.relativePath = "Library/.secret/\(hidden.id.uuidString).txt"
        var shown = shownLater
        shown.isSecretVault = false
        shown.relativePath = "Library/\(shown.id.uuidString).txt"
        var mismatched = copied(size: 4)
        mismatched.isSecretVault = true
        var mismatchedInVault = mismatched
        mismatchedInVault.relativePath = "Library/.secret/\(mismatched.id.uuidString).txt"
        let files = try [hidden, shown, unknown, mismatchedInVault].map { try BookFileAccess.managedURL(for: $0) }
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        for file in files { try Data("text".utf8).write(to: file, options: .withoutOverwriting) }
        try await writer.insertForTesting([hiddenLater, shownLater, mismatched])

        try await writer.reconcileRestoredStore()
        try await writer.reconcileRestoredStore()

        let books = try await writer.catalogSnapshot().all.map(\.book)
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        XCTAssertEqual(byID[hidden.id]?.isSecretVault, true)
        XCTAssertEqual(byID[hidden.id]?.relativePath, hidden.relativePath)
        XCTAssertEqual(byID[shown.id]?.isSecretVault, false)
        XCTAssertEqual(byID[shown.id]?.relativePath, shown.relativePath)
        XCTAssertEqual(byID[unknown.id]?.isSecretVault, true)
        XCTAssertEqual(byID[unknown.id]?.contentSHA256, "982d9e3eb996f559e633f4d194def3761d909f5a3b647d1a851fead67c32c9d1")
        XCTAssertEqual(byID[mismatched.id]?.isSecretVault, true)
        XCTAssertEqual(byID[mismatched.id]?.relativePath, mismatchedInVault.relativePath)
    }

    private func copied(size: UInt64, isVault: Bool = false) -> Book {
        let id = UUID()
        return Book(
            id: id, title: "Copy", format: .plainText, relativePath: "Library/\(isVault ? ".secret/" : "")\(id.uuidString).txt",
            fileSizeBytes: size, isSecretVault: isVault
        )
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
    func annotationDatesForTesting(_ id: UUID) throws -> [Date] {
        try recordedProgressBook(id).annotations.map(\.updatedAt)
    }

    func rewindForTesting(_ book: Book, bookmarkOffset: UInt64, readAt: Date) throws {
        let record = try recordedProgressBook(book.id)
        record.fileSizeBytes = Int64(clamping: book.fileSizeBytes)
        record.contentSHA256 = book.contentSHA256
        record.preferredEncodingID = TextEncodingKind.cp949.rawValue
        record.lastTextReplacementID = nil
        for mark in record.bookmarks { mark.byteOffset = Int64(bookmarkOffset) }
        record.progressByteOffset = Int64(bookmarkOffset)
        record.progressFraction = Double(bookmarkOffset) / Double(book.fileSizeBytes)
        record.progressUpdatedAt = readAt
        let note = AnnotationRecord(BookAnnotation(
            bookID: book.id, kind: .note, anchor: .textByteRange(start: 4, end: 8), selectedText: "다라",
            noteText: "메모", color: .yellow, createdAt: readAt, updatedAt: readAt
        ))
        note.book = record
        modelContext.insert(note)
        try save()
    }

    func insertForTesting(_ books: [Book]) throws {
        for book in books { modelContext.insert(BookRecord(book)) }
        try save()
    }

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
