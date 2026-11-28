import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class SMBConnectFailureTests: XCTestCase {
    func testFactoryRejectsChangedSMBServerOrShareBeforeConnecting() async throws {
        let server = try makeServer(.smb, "smb://nas.example.test/books")
        let path = try SMBPath(url: server.endpoint)
        let transport = MockSMBTransport(directories: [path.description: []], files: [:])
        let client = RemoteLibraryFactory.make(for: server, credential: mufasa, transport: MockHTTPTransport(replies: []),
                                               smbTransport: transport)
        let other = try makeServer(.smb, server.endpoint.absoluteString)
        let unbound = SMBRemoteLibrary(transport: transport, credential: mufasa)
        await assertThrows(.serverMismatch) { _ = try await unbound.list(nil, on: server) }
        await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: other) }
        for url in ["smb://new.example.test/books", "smb://nas.example.test:1445/books", "smb://nas.example.test/private"] {
            let changed = try RemoteServer(id: server.id, name: server.name, kind: .smb,
                                           endpoint: XCTUnwrap(URL(string: url)))
            await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: changed) }
        }
        XCTAssertTrue(transport.log.isEmpty)
        _ = try await client.list(nil, on: server)
        XCTAssertEqual(transport.credentialSeen.value, mufasa)
    }

    func testConnectionRefusedUsesSessionSetupDiagnosticToDetectLogonFailure() {
        let code = Int(POSIXErrorCode.ECONNREFUSED.rawValue)
        // Linux's native POSIXError drops userInfo. Supply the bridged NSError that Darwin preserves.
        let login = NSError(domain: NSPOSIXErrorDomain, code: code, userInfo: [
            NSLocalizedDescriptionKey: "Error code \(code): Session setup failed with (0xc000006d) STATUS_LOGON_FAILURE",
        ])
        XCTAssertEqual(SMBConnectFailure.refused(login, hasCredential: true), .authenticationFailed)
        XCTAssertEqual(SMBConnectFailure.refused(login, hasCredential: false), .authenticationRequired)
        let tcp = NSError(domain: NSPOSIXErrorDomain, code: code, userInfo: [
            NSLocalizedDescriptionKey: "Error code \(code): Connect failed with errno : Connection refused(\(code))",
        ])
        XCTAssertEqual(SMBConnectFailure.refused(tcp, hasCredential: true), .connectionFailed(.cannotConnect))
    }
}
