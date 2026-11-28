import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

// The scripted transport never resolves a name or opens a socket.
extension MockHTTPTransport: OPDSPublicPeerTransport {
    func enforcesPublicPeer(forHost host: String) -> Bool { true }
}

private struct URLOnlyTransport: RemoteHTTPTransport {
    let mock: MockHTTPTransport

    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        try await mock.send(request)
    }
}

final class R1bOPDSTests: XCTestCase {
    func testUnsafeOPDSDestinationsAreRejectedBeforeTheExchange() async throws {
        let server = try makeServer(.opds, "https://catalog.example.test/books/feed")
        let file = try makeScratchDirectory().appendingPathComponent("book")
        let transport = MockHTTPTransport(replies: [])
        let client = OPDSClient(transport: transport, credential: mufasa)
        let blocked = [
            "http://catalog.example.test/book", "http://8.8.8.8/book",
            "https://127.0.0.1/book", "https://127.1/book", "https://localhost./book",
            "https://10.0.0.1/book", "https://172.31.255.255/book", "https://192.168.1.1/book",
            "https://169.254.1.2/book", "https://[::1]/book", "https://[fd00::1]/book",
            "https://[fe80::1]/book", "https://[::ffff:192.168.1.1]/book",
            "https://printer.local/book",
        ]
        for key in blocked {
            let id = RemoteItem.ID(serverID: server.id, key: key)
            await assertThrows(.accessDenied) { _ = try await client.list(id, on: server) }
            await assertThrows(.accessDenied) { try await client.download(id, from: server, to: file, maxBytes: 8) }
        }
        let localURL = "https://192.168.1.2/search"
        for key in ["opensearch:" + localURL, "template:" + localURL + "?q={searchTerms}"] {
            await assertThrows(.accessDenied) {
                _ = try await client.search("book", using: .init(serverID: server.id, key: key), on: server)
            }
        }
        let item = RemoteItem(id: .init(serverID: server.id, key: "book"), name: "Book",
                              thumbnailURL: try XCTUnwrap(URL(string: localURL)))
        await assertThrows(.accessDenied) {
            _ = try await client.thumbnail(for: item, on: server, maxBytes: 8, allowsExternalCovers: true)
        }
        let unchecked = OPDSClient(transport: URLOnlyTransport(mock: transport), credential: nil)
        await assertThrows(.accessDenied) {
            _ = try await unchecked.list(.init(serverID: server.id, key: "https://unverified.example.test/book"),
                                         on: server)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testLANLinkAndPublicRedirectScopeCredentialsToCatalogOrigin() async throws {
        let server = try makeServer(.opds, "https://192.168.1.1/books/feed")
        let file = try makeScratchDirectory().appendingPathComponent("book")
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": "Basic realm=\"catalog\""]),
            .status(302, headers: ["location": "https://192.168.1.1:8443/book"]),
            .status(302, headers: ["location": "https://8.8.8.8/book"]),
            .status(302, headers: ["location": "https://cdn.example.test/book"]),
            .status(302, headers: ["location": "https://192.168.1.2/book"]),
        ])
        let client = OPDSClient(transport: transport, credential: mufasa)
        await assertThrows(.redirectRejected) {
            try await client.download(.init(serverID: server.id, key: "book"), from: server, to: file, maxBytes: 8)
        }
        let requests = transport.requests
        XCTAssertEqual(requests.map { $0.url.absoluteString }, [
            "https://192.168.1.1/books/book", "https://192.168.1.1/books/book",
            "https://192.168.1.1:8443/book", "https://8.8.8.8/book", "https://cdn.example.test/book",
        ])
        XCTAssertEqual(requests.map { $0[header: "authorization"] != nil }, [false, true, false, false, false])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testInterruptedUpgradeRetriesAtHTTPSAndRejectsDowngrade() async throws {
        let server = try makeServer(.opds, "http://192.168.1.1/books/feed")
        let initial = "http://192.168.1.1/books/book"
        let secure = "https://192.168.1.1/files/book"
        let file = try makeScratchDirectory().appendingPathComponent("book")
        let transport = MockHTTPTransport(replies: [
            .status(302, headers: ["location": secure]),
            .init(status: 200, chunks: [Data("part".utf8)], failure: .connectionFailed(.interrupted)),
            .status(302, headers: ["location": initial]),
            .text(200, "plaintext"),
        ])
        let client = OPDSClient(transport: transport, credential: nil)
        await assertThrows(.redirectRejected) {
            try await client.download(.init(serverID: server.id, key: initial), from: server, to: file, maxBytes: 16)
        }
        XCTAssertEqual(transport.requests.map { $0.url.absoluteString }, [initial, secure, secure])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testUpgradedCatalogDoesNotIssueDowngradeLinks() async throws {
        let server = try makeServer(.opds, "http://192.168.1.1/books/feed")
        let feed = """
        {"navigation":[{"href":"child"},{"href":"http://192.168.1.1/plain"}],
         "links":[{"rel":"next","href":"http://192.168.1.1/next"}]}
        """
        let transport = MockHTTPTransport(replies: [
            .status(302, headers: ["location": "https://192.168.1.1/books/feed"]), .text(200, feed),
        ])
        let listing = try await OPDSClient(transport: transport, credential: nil).list(nil, on: server)
        XCTAssertEqual(listing.items.map { $0.id.key }, ["https://192.168.1.1/books/child"])
        XCTAssertNil(listing.nextPage)
    }
}
