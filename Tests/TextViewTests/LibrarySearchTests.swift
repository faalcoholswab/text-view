import ReaderCore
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
}
