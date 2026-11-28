import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class R1bWebDAVTests: XCTestCase {
    func testUploadReplaysSnapshotAfterSourceIsReplaced() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        let original = Data("original archive".utf8)
        try original.write(to: source)
        let transport = MockHTTPTransport { _, index in
            if index == 0 {
                try Data("replacement".utf8).write(to: source, options: .atomic)
                return .status(401, headers: ["www-authenticate": "Basic realm=\"backup\""])
            }
            return .status(201)
        }

        try await WebDAVClient(transport: transport, credential: mufasa).uploadArchive(from: source, on: server)
        XCTAssertEqual(transport.requests.map(\.method), ["PUT", "PUT", "MOVE"])
        XCTAssertEqual(transport.requestFileBodies, [original, original, nil])
        let snapshot = try XCTUnwrap(transport.requests.first?.bodyFileURL)
        XCTAssertNotEqual(snapshot, source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path))
    }

    func testStagingCleanupRequiresAConfirmedPUTAndMatchesItsETag() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        try Data("archive".utf8).write(to: source)
        let lost = MockHTTPTransport { _, _ in throw RemoteLibraryError.connectionFailed(.interrupted) }
        await assertThrows(.connectionFailed(.interrupted)) {
            try await WebDAVClient(transport: lost, credential: nil).uploadArchive(from: source, on: server)
        }
        XCTAssertEqual(lost.requests.map(\.method), ["PUT"])

        let tag = "\"created\""
        let cases: [([String: String], [String])] = [
            (["etag": tag], ["PUT", "MOVE", "DELETE"]),
            ([:], ["PUT", "MOVE"]),
            (["etag": "*"], ["PUT", "MOVE"]),
        ]
        for (headers, methods) in cases {
            let transport = MockHTTPTransport(replies: [.status(201, headers: headers), .status(409), .status(412)])
            await assertThrows(.unexpectedStatus(409)) {
                try await WebDAVClient(transport: transport, credential: nil).uploadArchive(from: source, on: server)
            }
            let requests = transport.requests
            XCTAssertEqual(requests.map(\.method), methods)
            for request in requests where request.method == "DELETE" {
                XCTAssertEqual(request[header: "if-match"], tag)
                XCTAssertEqual(request.url, requests.first?.url)
            }
        }
    }

    func testStagingRedirectsCannotChangeTheResourceWrittenMovedOrDeleted() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        try Data("archive".utf8).write(to: source)
        let redirectTarget = "/books/keep.zip"
        let redirect = MockHTTPTransport.Reply.status(307, headers: ["location": redirectTarget])
        let staged = MockHTTPTransport.Reply.status(201, headers: ["etag": "\"staged\""])
        let cases: [([MockHTTPTransport.Reply], [String], RemoteLibraryError)] = [
            ([redirect], ["PUT"], .redirectRejected),
            ([staged, redirect, .status(204)], ["PUT", "MOVE", "DELETE"], .redirectRejected),
            ([staged, .status(409), redirect, .status(204)], ["PUT", "MOVE", "DELETE"], .unexpectedStatus(409)),
            ([.status(412)], ["PUT"], .unexpectedStatus(412)),
        ]
        for (replies, methods, error) in cases {
            let transport = MockHTTPTransport(replies: replies)
            await assertThrows(error) {
                try await WebDAVClient(transport: transport, credential: nil).uploadArchive(from: source, on: server)
            }
            let requests = transport.requests
            let put = try XCTUnwrap(requests.first)
            XCTAssertEqual(put[header: "if-none-match"], "*")
            XCTAssertTrue(put.url.lastPathComponent.hasPrefix(".text-view-backup-"))
            XCTAssertTrue(put.url.lastPathComponent.hasSuffix(".upload"))
            XCTAssertEqual(requests.map(\.method), methods)
            XCTAssertTrue(requests.allSatisfy { $0.url == put.url })
            XCTAssertFalse(requests.contains { $0.url.path == redirectTarget })
        }
    }
}
