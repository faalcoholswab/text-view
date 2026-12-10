import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class RemoteHashTests: XCTestCase {
    // Hash vectors: RFC 1321 Appendix A.5 and FIPS 180-2 Appendix B, plus empty SHA-256.
    func testMD5MatchesRFC1321Suite() {
        let vectors = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
            (String(repeating: "1234567890", count: 8), "57edf4a22be3c955ac49da2e2107b67a"),
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(RemoteHash.hex(RemoteHash.md5(Array(input.utf8))), expected, input)
        }
    }

    func testSHA256MatchesFIPS180Examples() {
        let vectors = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
            (String(repeating: "a", count: 1_000_000), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"),
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(RemoteHash.hex(RemoteHash.sha256(Array(input.utf8))), expected, String(input.prefix(16)))
        }
    }
}

final class RemoteAuthTests: XCTestCase {
    private let asciiControlBytes = Array(UInt8(0x00)...0x1F) + [0x7F]

    private func rfcChallenge(_ algorithm: String) -> String {
        "Digest realm=\"http-auth@example.org\", qop=\"auth, auth-int\", algorithm=\(algorithm), " +
            "nonce=\"\(rfcNonce)\", opaque=\"\(rfcOpaque)\""
    }

    func testParsesQuotedCommasEscapesAndSeveralChallengesInOneHeader() {
        let header = #"Newauth realm="apps", type=1, title="Login to \"apps\", please", Basic realm="simple, really", "# +
            #"Digest realm="x", nonce="abc", qop="auth""#
        let challenges = RemoteAuthChallenge.parse(header)
        XCTAssertEqual(challenges.map(\.scheme), ["newauth", "basic", "digest"])
        XCTAssertEqual(challenges[0].parameters["title"], #"Login to "apps", please"#)
        XCTAssertEqual(challenges[0].parameters["type"], "1")
        XCTAssertEqual(challenges[1].parameters["realm"], "simple, really")
        XCTAssertEqual(challenges[2].parameters["qop"], "auth")
    }

    func testSelectsDigestSHA256OverMD5OverBasic() throws {
        let header = "Basic realm=\"r\", " + rfcChallenge("MD5") + ", " + rfcChallenge("SHA-256")
        guard case let .digest(chosen) = try RemoteAuthScheme.select(from: RemoteAuthChallenge.parse(header)) else {
            return XCTFail("Digest must win over Basic")
        }
        XCTAssertEqual(chosen.algorithm, .sha256)

        guard case let .digest(md5) = try RemoteAuthScheme.select(
            from: RemoteAuthChallenge.parse("Basic realm=\"r\", Digest realm=\"r\", nonce=\"n\"")
        ) else { return XCTFail("Digest without algorithm is MD5") }
        XCTAssertEqual(md5.algorithm, .md5)
        XCTAssertFalse(md5.usesQualityOfProtection)

        XCTAssertEqual(try RemoteAuthScheme.select(from: RemoteAuthChallenge.parse("Bearer realm=\"r\", Basic realm=\"r\"")),
                       .basic(realm: "r", unicodeNormalized: false))
    }

    func testUnsupportedChallengesAreRejected() {
        for header in ["Negotiate", "Bearer realm=\"api\"", "Digest realm=\"r\", nonce=\"n\", qop=\"auth-int\"",
                       "Digest realm=\"r\", nonce=\"n\", algorithm=SHA-512-256", ""] {
            XCTAssertThrowsError(try RemoteAuthScheme.select(from: RemoteAuthChallenge.parse(header)), header) { error in
                XCTAssertEqual(error as? RemoteLibraryError, .unsupportedAuthentication)
            }
        }
    }

    func testDigestResponsesMatchRFC7616Example() throws {
        for (algorithm, expected) in [("MD5", "8ca523f5e9506fed4657c9700eebdbec"),
                                      ("SHA-256", "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1")] {
            let challenge = try XCTUnwrap(RemoteAuthChallenge.parse(rfcChallenge(algorithm)).first.flatMap(RemoteDigestChallenge.init))
            XCTAssertEqual(challenge.response(credential: mufasa, method: "GET", uri: "/dir/index.html",
                                              nonceCount: "00000001", cnonce: rfcCNonce), expected, algorithm)
        }
    }

    func testDigestSHA256EndToEndRetriesOnceThenAuthorizesPreemptively() async throws {
        let server = try makeServer(.webDAV, "https://example.org/dir")
        let challengeHeaders = ["WWW-Authenticate": rfcChallenge("SHA-256"), "www-authenticate": rfcChallenge("MD5")]
        let transport = MockHTTPTransport { request, _ in
            request[header: "authorization"] == nil
                ? .status(401, headers: challengeHeaders)
                : .text(200, "hello", headers: ["content-length": "5"])
        }
        let client = WebDAVClient(transport: transport, credential: mufasa, makeCNonce: { rfcCNonce })
        let item = RemoteItem.ID(serverID: server.id, key: "/dir/index.html")
        let directory = try makeScratchDirectory()

        try await client.download(item, from: server, to: directory.appendingPathComponent("1"), maxBytes: 100)
        try await client.download(item, from: server, to: directory.appendingPathComponent("2"), maxBytes: 100)

        let requests = transport.requests
        XCTAssertEqual(requests.count, 3, "401 → retry, then the second download authorizes preemptively")
        XCTAssertNil(requests[0][header: "authorization"])
        let first = try XCTUnwrap(requests[1][header: "authorization"])
        XCTAssertTrue(first.hasPrefix("Digest "))
        XCTAssertEqual(authorizationField(first, "response"), "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1")
        XCTAssertEqual(authorizationField(first, "uri"), "/dir/index.html")
        XCTAssertEqual(authorizationField(first, "username"), "Mufasa")
        XCTAssertEqual(authorizationField(first, "nc"), "00000001")
        XCTAssertEqual(authorizationField(first, "qop"), "auth")
        XCTAssertEqual(authorizationField(first, "algorithm"), "SHA-256")
        XCTAssertEqual(authorizationField(first, "opaque"), rfcOpaque)
        XCTAssertEqual(authorizationField(requests[2][header: "authorization"], "nc"), "00000002")
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("2")), Data("hello".utf8))
    }

    func testDigestMD5EndToEndUsesRFCVector() async throws {
        let server = try makeServer(.webDAV, "https://example.org/dir/")
        let challenge = rfcChallenge("MD5")
        let transport = MockHTTPTransport { request, _ in
            request[header: "authorization"] == nil
                ? .status(401, headers: ["www-authenticate": challenge])
                : .text(200, "x")
        }
        let client = WebDAVClient(transport: transport, credential: mufasa, makeCNonce: { rfcCNonce })
        try await client.download(.init(serverID: server.id, key: "/dir/index.html"), from: server,
                                  to: makeScratchDirectory().appendingPathComponent("f"), maxBytes: 10)
        XCTAssertEqual(authorizationField(transport.requests.last?[header: "authorization"], "response"),
                       "8ca523f5e9506fed4657c9700eebdbec")
    }

    func testLegacyDigestWithoutQOPAndSessionAlgorithm() throws {
        let legacy = try XCTUnwrap(RemoteDigestChallenge(RemoteAuthChallenge(
            scheme: "digest", parameters: ["realm": "http-auth@example.org", "nonce": rfcNonce]
        )))
        let header = try legacy.authorization(credential: mufasa, method: "GET", uri: "/dir/index.html", nonceCount: 1,
                                              cnonce: rfcCNonce)
        XCTAssertEqual(authorizationField(header, "response"), "7b2cc3b30e75b4777ea31027084363fd")
        XCTAssertNil(authorizationField(header, "qop"))
        XCTAssertNil(authorizationField(header, "nc"))
        XCTAssertNil(authorizationField(header, "algorithm"))

        let session = try XCTUnwrap(RemoteAuthChallenge.parse(rfcChallenge("MD5-sess")).first.flatMap(RemoteDigestChallenge.init))
        XCTAssertEqual(session.response(credential: mufasa, method: "GET", uri: "/dir/index.html",
                                        nonceCount: "00000001", cnonce: rfcCNonce), "e783283f46242139c486a698fec7211d")
    }

    func testDigestRejectsControlBytesBeforePreemptiveRequest() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let request = RemoteHTTPRequest(url: server.endpoint)
        let origin = try XCTUnwrap(RemoteHTTPClient.requestOrigin(request.url))
        let scheme = try RemoteAuthScheme.select(from: RemoteAuthChallenge.parse(rfcChallenge("SHA-256")))

        for byte in asciiControlBytes {
            let username = "reader" + String(decoding: [byte], as: UTF8.self)
            let credential = RemoteCredential(username: username, password: "p")
            let transport = MockHTTPTransport(replies: [])
            let client = RemoteHTTPClient(transport: transport, credential: credential)
            _ = try await client.auth.install(scheme, challengedBy: request, serverID: server.id,
                                              origin: origin, credential: mufasa)
            await assertThrows(.authenticationFailed) { _ = try await client.send(request, on: server) }
            XCTAssertEqual(transport.requests.count, 0, "Control byte \(byte)")
        }
    }

    func testDigestRejectsMalformedChallengeWithoutSendingRetryOrCachingIt() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let request = RemoteHTTPRequest(url: server.endpoint)
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": "Digest realm=\"r\", nonce=\"n\", opaque=\"\u{000B}\""]),
            .status(204),
        ])
        let client = RemoteHTTPClient(transport: transport, credential: mufasa)

        await assertThrows(.authenticationFailed) { _ = try await client.send(request, on: server) }
        XCTAssertEqual(transport.requests.count, 1)
        let next = try await client.send(request, on: server)
        XCTAssertEqual(next.response.statusCode, 204)
        XCTAssertEqual(transport.requests.map { $0[header: "authorization"] }, [nil, nil])
    }

    func testOutboundHeadersRejectInvalidTokenNamesAndControlBytesBeforeTransport() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let transport = MockHTTPTransport(replies: [])
        let client = RemoteHTTPClient(transport: transport, credential: nil)

        for name in ["", "X Test", "X:Test", "X-\u{212A}"] {
            let request = RemoteHTTPRequest(url: server.endpoint, headerFields: [name: "value"])
            await assertThrows(.invalidResponse) { _ = try await client.send(request, on: server) }
        }

        for byte in asciiControlBytes where byte != 0x09 {
            let value = "prefix" + String(decoding: [byte], as: UTF8.self) + "suffix"
            var request = RemoteHTTPRequest(url: server.endpoint)
            request[header: "X-Test"] = value
            await assertThrows(.invalidResponse) { _ = try await client.send(request, on: server) }

            let bearer = RemoteHTTPRequest(url: server.endpoint)
            await assertThrows(.invalidResponse) { _ = try await client.send(bearer, on: server, bearerToken: value) }
        }
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testOutboundHeadersAllowTokenPunctuationTabAndNonASCIIValueBytes() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let transport = MockHTTPTransport(replies: [.status(204)])
        let client = RemoteHTTPClient(transport: transport, credential: nil)
        let name = "X-Test!#$%&'*+-.^_`|~"
        let value = "caf\u{00E9}\tvalue"
        let request = RemoteHTTPRequest(url: server.endpoint, headerFields: [name: value, "X-Empty": ""])

        let response = try await client.send(request, on: server)
        XCTAssertEqual(response.response.statusCode, 204)
        XCTAssertEqual(transport.requests.first?[header: name], value)
        XCTAssertEqual(transport.requests.first?[header: "X-Empty"], "")
    }

    func testBasicRetryThenPreemptive() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let transport = MockHTTPTransport { request, _ in
            request[header: "authorization"] == nil
                ? .status(401, headers: ["www-authenticate": "Basic realm=\"NAS\", charset=\"UTF-8\""])
                : .text(207, Self.emptyMultistatus)
        }
        let client = WebDAVClient(transport: transport, credential: mufasa)
        _ = try await client.list(nil, on: server)
        _ = try await client.list(nil, on: server)
        let requests = transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[1][header: "authorization"], "Basic TXVmYXNhOkNpcmNsZSBvZiBMaWZl")
        XCTAssertEqual(requests[2][header: "authorization"], "Basic TXVmYXNhOkNpcmNsZSBvZiBMaWZl")
    }

    func testStaleNonceGetsOneFreshRetry() async throws {
        let server = try makeServer(.webDAV, "https://example.org/dir")
        let transport = MockHTTPTransport { request, index in
            switch index {
            case 0: return .status(401, headers: ["www-authenticate": "Digest realm=\"r\", nonce=\"old\", qop=\"auth\""])
            case 1: return .status(401, headers: ["www-authenticate": "Digest realm=\"r\", nonce=\"new\", qop=\"auth\", stale=true"])
            default: return .text(207, Self.emptyMultistatus)
            }
        }
        let client = WebDAVClient(transport: transport, credential: mufasa, makeCNonce: { "c" })
        _ = try await client.list(nil, on: server)
        let requests = transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(authorizationField(requests[1][header: "authorization"], "nonce"), "old")
        XCTAssertEqual(authorizationField(requests[2][header: "authorization"], "nonce"), "new")
        XCTAssertEqual(authorizationField(requests[2][header: "authorization"], "nc"), "00000001")
    }

    func testAuthenticationCategories() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let challenge = MockHTTPTransport.Reply.status(401, headers: ["www-authenticate": "Basic realm=\"NAS\""])

        let noCredential = MockHTTPTransport(replies: [challenge])
        await assertThrows(.authenticationRequired) {
            _ = try await WebDAVClient(transport: noCredential, credential: nil).list(nil, on: server)
        }
        XCTAssertEqual(noCredential.requests.count, 1)

        let rejected = MockHTTPTransport(replies: [challenge, challenge])
        await assertThrows(.authenticationFailed) {
            _ = try await WebDAVClient(transport: rejected, credential: mufasa).list(nil, on: server)
        }
        XCTAssertEqual(rejected.requests.count, 2, "Retry exactly once")
        XCTAssertTrue(RemoteLibraryError.authenticationFailed.isAuthenticationError)

        let unsupported = MockHTTPTransport(replies: [.status(401, headers: ["www-authenticate": "Negotiate"])])
        await assertThrows(.unsupportedAuthentication) {
            _ = try await WebDAVClient(transport: unsupported, credential: mufasa).list(nil, on: server)
        }

        let forbidden = MockHTTPTransport(replies: [.status(403)])
        await assertThrows(.accessDenied) {
            _ = try await WebDAVClient(transport: forbidden, credential: mufasa).list(nil, on: server)
        }

        let offline = MockHTTPTransport { _, _ in throw RemoteLibraryError.connectionFailed(.cannotConnect) }
        await assertThrows(.connectionFailed(.cannotConnect)) {
            _ = try await WebDAVClient(transport: offline, credential: mufasa).list(nil, on: server)
        }
        XCTAssertEqual(RemoteLibraryError.connectionFailed(.cannotConnect).category, .connection)

        let foreignError = MockHTTPTransport { _, _ in throw URLError(.badServerResponse) }
        await assertThrows(.connectionFailed(.other)) {
            _ = try await WebDAVClient(transport: foreignError, credential: nil).list(nil, on: server)
        }

        let broken = MockHTTPTransport(replies: [.status(502)])
        await assertThrows(.serverError(status: 502)) {
            _ = try await WebDAVClient(transport: broken, credential: nil).list(nil, on: server)
        }

        let teapot = MockHTTPTransport(replies: [.status(418)])
        await assertThrows(.unexpectedStatus(418)) {
            _ = try await WebDAVClient(transport: teapot, credential: nil).list(nil, on: server)
        }
    }

    func testRejectedPreemptiveAuthorizationReauthenticatesOnceThenFails() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let accept = LockedBox(true)
        let transport = MockHTTPTransport { request, _ in
            guard request[header: "authorization"] != nil, accept.value else {
                return .status(401, headers: ["www-authenticate": "Basic realm=\"NAS\""])
            }
            return .text(207, Self.emptyMultistatus)
        }
        let client = WebDAVClient(transport: transport, credential: mufasa)
        _ = try await client.list(nil, on: server)
        XCTAssertEqual(transport.requests.count, 2)
        accept.value = false
        await assertThrows(.authenticationFailed) { _ = try await client.list(nil, on: server) }
        XCTAssertEqual(transport.requests.count, 4, "Preemptive try, one fresh retry, then stop")
        XCTAssertNotNil(transport.requests[2][header: "authorization"])
    }

    private func basicProtected(_ realm: String = "NAS", charset: Bool = false) -> MockHTTPTransport {
        let challenge = "Basic realm=\"\(realm)\"" + (charset ? ", charset=\"UTF-8\"" : "")
        return MockHTTPTransport { request, _ in
            request[header: "authorization"] == nil
                ? .status(401, headers: ["www-authenticate": challenge])
                : .text(200, "ok")
        }
    }

    func testPreemptiveBasicStaysInsideTheChallengedDirectory() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let transport = basicProtected()
        let client = WebDAVClient(transport: transport, credential: mufasa)
        let directory = try makeScratchDirectory()
        func download(_ key: String) async throws {
            try await client.download(.init(serverID: server.id, key: key), from: server,
                                      to: directory.appendingPathComponent(UUID().uuidString), maxBytes: 10)
        }
        try await download("/books/a/x.txt")
        try await download("/books/a/deeper/y.txt")
        try await download("/books/b.txt")
        let authorized = transport.requests.map { ($0.url.path, $0[header: "authorization"] != nil) }
        XCTAssertEqual(authorized.map(\.0), ["/books/a/x.txt", "/books/a/x.txt", "/books/a/deeper/y.txt",
                                             "/books/b.txt", "/books/b.txt"])
        XCTAssertEqual(authorized.map(\.1), [false, true, true, false, true],
                       "Outside /books/a/ the client waits for a challenge")
        try await download("/books/c.txt")
        XCTAssertNotNil(transport.requests.last?[header: "authorization"], "/books/ joined the protection space")
        XCTAssertEqual(transport.requests.count, 6)
    }

    func testPreemptiveDigestUsesSameOriginDomain() async throws {
        let server = try makeServer(.webDAV, "https://example.org/")
        let challenge = "Digest realm=\"r\", nonce=\"n\", qop=\"auth\", domain=\"/private/ https://other.example.test/\""
        let transport = MockHTTPTransport { request, _ in
            request[header: "authorization"] == nil
                ? .status(401, headers: ["www-authenticate": challenge])
                : .text(200, "ok")
        }
        let client = WebDAVClient(transport: transport, credential: mufasa, makeCNonce: { "c" })
        let directory = try makeScratchDirectory()
        for key in ["/dir/a.txt", "/dir/b.txt", "/private/c.txt"] {
            try await client.download(.init(serverID: server.id, key: key), from: server,
                                      to: directory.appendingPathComponent(UUID().uuidString), maxBytes: 10)
        }
        XCTAssertEqual(transport.requests.map { $0[header: "authorization"] != nil }, [false, true, false, true, true],
                       "domain=/private/ excludes /dir/ even though /dir/a.txt was challenged")
    }

    func testCachedAuthorizationIsDroppedWhenTheEndpointOriginChanges() async throws {
        let original = try makeServer(.webDAV, "https://a.example.test/books")
        let moved = try RemoteServer(id: original.id, name: original.name, kind: .webDAV,
                                     endpoint: XCTUnwrap(URL(string: "https://b.example.test/books")))
        let transport = MockHTTPTransport { request, _ in
            request[header: "authorization"] == nil
                ? .status(401, headers: ["www-authenticate": "Basic realm=\"NAS\""])
                : .text(207, Self.emptyMultistatus)
        }
        let client = WebDAVClient(transport: transport, credential: mufasa)
        _ = try await client.list(nil, on: original)
        await assertThrows(.authenticationRequired) { _ = try await client.list(nil, on: moved) }
        let requests = transport.requests
        XCTAssertEqual(requests.map { $0.url.host ?? "" }, ["a.example.test", "a.example.test", "b.example.test"],
                       "The 401 from the new origin is not answered with the old origin's credential")
        XCTAssertNil(requests[2][header: "authorization"], "Credentials cached for a.example.test never go to b.example.test")
        _ = try await client.list(nil, on: original)
        XCTAssertNotNil(transport.requests.last?[header: "authorization"], "The original origin keeps its credential")
    }

    func testBasicRejectsColonInUsernameAndNormalizesUTF8Charset() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let directory = try makeScratchDirectory()
        let item = RemoteItem.ID(serverID: server.id, key: "/books/a.txt")

        let colon = basicProtected()
        await assertThrows(.authenticationFailed) {
            try await WebDAVClient(transport: colon, credential: RemoteCredential(username: "a:b", password: "p"))
                .download(item, from: server, to: directory.appendingPathComponent("1"), maxBytes: 10)
        }
        XCTAssertEqual(colon.requests.count, 1, "The ambiguous Basic credential is never sent")

        let decomposed = RemoteCredential(username: "e\u{301}", password: "pa\u{301}ss")
        let utf8 = basicProtected(charset: true)
        try await WebDAVClient(transport: utf8, credential: decomposed)
            .download(item, from: server, to: directory.appendingPathComponent("2"), maxBytes: 10)
        XCTAssertEqual(utf8.requests.last?[header: "authorization"],
                       "Basic " + Data("\u{e9}:p\u{e1}ss".utf8).base64EncodedString())

        let legacy = basicProtected()
        try await WebDAVClient(transport: legacy, credential: decomposed)
            .download(item, from: server, to: directory.appendingPathComponent("3"), maxBytes: 10)
        XCTAssertEqual(legacy.requests.last?[header: "authorization"],
                       "Basic " + Data([0x65, 0xCC, 0x81, 0x3A, 0x70, 0x61, 0xCC, 0x81, 0x73, 0x73]).base64EncodedString())
    }

    static let emptyMultistatus = #"<?xml version="1.0"?><D:multistatus xmlns:D="DAV:"/>"#
}

final class RemoteRedirectTests: XCTestCase {
    private func client(_ transport: MockHTTPTransport) -> RemoteHTTPClient {
        RemoteHTTPClient(transport: transport, credential: mufasa)
    }

    private func basicFirst(_ then: @escaping @Sendable (RemoteHTTPRequest, Int) -> MockHTTPTransport.Reply) -> MockHTTPTransport {
        MockHTTPTransport { request, index in
            if index == 0 { return .status(401, headers: ["www-authenticate": "Basic realm=\"r\""]) }
            return then(request, index)
        }
    }

    func testCrossHostAndCrossPortRedirectsDropAuthorization() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        for target in ["https://cdn.example.test/file.txt", "https://dav.example.test:8443/file.txt"] {
            let transport = basicFirst { request, index in
                index == 1 ? .status(302, headers: ["location": target]) : .text(200, "ok")
            }
            let response = try await client(transport).send(
                RemoteHTTPRequest(url: XCTUnwrap(URL(string: "https://dav.example.test/books/file.txt"))), on: server
            )
            XCTAssertEqual(response.response.statusCode, 200)
            let requests = transport.requests
            XCTAssertEqual(requests.count, 3)
            XCTAssertNotNil(requests[1][header: "authorization"])
            XCTAssertEqual(requests[2].url.absoluteString, target)
            XCTAssertNil(requests[2][header: "authorization"], target)
        }
    }

    func testSameOriginRedirectKeepsAuthorizationAndDefaultPortIsSameOrigin() async throws {
        let server = try makeServer(.webDAV, "https://DAV.example.test/books")
        let transport = basicFirst { _, index in
            index == 1 ? .status(301, headers: ["location": "https://dav.example.test:443/books/moved.txt"]) : .text(200, "ok")
        }
        _ = try await client(transport).send(
            RemoteHTTPRequest(url: XCTUnwrap(URL(string: "https://dav.example.test/books/a.txt"))), on: server
        )
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertNotNil(transport.requests[2][header: "authorization"])
    }

    func testCrossOriginChallengeIsNeverAnswered() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let transport = MockHTTPTransport(replies: [
            .status(302, headers: ["location": "https://other.example.test/x"]),
            .status(401, headers: ["www-authenticate": "Basic realm=\"other\""]),
        ])
        await assertThrows(.accessDenied) {
            _ = try await self.client(transport).send(
                RemoteHTTPRequest(url: XCTUnwrap(URL(string: "https://opds.example.test/catalog"))), on: server
            )
        }
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertNil(transport.requests[1][header: "authorization"])
    }

    func testDowngradeNonHTTPAndHopLimitAreRejected() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let url = try XCTUnwrap(URL(string: "https://dav.example.test/books/a.txt"))
        for location in ["http://dav.example.test/books/a.txt", "ftp://dav.example.test/a.txt", "file:///etc/passwd"] {
            let transport = MockHTTPTransport(replies: [.status(307, headers: ["location": location])])
            await assertThrows(.redirectRejected) { _ = try await self.client(transport).send(RemoteHTTPRequest(url: url), on: server) }
        }
        let missingLocation = MockHTTPTransport(replies: [.status(302)])
        await assertThrows(.redirectRejected) { _ = try await self.client(missingLocation).send(RemoteHTTPRequest(url: url), on: server) }

        let endless = MockHTTPTransport { _, index in .status(302, headers: ["location": "/books/\(index).txt"]) }
        await assertThrows(.redirectRejected) { _ = try await self.client(endless).send(RemoteHTTPRequest(url: url), on: server) }
        XCTAssertEqual(endless.requests.count, 6, "The original request plus five followed hops")

        let fiveHops = MockHTTPTransport { _, index in
            index < 5 ? .status(308, headers: ["location": "/books/\(index).txt"]) : .text(200, "ok")
        }
        let response = try await client(fiveHops).send(RemoteHTTPRequest(url: url), on: server)
        XCTAssertEqual(response.response.statusCode, 200)
        XCTAssertEqual(fiveHops.requests.last?.url.absoluteString, "https://dav.example.test/books/4.txt")
    }

    func testMethodRewritingFollowsRFC9110() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let url = try XCTUnwrap(URL(string: "https://dav.example.test/books/a"))
        let cases: [(Int, String, String, Bool)] = [
            (303, "PROPFIND", "GET", false), (303, "HEAD", "HEAD", true), (302, "PROPFIND", "PROPFIND", true),
            (307, "PUT", "PUT", true), (308, "POST", "POST", true),
        ]
        for (status, method, expectedMethod, keepsBody) in cases {
            let transport = MockHTTPTransport(replies: [.status(status, headers: ["location": "b"]), .status(204)])
            _ = try await client(transport).send(
                RemoteHTTPRequest(method: method, url: url, headerFields: ["content-type": "text/plain"], body: Data("x".utf8)),
                on: server
            )
            let followed = try XCTUnwrap(transport.requests.last)
            XCTAssertEqual(followed.url.absoluteString, "https://dav.example.test/books/b")
            XCTAssertEqual(followed.method, expectedMethod, "\(status) \(method)")
            XCTAssertEqual(followed.body != nil, keepsBody, "\(status) \(method)")
            XCTAssertEqual(followed[header: "content-type"] != nil, keepsBody)
        }
    }

    func testWritesRejectMethodChangingRedirects() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let url = try XCTUnwrap(URL(string: "https://dav.example.test/books/a"))
        for (status, method) in [(303, "PUT"), (302, "PUT"), (301, "PUT"), (302, "POST"), (301, "POST"), (303, "DELETE")] {
            let transport = MockHTTPTransport(replies: [.status(status, headers: ["location": "b"])])
            await assertThrows(.redirectRejected) {
                _ = try await self.client(transport).send(RemoteHTTPRequest(method: method, url: url, body: Data("x".utf8)),
                                                          on: server)
            }
            XCTAssertEqual(transport.requests.count, 1, "\(status) \(method)")
        }
        let signIn = MockHTTPTransport(replies: [.status(303, headers: ["location": "/login"]), .text(200, "<html/>")])
        await assertThrows(.redirectRejected) {
            try await WebDAVClient(transport: signIn, credential: nil).uploadBackup(Data("{}".utf8), on: server)
        }
        XCTAssertEqual(signIn.requests.count, 1)
    }

    func testBodiesNeverFollowRedirectsToAnotherOrigin() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let backup = Data(#"{"secret":1}"#.utf8)
        for location in ["https://evil.example.test/books/text-view-backup.json",
                         "https://dav.example.test:8443/books/text-view-backup.json"] {
            let leak = MockHTTPTransport(replies: [.status(307, headers: ["location": location]), .status(201)])
            await assertThrows(.redirectRejected) {
                try await WebDAVClient(transport: leak, credential: nil).uploadBackup(backup, on: server)
            }
            XCTAssertEqual(leak.requests.count, 1, location)
        }
        let propfind = MockHTTPTransport(replies: [.status(308, headers: ["location": "https://cdn.example.test/x"])])
        await assertThrows(.redirectRejected) {
            _ = try await self.client(propfind).send(
                RemoteHTTPRequest(method: "PROPFIND", url: XCTUnwrap(URL(string: "https://dav.example.test/books/")),
                                  body: Data("<x/>".utf8)), on: server
            )
        }

        let sameOrigin = MockHTTPTransport(replies: [
            .status(308, headers: ["location": "/books/v2/text-view-backup.json"]), .status(204),
        ])
        try await WebDAVClient(transport: sameOrigin, credential: nil).uploadBackup(backup, on: server)
        XCTAssertEqual(sameOrigin.requests.last?.method, "PUT")
        XCTAssertEqual(sameOrigin.requests.last?.body, backup)
        XCTAssertEqual(sameOrigin.requests.last?.url.path, "/books/v2/text-view-backup.json")
    }

    func testUserInfoIsRejectedForRequestsAndRedirects() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let untouched = MockHTTPTransport(replies: [])
        await assertThrows(.invalidItem("https://opds.example.test/a")) {
            _ = try await self.client(untouched).send(
                RemoteHTTPRequest(url: XCTUnwrap(URL(string: "https://user:pw@opds.example.test/a?apiKey=secret#hidden"))),
                on: server
            )
        }
        await assertThrows(.invalidItem("https://cdn.example.test/1.epub")) {
            try await OPDSClient(transport: untouched, credential: nil).download(
                .init(serverID: server.id, key: "https://user@cdn.example.test/1.epub"), from: server,
                to: self.makeScratchDirectory().appendingPathComponent("x"), maxBytes: 10
            )
        }
        XCTAssertEqual(untouched.requests.count, 0)

        let redirect = MockHTTPTransport(replies: [.status(302, headers: ["location": "https://u:p@cdn.example.test/x"])])
        await assertThrows(.redirectRejected) {
            _ = try await OPDSClient(transport: redirect, credential: nil).list(nil, on: server)
        }
        XCTAssertEqual(redirect.requests.count, 1)
    }

    func testDiscardedBodiesAreTerminated() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let open = { (status: Int, headers: [String: String]) in
            MockHTTPTransport.Reply(status: status, headers: headers, chunks: [Data("page".utf8)], blocksAfterChunks: true)
        }
        let transport = MockHTTPTransport(replies: [
            open(401, ["www-authenticate": "Basic realm=\"NAS\""]),
            open(302, ["location": "/books/b.txt"]),
            .text(200, "ok"),
        ])
        let response = try await client(transport).send(
            RemoteHTTPRequest(url: XCTUnwrap(URL(string: "https://dav.example.test/books/a.txt"))), on: server
        )
        XCTAssertEqual(response.response.statusCode, 200)
        XCTAssertEqual(transport.cancelledBodies, 2, "The challenge and redirect bodies are released, not left open")

        let missing = MockHTTPTransport(replies: [open(404, [:])])
        await assertThrows(.itemNotFound("text-view-backup.json")) {
            _ = try await WebDAVClient(transport: missing, credential: nil).downloadBackup(on: server, maxBytes: 10)
        }
        XCTAssertEqual(missing.cancelledBodies, 1)

        let stored = MockHTTPTransport(replies: [open(201, [:])])
        try await WebDAVClient(transport: stored, credential: nil).uploadBackup(Data("{}".utf8), on: server)
        XCTAssertEqual(stored.cancelledBodies, 1)

        let oversized = MockHTTPTransport(replies: [open(200, ["content-length": "99"])])
        await assertThrows(.byteLimitExceeded(limit: 10)) {
            try await WebDAVClient(transport: oversized, credential: nil).download(
                .init(serverID: server.id, key: "/books/a.txt"), from: server,
                to: self.makeScratchDirectory().appendingPathComponent("x"), maxBytes: 10
            )
        }
        XCTAssertEqual(oversized.cancelledBodies, 1)
    }
}
