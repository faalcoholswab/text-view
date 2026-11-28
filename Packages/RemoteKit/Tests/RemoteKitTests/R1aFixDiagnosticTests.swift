import ReaderCore
import RemoteKit
import XCTest

final class R1aFixDiagnosticTests: XCTestCase {
    func testValidationErrorsRedactURLKeysBeforeAnyRequest() async throws {
        let key = "https://reader:password@catalog.example.test/book?token=secret#fragment"
        let diagnostic = "https://catalog.example.test/book"
        let transport = MockHTTPTransport(replies: [])
        let endpoint = "https://catalog.example.test/library"
        let server = try makeServer(.opds, endpoint)
        let opds = OPDSClient(transport: transport, credential: nil)
        let item = RemoteItem(id: .init(serverID: server.id, key: key), name: "Book")
        await assertThrows(.invalidItem(diagnostic)) {
            _ = try await opds.search("title", using: item.id, on: server)
        }
        await assertThrows(.itemNotFound(diagnostic)) {
            _ = try await opds.thumbnail(for: item, on: server, maxBytes: 1)
        }

        for kind in [RemoteServer.Kind.komga, .webDAV] {
            let server = try makeServer(kind, endpoint)
            let library = RemoteLibraryFactory.make(for: server, credential: nil, transport: transport)
            await assertThrows(.invalidItem(diagnostic)) {
                _ = try await library.list(.init(serverID: server.id, key: key), on: server)
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
