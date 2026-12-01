import Foundation
import ReaderCore
import XCTest
@_spi(FullLibraryBackup) @testable import RemoteKit

final class R1bWebDAVTests: XCTestCase {
    func testUploadReplaysSnapshotAfterSourceIsOverwrittenInPlace() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        let original = Data("original archive".utf8)
        try original.write(to: source)
        let transport = MockHTTPTransport { _, index in
            if index == 0 {
                let handle = try FileHandle(forWritingTo: source)
                defer { try? handle.close() }
                try handle.write(contentsOf: Data("replacement".utf8))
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

    private final class OwnedArchive: FinalizedWebDAVArchive {
        let archiveFileURL: URL

        init(at url: URL, bytes: Data) throws {
            archiveFileURL = url
            try bytes.write(to: url)
        }

        deinit { try? FileManager.default.removeItem(at: archiveFileURL) }
    }

    func testFinalizedArchiveIsItsOwnReplayFileUntilPublicationFinishes() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let url = try makeScratchDirectory().appendingPathComponent("backup")
        let bytes = Data([0x50, 0x4b, 0x00, 0xff])
        let transport = MockHTTPTransport { _, index in
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            return index == 0 ? .status(401, headers: ["www-authenticate": "Basic realm=\"backup\""]) : .status(201)
        }
        try await WebDAVClient(transport: transport, credential: mufasa).uploadFinalizedArchive(
            OwnedArchive(at: url, bytes: bytes), on: server
        )
        XCTAssertEqual(transport.requests.map(\.method), ["PUT", "PUT", "MOVE"])
        XCTAssertEqual(transport.requests.map(\.bodyFileURL), [url, url, nil])
        XCTAssertEqual(transport.requestFileBodies, [bytes, bytes, nil])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCancelledFinalizedUploadDoesNotPublishOrUnlinkCallersArchive() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let url = try makeScratchDirectory().appendingPathComponent("backup")
        let bytes = Data([0xff, 0x00, 0xfe])
        let archive = try OwnedArchive(at: url, bytes: bytes)
        defer { withExtendedLifetime(archive) {} }
        let transport = MockHTTPTransport { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .status(201)
        }
        let upload = Task {
            try await WebDAVClient(transport: transport, credential: nil).uploadFinalizedArchive(archive, on: server)
        }
        do {
            try await upload.value
            XCTFail("Cancelled PUT was published")
        } catch is CancellationError {}
        XCTAssertEqual(transport.requests.map(\.method), ["PUT"])
        XCTAssertEqual(transport.requests.map(\.bodyFileURL), [url])
        XCTAssertEqual(try Data(contentsOf: url), bytes)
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
