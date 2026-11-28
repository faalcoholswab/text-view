import Foundation
import ReaderCore
import RemoteKit
import XCTest

final class ScopedRemoteRangeTests: XCTestCase {
    func testKomgaRangesStartFromScopedFileURLAndKeepAuthenticatedRedirects() async throws {
        let server = try makeServer(.komga, "https://komga.example.test/catalog")
        let file = "/catalog/api/v1/books/B1/file"
        let archive = "/catalog/api/v1/books/B1/original"
        let redirect = MockHTTPTransport.Reply.status(302, headers: ["location": archive])
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": #"Basic realm="Komga""#]),
            redirect, partial("a", range: "bytes 0-0/6"),
            redirect, partial("abcdef", range: "bytes 0-5/6"),
        ])
        let library = KomgaClient(transport: transport, credential: .init(username: "reader", password: "example"))
        let item = RemoteItem.ID(serverID: server.id, key: "book/B1")

        let reader = try await RemoteRangeReader.openHTTP(item, on: server, library: library)
        let bytes = try await reader.read(at: 2, count: 3)
        XCTAssertEqual(bytes, Data("cde".utf8))
        XCTAssertEqual(transport.requests.map(\.url.path), [file, file, archive, file, archive])
        let basic = "Basic " + Data("reader:example".utf8).base64EncodedString()
        XCTAssertEqual(transport.requests.dropFirst().map { $0[header: "authorization"] }, [basic, basic, basic, basic])
        XCTAssertEqual(transport.requests.map { $0[header: "range"] },
                       ["bytes=0-0", "bytes=0-0", "bytes=0-0", "bytes=0-5", "bytes=0-5"])
    }

    func testKavitaRenewsBearerForBlockAfterSuccessfulRangeProbe() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"token":"old.jwt"}"#), partial("a", range: "bytes 0-0/6"),
            .status(401), .text(200, #"{"token":"new.jwt"}"#), partial("abcdef", range: "bytes 0-5/6"),
        ])
        let library = KavitaClient(for: server, transport: transport, credential: .init(username: "reader", password: "example"))
        let item = RemoteItem.ID(serverID: server.id, key: "chapter/31")

        let reader = try await RemoteRangeReader.openHTTP(item, on: server, library: library)
        let bytes = try await reader.read(at: 4, count: 2)
        XCTAssertEqual(bytes, Data("ef".utf8))
        let requests = transport.requests
        XCTAssertEqual(requests.map { $0[header: "authorization"] },
                       [nil, "Bearer old.jwt", "Bearer old.jwt", nil, "Bearer new.jwt"])
        let downloads = requests.filter { $0.url.path == "/api/Download/chapter" }
        XCTAssertEqual(downloads.map { $0.url.query }, Array(repeating: "chapterId=31", count: 3))
        XCTAssertEqual(downloads.map { $0[header: "range"] }, ["bytes=0-0", "bytes=0-5", "bytes=0-5"])
        XCTAssertEqual(downloads.map { $0[header: "if-match"] }, [nil, "\"original\"", "\"original\""])
    }

    func testKavitaDownloadRequestKeepsBearerInsideMountOnRangeRedirect() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test/reader")
        let item = RemoteItem.ID(serverID: server.id, key: "chapter/31")
        let chapter = "/reader/api/Download/chapter"
        let outside = "/other/archive"
        let redirect = MockHTTPTransport.Reply.status(302, headers: ["location": outside])
        let scoped = MockHTTPTransport(replies: [.text(200, #"{"token":"fixture.jwt"}"#), redirect])
        let library = KavitaClient(for: server, transport: scoped, credential: .init(kavitaAPIKey: "fixture"))
        let request = try await library.downloadRequest(for: item, on: server)
        XCTAssertNil(request[header: "authorization"])
        XCTAssertTrue(scoped.requests.isEmpty)

        let unscoped = MockHTTPTransport(replies: [redirect, partial("a", range: "bytes 0-0/1")])
        _ = try await RemoteRangeReader.openHTTP(RemoteRangeRequest(request), item: item, on: server,
                                                 credential: nil, transport: unscoped)
        XCTAssertEqual(unscoped.requests.map(\.url.path), [chapter, outside])
        XCTAssertTrue(unscoped.requests.allSatisfy { $0[header: "authorization"] == nil })

        await assertThrows(.redirectRejected) {
            _ = try await RemoteRangeReader.openHTTP(item, on: server, library: library)
        }
        XCTAssertEqual(scoped.requests.map(\.url.path), ["/reader/api/Plugin/authenticate", chapter])
        XCTAssertEqual(scoped.requests.map { $0[header: "authorization"] }, [nil, "Bearer fixture.jwt"])
    }

    private func partial(_ body: String, range: String) -> MockHTTPTransport.Reply {
        .text(206, body, headers: ["content-range": range, "etag": "\"original\""])
    }
}
