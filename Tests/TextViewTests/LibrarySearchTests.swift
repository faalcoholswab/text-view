import ReaderCore
import SwiftData
import TextEngine
import XCTest
@testable import TextView

final class LibrarySearchTests: XCTestCase {
    @MainActor
    func testRepeatedSearchRequiresAnUnchangedPublicCopyAndTheSameQuery() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("old".utf8).write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try XCTUnwrap(FileIdentity(of: url))
        let index = LibraryTextSearchIndex()
        let book = Book(title: "A", format: .plainText, relativePath: "A.txt", fileSizeBytes: 3)
        let secret = Book(title: "B", format: .plainText, relativePath: "B.txt", fileSizeBytes: 3, isSecretVault: true)
        _ = index.begin("new")
        for source in [book, secret] {
            index.record(.init(book: source, file: file, limit: 5, matches: []))
        }
        let previous = index.begin("new")
        XCTAssertNil(previous[secret.id])
        let miss = try XCTUnwrap(previous[book.id])
        XCTAssertTrue(miss.reusable(for: book, file: file, remaining: 5))
        try Data("new".utf8).write(to: url, options: .atomic)
        let changed = try XCTUnwrap(FileIdentity(of: url))
        XCTAssertFalse(miss.reusable(for: book, file: changed, remaining: 5))
        index.record(miss)
        XCTAssertTrue(index.begin("old").isEmpty)
    }

    func testSignatureIsKeptOnlyForTheUnchangedPublicBook() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("old".utf8).write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try XCTUnwrap(FileIdentity(of: url))
        let book = Book(title: "A", format: .plainText, relativePath: "A.txt", fileSizeBytes: 3)
        let secret = Book(title: "B", format: .plainText, relativePath: "B.txt", fileSizeBytes: 3, isSecretVault: true)
        defer { try? LibrarySearchSignatureStore.remove([book.id, secret.id]) }
        let signature = SearchSignature.Builder().finish()
        for source in [book, secret] {
            LibrarySearchSignatureStore.save(signature, for: source, file: file, at: url)
        }
        XCTAssertEqual(LibrarySearchSignatureStore.load(for: book, file: file), signature)
        XCTAssertNil(LibrarySearchSignatureStore.load(for: secret, file: file))
        var reencoded = book
        reencoded.preferredEncodingID = "cp949"
        XCTAssertNil(LibrarySearchSignatureStore.load(for: reencoded, file: file))
        try Data("new".utf8).write(to: url, options: .atomic)
        let changed = try XCTUnwrap(FileIdentity(of: url))
        XCTAssertNil(LibrarySearchSignatureStore.load(for: book, file: changed))
        try LibrarySearchSignatureStore.remove([book.id])
        XCTAssertNil(LibrarySearchSignatureStore.load(for: book, file: file))
        let fence = PublicBookCacheFence.reserve(bookIDs: [book.id])
        LibrarySearchSignatureStore.save(signature, for: book, file: changed, at: url)
        PublicBookCacheFence.release(fence)
        XCTAssertNil(LibrarySearchSignatureStore.load(for: book, file: changed))
    }

    func testSearchFindsWordsAfterAnAbsentWordRecordedTheBook() async throws {
        for (extensionName, first) in [("txt", "고양이"), ("md", "고양이"), ("md", "\u{FEFF}")] {
            try await checkSearch(extensionName: extensionName, first: first)
        }
    }

    private func checkSearch(extensionName: String, first: String) async throws {
        let schema = Schema(versionedSchema: LibraryCurrentSchema.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let store = try LibraryStoreActor(modelContainer: ModelContainer(for: schema, configurations: [config]))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".\(extensionName)")
        try Data("비가 그쳤다. 소년은 오래된 등대를 바라보았다.\n".utf8).write(to: source, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: source) }
        let book = try await FileImportService.importFile(source, origin: .picker, replacing: nil, into: store)
        let managed = try BookFileAccess.managedURL(for: book)
        defer {
            try? FileManager.default.removeItem(at: managed)
            try? LibrarySearchSignatureStore.remove([book.id])
        }
        func search(_ query: String) async throws -> [LibraryTextSearchMatch] {
            try await LibraryTextSearch.search(
                query, book: book, store: store, remaining: 5, authorization: nil, previous: nil
            ).matches
        }
        let absent = try await search(first)
        XCTAssertTrue(absent.isEmpty)
        let file = try XCTUnwrap(FileIdentity(of: managed))
        XCTAssertEqual(LibrarySearchSignatureStore.load(for: book, file: file) != nil, first == "고양이")
        let found = try await search("등대")
        XCTAssertEqual(found.map(\.snippet.match), ["등대"])
        XCTAssertEqual(found.first?.snippet.text, "소년은 오래된 등대를 바라보았다.")
    }
}
