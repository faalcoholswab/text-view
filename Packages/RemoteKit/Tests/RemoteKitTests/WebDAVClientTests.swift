import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class WebDAVClientTests: XCTestCase {
    private static func response(_ prefix: String, href: String, collection: Bool, length: Int? = nil,
                                 modified: String? = nil) -> String {
        let p = prefix.isEmpty ? "" : prefix + ":"
        let type = collection ? "<\(p)resourcetype><\(p)collection/></\(p)resourcetype>" : "<\(p)resourcetype/>"
        let size = length.map { "<\(p)getcontentlength>\($0)</\(p)getcontentlength>" } ?? ""
        let date = modified.map { "<\(p)getlastmodified>\($0)</\(p)getlastmodified>" } ?? ""
        return "<\(p)response><\(p)href>\(href)</\(p)href><\(p)propstat><\(p)prop>\(type)\(size)\(date)" +
            "</\(p)prop><\(p)status>HTTP/1.1 200 OK</\(p)status></\(p)propstat>" +
            "<\(p)propstat><\(p)prop><\(p)getcontenttype/></\(p)prop><\(p)status>HTTP/1.1 404 Not Found</\(p)status></\(p)propstat>" +
            "</\(p)response>"
    }

    private static func multistatus(_ prefix: String, _ responses: [String]) -> String {
        let declaration = prefix.isEmpty ? "xmlns=\"DAV:\"" : "xmlns:\(prefix)=\"DAV:\""
        let p = prefix.isEmpty ? "" : prefix + ":"
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?><\(p)multistatus \(declaration)>" +
            responses.joined() + "</\(p)multistatus>"
    }

    private static let sampleResponses: (String) -> [String] = { p in [
        response(p, href: "/remote.php/dav/files/me/", collection: true),
        response(p, href: "/remote.php/dav/files/me/%EC%86%8C%EC%84%A4/", collection: true),
        response(p, href: "/remote.php/dav/files/me/book10.txt", collection: false, length: 10),
        response(p, href: "https://dav.example.test/remote.php/dav/files/me/Book2.TXT", collection: false, length: 2,
                 modified: "Sun, 06 Nov 1994 08:49:37 GMT"),
        response(p, href: "/remote.php/dav/files/me/%ec%b1%85%201.txt", collection: false, length: 1),
        response(p, href: "https://evil.example.test/remote.php/dav/files/me/stolen.txt", collection: false),
        response(p, href: "http://dav.example.test/remote.php/dav/files/me/downgraded.txt", collection: false),
        response(p, href: "/remote.php/dav/files/me/.hidden", collection: false),
        response(p, href: "/remote.php/dav/files/me/bad%FF.txt", collection: false),
        response(p, href: "/remote.php/dav/files/other/x.txt", collection: false),
        response(p, href: "/remote.php/dav/files/me/sub/deeper.txt", collection: false),
        response(p, href: "/remote.php/dav/files/me/만화 (2).cbz", collection: false),
    ] }

    func testPropfindListingAcrossNamespacePrefixes() async throws {
        for prefix in ["D", "d", "lp1", ""] {
            for endpoint in ["https://dav.example.test/remote.php/dav/files/me", "https://dav.example.test/remote.php/dav/files/me/"] {
                let server = try makeServer(.webDAV, endpoint)
                let body = Self.multistatus(prefix, Self.sampleResponses(prefix))
                let transport = MockHTTPTransport(replies: [.text(207, body, headers: ["content-type": "application/xml"])])
                let listing = try await WebDAVClient(transport: transport, credential: nil).list(nil, on: server)

                XCTAssertEqual(listing.items.map(\.name), ["소설", "Book2.TXT", "book10.txt", "만화 (2).cbz", "책 1.txt"],
                               "prefix \(prefix)")
                XCTAssertEqual(listing.items.map(\.id.key), [
                    "/remote.php/dav/files/me/%EC%86%8C%EC%84%A4/",
                    "/remote.php/dav/files/me/Book2.TXT",
                    "/remote.php/dav/files/me/book10.txt",
                    "/remote.php/dav/files/me/%EB%A7%8C%ED%99%94%20%282%29.cbz",
                    "/remote.php/dav/files/me/%EC%B1%85%201.txt",
                ])
                XCTAssertTrue(listing.items.allSatisfy { $0.id.serverID == server.id })
                XCTAssertEqual(listing.items[0].isDirectory, true)
                XCTAssertNil(listing.items[0].fileExtension)
                XCTAssertEqual(listing.items[1].fileExtension, "txt")
                XCTAssertEqual(listing.items[1].byteCount, 2)
                XCTAssertEqual(listing.items[1].modifiedAt, Date(timeIntervalSince1970: 784_111_777))
                XCTAssertEqual(listing.items[2].byteCount, 10)
                XCTAssertEqual(listing.items[3].fileExtension, "cbz")

                let request = try XCTUnwrap(transport.requests.first)
                XCTAssertEqual(request.method, "PROPFIND")
                XCTAssertEqual(request.url.absoluteString, "https://dav.example.test/remote.php/dav/files/me/")
                XCTAssertEqual(request[header: "depth"], "1")
                let requestBody = try XCTUnwrap(request.body.flatMap { String(data: $0, encoding: .utf8) })
                for property in ["displayname", "resourcetype", "getcontentlength", "getlastmodified", "getcontenttype", "getetag"] {
                    XCTAssertTrue(requestBody.contains("<D:\(property)/>"), property)
                }
            }
        }
    }

    func testSafeXMLReportsDAVNamespaceForEveryPrefixStyle() throws {
        for document in [#"<D:a xmlns:D="DAV:"><D:b/></D:a>"#, #"<d:a xmlns:d="DAV:"><d:b/></d:a>"#,
                         #"<a xmlns="DAV:"><b/><c xmlns=""/></a>"#] {
            let root = try SafeXML.parse(Data(document.utf8))
            XCTAssertEqual(root.namespace, "DAV:")
            XCTAssertEqual(root.name, "a")
            XCTAssertNotNil(root.child("b", namespace: "DAV:"), document)
        }
        let mixed = try SafeXML.parse(Data(#"<a xmlns="DAV:"><c xmlns=""/></a>"#.utf8))
        XCTAssertNotNil(mixed.child("c", namespace: nil))
    }

    func testListingSubdirectoryUsesReturnedKey() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let directory = RemoteItem.ID(serverID: server.id, key: "/files/%EC%86%8C%EC%84%A4/")
        let body = Self.multistatus("D", [
            Self.response("D", href: "/files/%EC%86%8C%EC%84%A4", collection: true),
            Self.response("D", href: "/files/%EC%86%8C%EC%84%A4/1%EA%B6%8C.epub", collection: false, length: 3),
        ])
        let transport = MockHTTPTransport(replies: [.text(207, body)])
        let listing = try await WebDAVClient(transport: transport, credential: nil).list(directory, on: server)
        XCTAssertEqual(listing.title, "소설")
        XCTAssertEqual(listing.items.map(\.name), ["1권.epub"])
        XCTAssertEqual(listing.items.first?.fileExtension, "epub")
        XCTAssertEqual(transport.requests.first?.url.absoluteString, "https://dav.example.test/files/%EC%86%8C%EC%84%A4/")
    }

    func testPropfindRedirectListsChildrenOfTheRedirectedDirectory() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let body = Self.multistatus("D", [
            Self.response("D", href: "book.epub", collection: false, length: 3),
        ])
        let transport = MockHTTPTransport(replies: [
            .status(307, headers: ["location": "/files/shelf/"]),
            .text(207, body),
        ])
        let listing = try await WebDAVClient(transport: transport, credential: nil).list(nil, on: server)

        XCTAssertEqual(listing.items.map(\.id.key), ["/files/shelf/book.epub"])
        XCTAssertEqual(transport.requests.map(\.method), ["PROPFIND", "PROPFIND"])
        XCTAssertEqual(transport.requests.map(\.url.absoluteString),
                       ["https://dav.example.test/files/", "https://dav.example.test/files/shelf/"])
    }

    func testUnsafeXMLIsRejected() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let documents = [
            #"<?xml version="1.0"?><!DOCTYPE m [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><D:multistatus xmlns:D="DAV:"><D:response><D:href>&xxe;</D:href></D:response></D:multistatus>"#,
            #"<?xml version="1.0"?><!DOCTYPE lolz [<!ENTITY lol "lol"><!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">]><D:multistatus xmlns:D="DAV:">&lol2;</D:multistatus>"#,
            #"<?xml version="1.0"?><!doctype x SYSTEM "http://evil.example/x.dtd"><D:multistatus xmlns:D="DAV:"/>"#,
            #"<D:multistatus xmlns:D="DAV:"><D:response>"#,
            #"<multistatus/>"#,
            #"<D:propfind xmlns:D="DAV:"/>"#,
        ]
        for document in documents {
            let transport = MockHTTPTransport(replies: [.text(207, document)])
            await assertThrows(.invalidResponse) {
                _ = try await WebDAVClient(transport: transport, credential: nil).list(nil, on: server)
            }
        }
    }

    func testListingLimits() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/f")
        let oversized = MockHTTPTransport(replies: [.status(207, headers: ["content-length": "\(33 * 1024 * 1024)"])])
        await assertThrows(.invalidResponse) {
            _ = try await WebDAVClient(transport: oversized, credential: nil).list(nil, on: server)
        }
        let entries = (0...20_001).reversed().map {
            "<D:response><D:href>/f/\($0).txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        }
        let xml = Data(Self.multistatus("D", entries).utf8)
        let chunks = stride(from: 0, to: xml.count, by: 64 * 1024).map {
            xml.subdata(in: $0..<min(xml.count, $0 + 64 * 1024))
        }
        let crowded = MockHTTPTransport(replies: [.init(status: 207, chunks: chunks)])
        let listing = try await WebDAVClient(transport: crowded, credential: nil).list(nil, on: server)
        XCTAssertTrue(listing.isTruncated)
        XCTAssertGreaterThan(listing.items.count, 10_001)
        XCTAssertLessThan(listing.items.count, entries.count)
        XCTAssertEqual(listing.items.first?.name, "0.txt")
        XCTAssertEqual(listing.items[2].name, "2.txt")
    }

    func testConditionalListingReusesOnlyTheCachedRepresentation() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let entry = #"<D:response><D:href>/files/book.cbz</D:href><D:propstat><D:prop><D:getetag>W/"file-v1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"#
        let transport = MockHTTPTransport(replies: [
            .text(207, Self.multistatus("D", [entry]), headers: ["etag": #""listing-v1""#]),
            .status(304, headers: ["content-length": "99999999"]),
            .text(207, Self.multistatus("D", [])),
        ])
        let client = WebDAVClient(transport: transport, credential: nil)
        let first = try await client.list(nil, on: server)
        XCTAssertEqual(first.items.first?.etag, #"W/"file-v1""#)
        let cached = try await client.list(nil, on: server)
        XCTAssertEqual(cached, first)
        let updated = try await client.list(nil, on: server)
        XCTAssertTrue(updated.items.isEmpty)
        XCTAssertEqual(transport.requests.map { $0[header: "if-none-match"] }, [nil, #""listing-v1""#, #""listing-v1""#])
    }

    func testConditionalPropfindRetriesWithoutValidatorAfter412() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let entry = Self.response("D", href: "/files/new.cbz", collection: false)
        let transport = MockHTTPTransport(replies: [
            .text(207, Self.multistatus("D", []), headers: ["etag": #""prior""#]),
            .status(412),
            .text(207, Self.multistatus("D", [entry])),
        ])
        let client = WebDAVClient(transport: transport, credential: nil)
        let first = try await client.list(nil, on: server)
        XCTAssertTrue(first.items.isEmpty)
        let refreshed = try await client.list(nil, on: server)
        XCTAssertEqual(refreshed.items.map(\.name), ["new.cbz"])
        XCTAssertEqual(transport.requests.map(\.method), ["PROPFIND", "PROPFIND", "PROPFIND"])
        XCTAssertEqual(transport.requests.map { $0[header: "if-none-match"] }, [nil, #""prior""#, nil])
    }

    func testConditionalDownloadReusesDataWithoutBypassingByteLimit() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let transport = MockHTTPTransport(replies: [
            .text(200, "book", headers: ["etag": #""file-v1""#]),
            .status(304),
            .status(304),
        ])
        let item = RemoteItem.ID(serverID: server.id, key: "/files/book.cbz")
        let client = WebDAVClient(transport: transport, credential: nil)
        let directory = try makeScratchDirectory()
        let first = directory.appendingPathComponent("first")
        let cached = directory.appendingPathComponent("cached")
        let limited = directory.appendingPathComponent("limited")
        try await client.download(item, from: server, to: first, maxBytes: 4)
        try await client.download(item, from: server, to: cached, maxBytes: 4)
        XCTAssertEqual(try Data(contentsOf: cached), Data("book".utf8))
        await assertThrows(.byteLimitExceeded(limit: 3)) {
            try await client.download(item, from: server, to: limited, maxBytes: 3)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: limited.path))
        XCTAssertEqual(transport.requests.map { $0[header: "if-none-match"] }, [nil, #""file-v1""#, #""file-v1""#])
    }

    func testListingErrorsAndScoping() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let other = try makeServer(.webDAV, "https://dav.example.test/files")
        let opds = try makeServer(.opds, "https://dav.example.test/files")
        let untouched = MockHTTPTransport(replies: [])
        let client = WebDAVClient(transport: untouched, credential: nil)

        await assertThrows(.serverMismatch) { _ = try await client.list(.init(serverID: other.id, key: "/files/a/"), on: server) }
        await assertThrows(.unsupportedBackend(.opds)) { _ = try await client.list(nil, on: opds) }
        await assertThrows(.unsupportedBackend(.opds)) { _ = try await client.uploadBackup(Data(), on: opds) }
        await assertThrows(.searchUnavailable) {
            _ = try await client.search("x", using: .init(serverID: server.id, key: "/files/"), on: server)
        }
        await assertThrows(.invalidItem("/elsewhere/")) { _ = try await client.list(.init(serverID: server.id, key: "/elsewhere/"), on: server) }
        await assertThrows(.invalidItem("/files/a/../../x/")) {
            _ = try await client.list(.init(serverID: server.id, key: "/files/a/../../x/"), on: server)
        }
        await assertThrows(.invalidItem("/files/%ec%86%8c/")) {
            _ = try await client.list(.init(serverID: server.id, key: "/files/%ec%86%8c/"), on: server)
        }
        let target = try makeScratchDirectory().appendingPathComponent("x")
        await assertThrows(.serverMismatch) {
            try await client.download(.init(serverID: other.id, key: "/files/a.txt"), from: server, to: target, maxBytes: 1)
        }
        await assertThrows(.itemIsDirectory("/files/sub/")) {
            try await client.download(.init(serverID: server.id, key: "/files/sub/"), from: server, to: target, maxBytes: 1)
        }
        XCTAssertEqual(untouched.requests.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        let missing = MockHTTPTransport(replies: [.status(404)])
        await assertThrows(.directoryNotFound("/files/gone/")) {
            _ = try await WebDAVClient(transport: missing, credential: nil).list(.init(serverID: server.id, key: "/files/gone/"), on: server)
        }
        let plainOK = MockHTTPTransport(replies: [.text(200, "<html/>")])
        await assertThrows(.unexpectedStatus(200)) {
            _ = try await WebDAVClient(transport: plainOK, credential: nil).list(nil, on: server)
        }
    }

    func testRootContainmentComparesBytesNotCanonicalEquivalence() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/caf%C3%A9")
        let body = Self.multistatus("D", [
            Self.response("D", href: "/caf%C3%A9/", collection: true),
            Self.response("D", href: "/cafe%CC%81/secret.txt", collection: false),
            Self.response("D", href: "/caf%C3%A9/ok.txt", collection: false),
        ])
        let transport = MockHTTPTransport(replies: [.text(207, body)])
        let client = WebDAVClient(transport: transport, credential: nil)
        let listing = try await client.list(nil, on: server)
        XCTAssertEqual(listing.items.map(\.id.key), ["/caf%C3%A9/ok.txt"])

        await assertThrows(.invalidItem("/cafe%CC%81/secret.txt")) {
            try await client.download(.init(serverID: server.id, key: "/cafe%CC%81/secret.txt"), from: server,
                                      to: self.makeScratchDirectory().appendingPathComponent("x"), maxBytes: 10)
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testEveryRedirectHopMustStayInsideTheRoot() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/caf%C3%A9")
        let item = RemoteItem.ID(serverID: server.id, key: "/caf%C3%A9/a.txt")
        for location in ["/cafe%CC%81/a.txt", "/other/a.txt", "https://cdn.example.test/caf%C3%A9/a.txt", "/"] {
            let transport = MockHTTPTransport(replies: [
                .status(302, headers: ["location": "/caf%C3%A9/moved/a.txt"]),
                .status(302, headers: ["location": location]),
                .text(200, "outside"),
            ])
            let target = try makeScratchDirectory().appendingPathComponent("x")
            await assertThrows(.redirectRejected) {
                try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target,
                                                                                       maxBytes: 100)
            }
            XCTAssertEqual(transport.requests.count, 2, location)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        let listing = MockHTTPTransport(replies: [.status(301, headers: ["location": "/elsewhere/"])])
        await assertThrows(.redirectRejected) {
            _ = try await WebDAVClient(transport: listing, credential: nil).list(nil, on: server)
        }
        let backup = MockHTTPTransport(replies: [.status(307, headers: ["location": "/elsewhere/text-view-backup.json"])])
        await assertThrows(.redirectRejected) {
            try await WebDAVClient(transport: backup, credential: nil).uploadBackup(Data("{}".utf8), on: server)
        }
    }

    func testDownloadRequestsCanonicalKoreanPath() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test:8443/files")
        let transport = MockHTTPTransport(replies: [.text(200, "본문")])
        let target = try makeScratchDirectory().appendingPathComponent("x")
        try await WebDAVClient(transport: transport, credential: nil).download(
            .init(serverID: server.id, key: "/files/%EC%B1%85%201.txt"), from: server, to: target, maxBytes: 100
        )
        XCTAssertEqual(transport.requests.first?.method, "GET")
        XCTAssertEqual(transport.requests.first?.url.absoluteString, "https://dav.example.test:8443/files/%EC%B1%85%201.txt")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "본문")
    }

    func testBackupUploadPutsJSONIntoEndpointDirectory() async throws {
        let backup = Data(#"{"version":1}"#.utf8)
        for (endpoint, status) in [("https://dav.example.test/files", 201), ("https://dav.example.test/files/", 204),
                                   ("https://dav.example.test", 200)] {
            let server = try makeServer(.webDAV, endpoint)
            let transport = MockHTTPTransport(replies: [.status(status)])
            try await WebDAVClient(transport: transport, credential: nil).uploadBackup(backup, on: server)
            let request = try XCTUnwrap(transport.requests.first)
            XCTAssertEqual(request.method, "PUT")
            let expectedPath = endpoint.hasSuffix("test") ? "/text-view-backup.json" : "/files/text-view-backup.json"
            XCTAssertEqual(request.url.absoluteString, "https://dav.example.test" + expectedPath)
            XCTAssertEqual(request.body, backup)
            XCTAssertEqual(request[header: "content-type"], "application/json")
        }
    }

    func testBackupUploadStatusAndSizeChecks() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        for (status, expected) in [(409, RemoteLibraryError.unexpectedStatus(409)), (507, .serverError(status: 507)),
                                   (404, .directoryNotFound("/files/")), (403, .accessDenied)] {
            let transport = MockHTTPTransport(replies: [.status(status)])
            await assertThrows(expected) {
                try await WebDAVClient(transport: transport, credential: nil).uploadBackup(Data("{}".utf8), on: server)
            }
        }
        let untouched = MockHTTPTransport(replies: [])
        await assertThrows(.byteLimitExceeded(limit: UInt64(32 * 1024 * 1024))) {
            try await WebDAVClient(transport: untouched, credential: nil)
                .uploadBackup(Data(count: WebDAVClient.maxBackupBytes + 1), on: server)
        }
        XCTAssertEqual(untouched.requests.count, 0)
    }

    func testBackupDownload() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files/")
        let found = MockHTTPTransport(replies: [.text(200, "{}")])
        let data = try await WebDAVClient(transport: found, credential: nil).downloadBackup(on: server, maxBytes: 10)
        XCTAssertEqual(data, Data("{}".utf8))
        XCTAssertEqual(found.requests.first?.url.absoluteString, "https://dav.example.test/files/text-view-backup.json")
        XCTAssertEqual(found.requests.first?.method, "GET")

        let missing = MockHTTPTransport(replies: [.status(404)])
        await assertThrows(.itemNotFound("text-view-backup.json")) {
            _ = try await WebDAVClient(transport: missing, credential: nil).downloadBackup(on: server, maxBytes: 10)
        }
        let large = MockHTTPTransport(replies: [.init(status: 200, chunks: [Data(count: 6), Data(count: 6)])])
        await assertThrows(.byteLimitExceeded(limit: 10)) {
            _ = try await WebDAVClient(transport: large, credential: nil).downloadBackup(on: server, maxBytes: 10)
        }
        let declared = MockHTTPTransport(replies: [.status(200, headers: ["content-length": "11"])])
        await assertThrows(.byteLimitExceeded(limit: 10)) {
            _ = try await WebDAVClient(transport: declared, credential: nil).downloadBackup(on: server, maxBytes: 10)
        }
    }

    func testArchiveUploadReplaysFileOnDigestChallengeAndMovesAuthenticated() async throws {
        let server = try makeServer(.webDAV, "https://example.org/dir")
        let payload = Data("zip-archive-bytes".utf8)
        let fileURL = try makeScratchDirectory().appendingPathComponent("backup.tvbackup")
        try payload.write(to: fileURL)
        let challenge = "Digest realm=\"http-auth@example.org\", qop=\"auth\", algorithm=SHA-256, " +
            "nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""
        let transport = MockHTTPTransport { request, index in
            if index == 0 {
                XCTAssertNil(request[header: "authorization"])
                return .status(401, headers: ["www-authenticate": challenge])
            }
            return .status(index == 1 ? 201 : 204)
        }
        let client = WebDAVClient(
            transport: transport,
            credential: RemoteCredential(username: "Mufasa", password: "Circle Of Life"),
            makeCNonce: { "0a4f113b" }
        )
        let reported = LockedBox<[(UInt64, UInt64?)]>([])
        try await client.uploadArchive(from: fileURL, on: server) { sent, total in
            reported.value.append((sent, total))
        }
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(transport.requests[0].method, "PUT")
        XCTAssertEqual(transport.requests[1].method, "PUT")
        XCTAssertEqual(transport.requests[2].method, "MOVE")
        XCTAssertEqual(transport.requests[2][header: "destination"], "https://example.org/dir/text-view-backup.tvbackup")
        XCTAssertEqual(transport.requests[2][header: "overwrite"], "T")
        XCTAssertEqual(transport.requestFileBodies, [payload, payload, nil])
        XCTAssertTrue(transport.requests[1][header: "authorization"]?.hasPrefix("Digest ") == true)
        XCTAssertTrue(transport.requests[2][header: "authorization"]?.contains("nc=00000002") == true)
        XCTAssertEqual(reported.value.last?.0, UInt64(payload.count))
    }

    func testArchiveUploadRejectsUnsafeNamesWithoutRequests() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let fileURL = try makeScratchDirectory().appendingPathComponent("backup.tvbackup")
        try Data([1]).write(to: fileURL)
        let transport = MockHTTPTransport { _, _ in .status(204) }
        let client = WebDAVClient(transport: transport, credential: nil)

        for name in ["", ".", "..", "nested/backup.tvbackup", "backup\u{0}.tvbackup"] {
            await assertThrows(.invalidTemporaryFileURL) {
                try await client.uploadArchive(from: fileURL, named: name, on: server)
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testArchiveUploadCleansUpWithAuthenticatedDeleteAndRejectsUnsafeRedirects() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let fileURL = try makeScratchDirectory().appendingPathComponent("backup.tvbackup")
        try Data("payload".utf8).write(to: fileURL)
        let tag = #""staged-upload""#
        let transport = MockHTTPTransport { request, index in
            switch (index, request.method) {
            case (0, "PUT"):
                return .status(401, headers: ["www-authenticate": "Basic realm=\"dav\""])
            case (1, "PUT"):
                return .status(201, headers: ["etag": tag])
            case (2, "MOVE"):
                return .status(403)
            case (3, "DELETE"):
                XCTAssertNotNil(request[header: "authorization"])
                XCTAssertEqual(request[header: "if-match"], tag)
                return .status(204)
            default:
                XCTFail("Unexpected \(request.method) at \(index)")
                return .status(500)
            }
        }
        let client = WebDAVClient(
            transport: transport, credential: RemoteCredential(username: "u", password: "p")
        )
        await assertThrows(.accessDenied) {
            try await client.uploadArchive(from: fileURL, on: server)
        }
        XCTAssertEqual(transport.requests.map(\.method), ["PUT", "PUT", "MOVE", "DELETE"])
        XCTAssertEqual(transport.requests.last?.url, transport.requests.first?.url)

        let crossOrigin = MockHTTPTransport(replies: [
            .status(307, headers: ["location": "https://other.example.test/files/upload"]),
        ])
        await assertThrows(.redirectRejected) {
            try await WebDAVClient(transport: crossOrigin, credential: nil).uploadArchive(from: fileURL, on: server)
        }
        XCTAssertEqual(crossOrigin.requests.map(\.method), ["PUT"])
        let missingFile = fileURL.deletingLastPathComponent().appendingPathComponent("missing.tvbackup")
        await assertThrows(.invalidTemporaryFileURL) {
            try await WebDAVClient(transport: crossOrigin, credential: nil).uploadArchive(from: missingFile, on: server)
        }
    }

    func testArchiveDownloadStreamsToFile() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let target = try makeScratchDirectory().appendingPathComponent("downloaded.tvbackup")
        let transport = MockHTTPTransport(replies: [
            .status(200, headers: ["content-length": "6"], body: Data("abc123".utf8)),
        ])
        try await WebDAVClient(transport: transport, credential: nil)
            .downloadArchive(on: server, to: target, maxBytes: 100)
        XCTAssertEqual(transport.requests.first?.url.absoluteString, "https://dav.example.test/files/text-view-backup.tvbackup")
        XCTAssertEqual(try Data(contentsOf: target), Data("abc123".utf8))
    }

    func testArchiveDownloadRejectsUnsafeNamesWithoutRequestsOrFiles() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/files")
        let directory = try makeScratchDirectory()
        let transport = MockHTTPTransport { _, _ in .status(200, body: Data([1])) }
        let client = WebDAVClient(transport: transport, credential: nil)

        let names = ["", ".", "..", "nested/backup.tvbackup", "backup\u{0}.tvbackup"]
        for (index, name) in names.enumerated() {
            let target = directory.appendingPathComponent("\(index).tvbackup")
            await assertThrows(.invalidTemporaryFileURL) {
                try await client.downloadArchive(named: name, on: server, to: target, maxBytes: 100)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
