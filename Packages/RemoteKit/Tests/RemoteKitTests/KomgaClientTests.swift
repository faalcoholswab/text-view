import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class KomgaClientTests: XCTestCase {
    func testProgressSnapshotDecodesPageCountAndServerTimestamp() async throws {
        let server = try makeServer(.komga, "https://komga.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"id":"B1","name":"Tale","media":{"pagesCount":20},"readProgress":{"page":7,"completed":false,"lastModified":"1970-01-01T00:01:40Z"}}"#),
        ])
        let client = KomgaClient(transport: transport, credential: nil)
        let item = RemoteItem.ID(serverID: server.id, key: "book/B1")
        let state = try await client.readProgressState(for: item, on: server)
        XCTAssertEqual(state.pageCount, 20)
        XCTAssertEqual(state.position, .init(pageIndex: 6, completed: false, updatedAt: Date(timeIntervalSince1970: 100),
                                            serverVersion: "1970-01-01T00:01:40Z"))
    }

    func testReflowableEPUBSkipsPagePatchesButCanMarkRead() async throws {
        let server = try makeServer(.komga, "https://komga.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"id":"B1","name":"Tale","media":{"mediaType":"application/epub+zip","pagesCount":20,"epubDivinaCompatible":false}}"#),
            .text(200, #"{"id":"B2","name":"Tale","media":{"mediaType":"application/epub+zip","pagesCount":20,"epubDivinaCompatible":true}}"#),
            .status(204),
        ])
        let client = KomgaClient(transport: transport, credential: nil)
        let item = RemoteItem.ID(serverID: server.id, key: "book/B1")
        let fixed = RemoteItem.ID(serverID: server.id, key: "book/B2")
        let book = Book(title: "Tale", format: .epub, relativePath: "fixture", fileSizeBytes: 512)
        let reflowable = try await client.readProgressState(for: item, on: server)
        let fixedLayout = try await client.readProgressState(for: fixed, on: server)
        let partial = ReadingProgress(bookID: book.id, location: .init(chapterIndex: 1, chapterProgress: 0.5), chapterCount: 4)
        XCTAssertNil(RemoteProgressMapping.push(partial, book: book, against: reflowable))
        XCTAssertNotNil(RemoteProgressMapping.push(partial, book: book, against: fixedLayout))

        let finished = ReadingProgress(bookID: book.id, location: .init(chapterIndex: 3, chapterProgress: 1), chapterCount: 4)
        let position = try XCTUnwrap(RemoteProgressMapping.push(finished, book: book, against: reflowable))
        let payload = try XCTUnwrap(RemoteProgressMapping.komgaPayload(position))
        try await client.updateReadProgress(payload, for: item, on: server)
        let patch = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(patch.method, "PATCH")
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(patch.body)) as? [String: Bool]
        XCTAssertEqual(json, ["completed": true])
    }

    func testBrowseAndRoundTripProgress() async throws {
        let server = try makeServer(.komga, "https://komga.example.test/catalog")
        let book = #"{"id":"B1","name":"file","url":"file:///books/Tale.cbz","sizeBytes":4,"metadata":{"title":"Tale"},"readProgress":{"page":7,"completed":false}}"#
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": #"Basic realm="Komga""#]),
            .text(200, #"[{"id":"L1","name":"Comics"}]"#),
            .text(200, #"{"content":[{"id":"S1","name":"Tales"}],"totalPages":2,"last":false}"#),
            .text(200, #"{"content":[],"totalPages":2,"last":true}"#),
            .text(200, #"{"content":[\#(book)],"totalPages":1,"last":true}"#),
            .text(200, "jpeg"), .text(200, "file"), .text(200, book), .status(204), .status(204),
        ])
        let credential = RemoteCredential(username: "reader", password: "example")
        let client = try XCTUnwrap(RemoteLibraryFactory.make(for: server, credential: credential,
                                                            transport: transport) as? KomgaClient)
        let libraries = try await client.list(nil, on: server)
        let collection = try XCTUnwrap(libraries.items.first)
        XCTAssertEqual(collection.name, "Comics")
        let series = try await client.list(collection.id, on: server)
        let seriesItem = try XCTUnwrap(series.items.first)
        let next = try await client.list(try XCTUnwrap(series.nextPage), on: server)
        XCTAssertNil(next.nextPage)
        let books = try await client.list(seriesItem.id, on: server)
        let item = try XCTUnwrap(books.items.first)
        XCTAssertEqual(item.name, "Tale.cbz")
        XCTAssertEqual(item.byteCount, 4)
        let cover = try await client.thumbnail(for: item, on: server, maxBytes: 4)
        XCTAssertEqual(cover, Data("jpeg".utf8))
        let target = try makeScratchDirectory().appendingPathComponent("tale")
        try await client.download(item.id, from: server, to: target, maxBytes: 4)
        XCTAssertEqual(try Data(contentsOf: target), Data("file".utf8))
        let progress = try await client.readProgress(for: item.id, on: server)
        XCTAssertEqual(progress, .init(page: 7, completed: false))
        try await client.updateReadProgress(.init(completed: true), for: item.id, on: server)
        try await client.clearReadProgress(for: item.id, on: server)

        let requests = transport.requests
        XCTAssertEqual(requests.map(\.method), Array(repeating: "GET", count: 8) + ["PATCH", "DELETE"])
        XCTAssertEqual(requests.map { $0.url.path }, [
            "/catalog/api/v1/libraries", "/catalog/api/v1/libraries", "/catalog/api/v1/series", "/catalog/api/v1/series",
            "/catalog/api/v1/series/S1/books", "/catalog/api/v1/books/B1/thumbnail", "/catalog/api/v1/books/B1/file",
            "/catalog/api/v1/books/B1", "/catalog/api/v1/books/B1/read-progress", "/catalog/api/v1/books/B1/read-progress",
        ])
        XCTAssertTrue(requests[2].url.query?.contains("library_id=L1") == true)
        XCTAssertTrue(requests[3].url.query?.contains("page=1") == true)
        XCTAssertEqual(requests[1][header: "authorization"], "Basic " + Data("reader:example".utf8).base64EncodedString())
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(requests[8].body)) as? [String: Bool]
        XCTAssertEqual(json, ["completed": true])
    }
}
