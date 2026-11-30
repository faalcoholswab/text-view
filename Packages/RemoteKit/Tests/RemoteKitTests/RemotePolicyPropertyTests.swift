import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class RemotePolicyPropertyTests: XCTestCase {
    func testValidationDiagnosticsRetainOnlyThePublicURLComponents() async throws {
        for scheme in ["http", "https"] {
            for path in ["/book", "/some/book.epub"] {
                for mask in 1..<8 {
                    let user = mask & 1 == 0 ? "" : "reader:fixture@"
                    let query = mask & 2 == 0 ? "" : "?token=fixture"
                    let fragment = mask & 4 == 0 ? "" : "#fixture"
                    let publicURL = "\(scheme)://catalog.example.test\(path)"
                    let key = "\(scheme)://\(user)catalog.example.test\(path)\(query)\(fragment)"
                    let transport = MockHTTPTransport(replies: [])
                    for kind in [RemoteServer.Kind.opds, .komga, .webDAV] {
                        let server = try makeServer(kind, "https://catalog.example.test/library")
                        let id = RemoteItem.ID(serverID: server.id, key: key)
                        if kind == .opds {
                            let client = OPDSClient(transport: transport, credential: nil)
                            await assertThrows(.invalidItem(publicURL)) {
                                _ = try await client.search("book", using: id, on: server)
                            }
                            await assertThrows(.itemNotFound(publicURL)) {
                                _ = try await client.thumbnail(for: .init(id: id, name: "Book"), on: server, maxBytes: 1)
                            }
                        } else {
                            let client = RemoteLibraryFactory.make(for: server, credential: nil, transport: transport)
                            await assertThrows(.invalidItem(publicURL)) { _ = try await client.list(id, on: server) }
                        }
                    }
                    XCTAssertTrue(transport.requests.isEmpty, "scheme=\(scheme) path=\(path) mask=\(mask)")
                }
            }
        }
    }

    func testAdvertisedOPDSLinksCannotDowngradeAnUpgradedCatalog() async throws {
        let endpoint = "http://192.0.2.1/catalog/feed"
        let secureEndpoint = "https://192.0.2.1/catalog/feed"
        let server = try makeServer(.opds, endpoint)
        let destinations = ["item", "https://192.0.2.1/catalog/item", "http://192.0.2.1/catalog/item"]
        for index in destinations.indices {
            for next in destinations.indices {
                let feed = """
                {"navigation":[{"href":"\(destinations[index])","title":"Book"}],
                 "links":[{"rel":"next","href":"\(destinations[next])"}]}
                """
                let transport = MockHTTPTransport(replies: [
                    .status(302, headers: ["location": secureEndpoint]), .text(200, feed),
                ])
                let listing = try await OPDSClient(transport: transport, credential: nil).list(nil, on: server)
                let expected = "https://192.0.2.1/catalog/item"
                let label = "item=\(index) next=\(next)"
                XCTAssertEqual(listing.items.map(\.id.key), index == 2 ? [] : [expected], label)
                XCTAssertEqual(listing.nextPage?.key, next == 2 ? nil : expected, label)
                XCTAssertEqual(transport.requests.map(\.url.absoluteString), [endpoint, secureEndpoint], label)
            }
        }
    }

    func testOPDSNeverSendsCatalogCredentialsOnAnotherOrigin() async throws {
        let server = try makeServer(.opds, "https://catalog.example.test/library/feed")
        let root = "https://catalog.example.test/library/book"
        let destinations = [
            "https://catalog.example.test:8443/files/item",
            "https://cdn.example.test/files/item",
        ]
        for redirect in destinations {
            let transport = MockHTTPTransport(replies: [
                .status(401, headers: ["www-authenticate": "Basic realm=\"catalog\""]),
                .status(302, headers: ["location": redirect]), .text(200, "body"),
            ])
            let url = try makeScratchDirectory().appendingPathComponent("file")
            try await OPDSClient(transport: transport, credential: mufasa)
                .download(.init(serverID: server.id, key: root), from: server, to: url, maxBytes: 4)
            XCTAssertEqual(try Data(contentsOf: url), Data("body".utf8), redirect)
            XCTAssertEqual(transport.requests.map { $0[header: "authorization"] != nil }, [false, true, false], redirect)
        }
    }

    func testInterruptedOPDSDownloadsRetainHTTPSAcrossRetry() async throws {
        let server = try makeServer(.opds, "http://192.0.2.1/catalog/feed")
        let clear = "http://192.0.2.1/catalog/item"
        let secure = "https://192.0.2.1/catalog/item"
        let bytes = Data([1, 2, 3, 4])
        let scratch = try makeScratchDirectory()
        for cut in 1..<bytes.count {
            for downgrade in [false, true] {
                let destination = scratch.appendingPathComponent(UUID().uuidString)
                let interruption = MockHTTPTransport.Reply(
                    status: 200, headers: ["content-length": "\(bytes.count)"],
                    chunks: [bytes.prefix(cut)], failure: .connectionFailed(.interrupted)
                )
                let retry = downgrade ? MockHTTPTransport.Reply.status(302, headers: ["location": clear]) :
                    .status(200, body: bytes)
                let transport = MockHTTPTransport(replies: [.status(302, headers: ["location": secure]), interruption, retry])
                let client = OPDSClient(transport: transport, credential: nil)
                let item = RemoteItem.ID(serverID: server.id, key: clear)
                if downgrade {
                    await assertThrows(.redirectRejected) {
                        try await client.download(item, from: server, to: destination, maxBytes: UInt64(bytes.count))
                    }
                    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                } else {
                    try await client.download(item, from: server, to: destination, maxBytes: UInt64(bytes.count))
                    XCTAssertEqual(try Data(contentsOf: destination), bytes)
                }
                XCTAssertEqual(transport.requests.map(\.url.absoluteString), [clear, secure, secure],
                               "offset=\(cut) downgrade=\(downgrade)")
            }
        }
    }

    func testUnverifiedOPDSPeersAndDisallowedSchemesStopBeforeExchange() async throws {
        let server = try makeServer(.opds, "https://catalog.example.test/feed")
        for (host, blocked) in [("catalog.example.test", false), ("cdn.example.test", true)] {
            for scheme in ["http", "https"] {
                let key = "\(scheme)://\(host)/item"
                let allowed = !blocked && scheme == "https"
                let transport = UnverifiedPropertyTransport(mock: MockHTTPTransport(replies: allowed ? [.text(200, #"{"navigation":[]}"#)] : []))
                let client = OPDSClient(transport: transport, credential: nil)
                let id = RemoteItem.ID(serverID: server.id, key: key)
                if allowed {
                    _ = try await client.list(id, on: server)
                } else {
                    await assertThrows(.accessDenied) { _ = try await client.list(id, on: server) }
                }
                XCTAssertEqual(transport.mock.requests.map(\.url.absoluteString), allowed ? [key] : [], key)
            }
        }
    }

    func testControlBytesAreRejectedInEveryPositionOfProgressDate() {
        let baseline = Array("2024-03-05T10:20:30Z".utf8)
        for index in 0...baseline.count {
            for control in Array(UInt8(0)...31) + [127] {
                var bytes = baseline
                bytes.insert(control, at: index)
                XCTAssertNil(RemoteProgressDate.parse(String(decoding: bytes, as: UTF8.self)), "index=\(index) byte=\(control)")
            }
            var bytes = baseline
            bytes.insert(contentsOf: [13, 10], at: index)
            XCTAssertNil(RemoteProgressDate.parse(String(decoding: bytes, as: UTF8.self)), "CRLF index=\(index)")
        }
    }

    func testProgressDateUsesUTCAndKeepsSubsecondPrecisionAcrossOffsets() throws {
        let second = Date(timeIntervalSince1970: 1_709_634_030)
        let previousZone = getenv("TZ").map { String(cString: $0) }
        defer {
            if let previousZone { setenv("TZ", previousZone, 1) } else { unsetenv("TZ") }
            tzset()
            NSTimeZone.resetSystemTimeZone()
        }
        XCTAssertEqual(setenv("TZ", "Asia/Seoul", 1), 0)
        tzset()
        NSTimeZone.resetSystemTimeZone()
        XCTAssertEqual(TimeZone.current.secondsFromGMT(for: second), 9 * 3_600)
        for (hour, zone) in [("10", ""), ("10", "Z"), ("19", "+09:00"), ("01", "-09:00"), ("19", "+0900")] {
            for digits in 0...9 {
                let fraction = String("123456789".prefix(digits))
                let spelling = "2024-03-05T\(hour):20:30" + (digits == 0 ? "" : ".\(fraction)") + zone
                let actual = try XCTUnwrap(RemoteProgressDate.parse(spelling), spelling)
                let expected = Double("0." + fraction) ?? 0
                XCTAssertEqual(actual.timeIntervalSince(second), expected, accuracy: 1e-6, spelling)
            }
        }
    }
}

private struct UnverifiedPropertyTransport: RemoteHTTPTransport {
    let mock: MockHTTPTransport

    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        try await mock.send(request)
    }
}
