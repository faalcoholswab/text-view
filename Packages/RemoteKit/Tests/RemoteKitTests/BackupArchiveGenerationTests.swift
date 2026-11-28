import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class BackupArchiveGenerationTests: XCTestCase {
    func testIncompleteArchivePublishesBesideTheCompleteBackup() async throws {
        XCTAssertEqual(WebDAVClient.archiveFileName(isComplete: true), WebDAVClient.archiveFileName)
        let incomplete = WebDAVClient.archiveFileName(isComplete: false)
        XCTAssertNotEqual(incomplete, WebDAVClient.archiveFileName)

        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        try Data("archive".utf8).write(to: source)
        let transport = MockHTTPTransport(replies: [.status(201), .status(201)])
        try await WebDAVClient(transport: transport, credential: nil)
            .uploadArchive(from: source, named: incomplete, on: server)
        let move = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(move.method, "MOVE")
        XCTAssertEqual(move[header: "destination"], "https://dav.example.test/books/\(incomplete)")
    }

    /// The test manifests: "complete@<seconds>" or "partial@<seconds>".
    private func summary(of url: URL) throws -> WebDAVClient.ArchiveSummary {
        let parts = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "@")
        return .init(isComplete: parts[0] == "complete",
                     exportedAt: Date(timeIntervalSinceReferenceDate: try XCTUnwrap(Double(String(parts[1])))))
    }

    private func download(
        _ replies: [MockHTTPTransport.Reply], in directory: URL,
        inspect: ((URL) throws -> WebDAVClient.ArchiveSummary)? = nil
    ) async throws -> (name: String, body: String, requests: [String], alternateUnchecked: Bool) {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let transport = MockHTTPTransport(replies: replies)
        let chosen = try await WebDAVClient(transport: transport, credential: nil).downloadLatestArchive(
            on: server, to: directory.appendingPathComponent(UUID().uuidString),
            alternateFileURL: directory.appendingPathComponent(UUID().uuidString), maxBytes: 1 << 20,
            inspect: { try (inspect ?? self.summary(of:))($0) }
        )
        return (chosen.name, String(decoding: try Data(contentsOf: chosen.fileURL), as: UTF8.self),
                transport.requests.map(\.url.lastPathComponent), chosen.alternateUnchecked)
    }

    func testAnAlternateThatCannotBeCheckedKeepsTheValidCanonicalPartial() async throws {
        let directory = try makeScratchDirectory()
        let serverError = try await download([.text(200, "partial@10"), .status(500)], in: directory)
        XCTAssertEqual(serverError.name, WebDAVClient.archiveFileName)
        XCTAssertEqual(serverError.body, "partial@10")
        XCTAssertTrue(serverError.alternateUnchecked)

        struct BadManifest: Error {}
        let unreadable = try await download([.text(200, "partial@10"), .text(200, "garbage")], in: directory) { url in
            guard try Data(contentsOf: url) != Data("garbage".utf8) else { throw BadManifest() }
            return try self.summary(of: url)
        }
        XCTAssertEqual(unreadable.name, WebDAVClient.archiveFileName)
        XCTAssertTrue(unreadable.alternateUnchecked)

        let checked = try await download([.text(200, "partial@10"), .status(404)], in: directory)
        XCTAssertFalse(checked.alternateUnchecked)

        // Cancellation, and a failure without any usable archive, still end the restore.
        do {
            _ = try await download([.text(200, "partial@10"), .text(200, "partial@20")], in: directory) { url in
                let summary = try self.summary(of: url)
                if summary.exportedAt.timeIntervalSinceReferenceDate == 20 { throw CancellationError() }
                return summary
            }
            XCTFail("Cancellation was swallowed")
        } catch is CancellationError {}
        do {
            _ = try await download([.status(404), .status(500)], in: directory)
            XCTFail("A restore without a usable archive succeeded")
        } catch {}
    }

    func testRestorePrefersTheCompleteBackupAndFallsBackOnlyWhenItIsMissing() async throws {
        let directory = try makeScratchDirectory()

        let complete = try await download([.text(200, "complete@10")], in: directory)
        XCTAssertEqual(complete.name, WebDAVClient.archiveFileName)
        XCTAssertEqual(complete.requests, [WebDAVClient.archiveFileName])
        XCTAssertEqual(complete.body, "complete@10")

        let onlyIncomplete = try await download([.status(404), .text(200, "partial@5")], in: directory)
        XCTAssertEqual(onlyIncomplete.name, WebDAVClient.incompleteArchiveFileName)
        XCTAssertEqual(onlyIncomplete.body, "partial@5")

        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let none = MockHTTPTransport(replies: [.status(404), .status(404)])
        await assertThrows(.itemNotFound(WebDAVClient.archiveFileName)) {
            _ = try await WebDAVClient(transport: none, credential: nil).downloadLatestArchive(
                on: server, to: directory.appendingPathComponent("third"),
                alternateFileURL: directory.appendingPathComponent("fourth"), maxBytes: 1 << 20,
                inspect: { try self.summary(of: $0) }
            )
        }
    }

    func testAnIncompleteArchiveUnderTheCanonicalNameDoesNotMaskTheOtherGeneration() async throws {
        let directory = try makeScratchDirectory()
        // An older version published a partial archive under the canonical name.
        let newerPartial = try await download([.text(200, "partial@10"), .text(200, "partial@20")], in: directory)
        XCTAssertEqual(newerPartial.requests, [WebDAVClient.archiveFileName, WebDAVClient.incompleteArchiveFileName])
        XCTAssertEqual(newerPartial.name, WebDAVClient.incompleteArchiveFileName)
        XCTAssertEqual(newerPartial.body, "partial@20")

        let olderPartial = try await download([.text(200, "partial@30"), .text(200, "partial@20")], in: directory)
        XCTAssertEqual(olderPartial.name, WebDAVClient.archiveFileName)
        XCTAssertEqual(olderPartial.body, "partial@30")

        let canonicalOnly = try await download([.text(200, "partial@30"), .status(404)], in: directory)
        XCTAssertEqual(canonicalOnly.name, WebDAVClient.archiveFileName)

        let date = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertEqual(WebDAVClient.preferredArchive([
            ("new-partial", .init(isComplete: false, exportedAt: date.addingTimeInterval(100))),
            ("old-complete", .init(isComplete: true, exportedAt: date)),
        ]), "old-complete")
    }
}
