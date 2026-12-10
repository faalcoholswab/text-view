import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class PlaintextCredentialTests: XCTestCase {
    func testKomgaBlocksHTTPBasicLoginBeforeAnExchange() async throws {
        let server = try makeServer(.komga, "http://192.168.1.20/komga")
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": #"Basic realm="Komga""#]),
            .text(200, "[]"),
        ])
        let client = KomgaClient(transport: transport, credential: mufasa)
        await assertThrows(.plaintextCredentialsNotAllowed) {
            _ = try await client.list(nil, on: server)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRefusedFirstRequestStillBindsDirectClientsToThatOrigin() async throws {
        let original = try makeServer(.komga, "http://192.168.1.20/komga")
        let moved = try RemoteServer(id: original.id, name: original.name, kind: .komga,
                                     endpoint: XCTUnwrap(URL(string: "https://other.example.test/komga")))
        for firstCallPreparesDownload in [false, true] {
            let transport = MockHTTPTransport(replies: [
                .status(401, headers: ["www-authenticate": #"Basic realm="Komga""#]),
                .text(200, "[]"),
            ])
            let client = KomgaClient(transport: transport, credential: mufasa)
            await assertThrows(.plaintextCredentialsNotAllowed) {
                if firstCallPreparesDownload {
                    _ = try await client.downloadRequest(for: .init(serverID: original.id, key: "book/1"), on: original)
                } else {
                    _ = try await client.list(nil, on: original)
                }
            }
            XCTAssertTrue(transport.requests.isEmpty)
            await assertThrows(.authenticationRequired) { _ = try await client.list(nil, on: moved) }
            XCTAssertEqual(transport.requests.count, 1)
            XCTAssertNil(transport.requests.first?[header: "authorization"])
        }
    }

    func testFactoryClientsBindBeforeAnyRequest() async throws {
        for kind in [RemoteServer.Kind.webDAV, .opds, .komga] {
            let original = try makeServer(kind, "https://original.example.test/library")
            let moved = try RemoteServer(id: original.id, name: original.name, kind: kind,
                                         endpoint: XCTUnwrap(URL(string: "https://other.example.test/library")))
            let transport = MockHTTPTransport(replies: [])
            let client = RemoteLibraryFactory.make(for: original, credential: mufasa, transport: transport)
            await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: moved) }
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testKavitaBlocksHTTPPasswordAndAPIKeyLoginsBeforeAnExchange() async throws {
        let server = try makeServer(.kavita, "http://192.168.1.20/kavita")
        for credential in [mufasa, RemoteCredential(kavitaAPIKey: "fixture-api-key")] {
            let transport = MockHTTPTransport(replies: [.text(200, #"{"token":"fixture-token"}"#), .text(200, "[]")])
            let client = KavitaClient(for: server, transport: transport, credential: credential)
            await assertThrows(.plaintextCredentialsNotAllowed) {
                _ = try await client.list(nil, on: server)
            }
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testBearerCannotReachHTTPServerOriginThroughARedirect() async throws {
        let server = try makeServer(.webDAV, "http://192.168.1.20/books")
        let initial = try XCTUnwrap(URL(string: "http://192.168.1.21/books"))
        let transport = MockHTTPTransport(replies: [
            .status(302, headers: ["location": server.endpoint.absoluteString]), .status(200),
        ])
        let http = RemoteHTTPClient(transport: transport, credential: nil)
        await assertThrows(.plaintextCredentialsNotAllowed) {
            _ = try await http.send(.init(url: initial), on: server, bearerToken: "fixture-token")
        }
        XCTAssertEqual(transport.requests.map(\.url), [initial])
        XCTAssertNil(transport.requests.first?[header: "authorization"])
    }

    func testKomgaDoesNotPrepareABasicHeaderWithoutConsent() async throws {
        let server = try makeServer(.komga, "http://192.168.1.20/komga")
        let transport = MockHTTPTransport(replies: [])
        let client = KomgaClient(transport: transport, credential: mufasa)
        let item = RemoteItem.ID(serverID: server.id, key: "book/B1")
        await assertThrows(.plaintextCredentialsNotAllowed) {
            _ = try await client.downloadRequest(for: item, on: server)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testKomgaAnswersAnHTTPChallengeWithExplicitConsent() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://192.168.1.20/komga"))
        let server = try RemoteServer(name: "Library", kind: .komga, endpoint: endpoint,
                                      allowsUnencryptedCredentials: true)
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": #"Basic realm="Komga""#]),
            .text(200, "[]"),
        ])
        let client = KomgaClient(transport: transport, credential: mufasa)
        _ = try await client.list(nil, on: server)
        XCTAssertEqual(transport.requests.map { $0[header: "authorization"] },
                       [nil, "Basic TXVmYXNhOkNpcmNsZSBvZiBMaWZl"])
    }

    func testRevokingConsentDuringAChallengeStopsTheAuthenticationRetry() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://192.168.1.20/komga"))
        let server = try RemoteServer(name: "Library", kind: .komga, endpoint: endpoint,
                                      allowsUnencryptedCredentials: true)
        let revoked = try RemoteServer(id: server.id, name: server.name, kind: server.kind, endpoint: endpoint)
        let transport = MockHTTPTransport { _, index in
            XCTAssertEqual(index, 0)
            RemoteHTTPConsent.shared.recordSavedServers([revoked], removing: [])
            return .status(401, headers: ["www-authenticate": #"Basic realm="Komga""#])
        }
        let client = RemoteLibraryFactory.make(for: server, credential: mufasa, transport: transport)
        await assertThrows(.plaintextCredentialsNotAllowed) { _ = try await client.list(nil, on: server) }
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertNil(transport.requests.first?[header: "authorization"])
    }

    func testSavedCredentialChangeRevokesConsentForStaleSnapshot() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://192.168.1.20/komga"))
        let snapshot = try RemoteServer(id: UUID(), name: "Library", kind: .komga, endpoint: endpoint,
                                        credentialID: UUID(), allowsUnencryptedCredentials: true)
        let updated = try RemoteServer(id: snapshot.id, name: snapshot.name, kind: snapshot.kind, endpoint: endpoint,
                                       credentialID: UUID(), allowsUnencryptedCredentials: true)
        let consent = RemoteHTTPConsent.shared
        consent.recordSavedServers([snapshot], removing: [])
        XCTAssertTrue(consent.allowsCredentials(for: snapshot))

        consent.recordSavedServers([updated], removing: [])
        XCTAssertFalse(consent.allowsCredentials(for: snapshot))
        XCTAssertTrue(consent.allowsCredentials(for: updated))
    }

    func testSavedConsentNeverEnablesAnOptedOutSnapshot() async throws {
        let snapshot = try makeServer(.komga, "http://192.168.1.20/komga")
        let allowed = try RemoteServer(id: snapshot.id, name: snapshot.name, kind: snapshot.kind,
                                       endpoint: snapshot.endpoint, allowsUnencryptedCredentials: true)
        RemoteHTTPConsent.shared.recordSavedServers([allowed], removing: [])
        let transport = MockHTTPTransport(replies: [])
        let client = RemoteLibraryFactory.make(for: snapshot, credential: mufasa, transport: transport)
        await assertThrows(.plaintextCredentialsNotAllowed) { _ = try await client.list(nil, on: snapshot) }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
