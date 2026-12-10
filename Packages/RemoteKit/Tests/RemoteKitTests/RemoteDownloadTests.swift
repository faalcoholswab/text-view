import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class RemoteDownloadTests: XCTestCase {
    private let payload = Data("0123456789abcdefghij".utf8)

    private func setUpDownload() throws -> (RemoteServer, RemoteItem.ID, URL) {
        let server = try makeServer(.webDAV, "https://dav.example.test/books")
        let item = RemoteItem.ID(serverID: server.id, key: "/books/a.txt")
        return (server, item, try makeScratchDirectory().appendingPathComponent("download.part"))
    }

    private func firstHalf(etag: String? = "\"v1\"", lastModified: String? = nil) -> MockHTTPTransport.Reply {
        var headers = ["content-length": "\(payload.count)"]
        headers["etag"] = etag
        headers["last-modified"] = lastModified
        return .init(status: 200, headers: headers, chunks: [payload.prefix(8)], failure: .connectionFailed(.interrupted))
    }

    private func rest(from offset: Int, range: String? = nil, etag: String? = "\"v1\"") -> MockHTTPTransport.Reply {
        var headers = ["content-range": range ?? "bytes \(offset)-\(payload.count - 1)/\(payload.count)"]
        headers["etag"] = etag
        return .status(206, headers: headers, body: payload.suffix(from: offset))
    }

    func testResumesWithRangeAndIfRangeAfterDroppedConnection() async throws {
        let (server, item, target) = try setUpDownload()
        let transport = MockHTTPTransport(replies: [firstHalf(), rest(from: 8)])
        let progress = LockedBox<[UInt64]>([])
        try await WebDAVClient(transport: transport, credential: nil).download(
            item, from: server, to: target, maxBytes: 100, progress: { progress.value.append($0.receivedBytes) }
        )
        XCTAssertEqual(try Data(contentsOf: target), payload)
        let requests = transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests[0][header: "range"])
        XCTAssertEqual(requests[1][header: "range"], "bytes=8-")
        XCTAssertEqual(requests[1][header: "if-range"], "\"v1\"")
        XCTAssertEqual(progress.value, [8, 20])
    }

    func testTotalLearnedFromFirstRangeBindsLaterRanges() async throws {
        let (server, item, target) = try setUpDownload()
        let unsized = MockHTTPTransport.Reply(status: 200, headers: ["etag": "\"v1\""], chunks: [payload.prefix(8)],
                                              failure: .connectionFailed(.interrupted))
        let partial = MockHTTPTransport.Reply.status(206, headers: ["content-range": "bytes 8-19/20", "etag": "\"v1\""],
                                                     body: payload[8..<12])
        let grown = MockHTTPTransport.Reply.status(206, headers: ["content-range": "bytes 12-29/30", "etag": "\"v1\""],
                                                   body: Data(count: 18))
        let full = MockHTTPTransport.Reply.status(200, headers: ["etag": "\"v1\""], body: payload)
        let transport = MockHTTPTransport(replies: [unsized, partial, grown, full])
        try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
        XCTAssertEqual(try Data(contentsOf: target), payload)
        let requests = transport.requests
        XCTAssertEqual(requests.map { $0[header: "range"] }, [nil, "bytes=8-", "bytes=12-", nil],
                       "A 206 whose total differs from the first stated total restarts from zero")
    }

    func testOversizedChunkFailsAndRemovesPartialFile() async throws {
        let (server, item, target) = try setUpDownload()
        let tooBig = Data(count: RemoteHTTPStreamedResponse.maxChunkBytes + 1)
        let download = MockHTTPTransport(replies: [
            .init(status: 200, chunks: [payload, tooBig], blocksAfterChunks: true),
        ])
        await assertThrows(.invalidResponse) {
            try await WebDAVClient(transport: download, credential: nil).download(item, from: server, to: target,
                                                                                  maxBytes: 10_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(download.cancelledBodies, 1)
        XCTAssertEqual(download.requests.count, 1, "A contract violation is not retried")

        let fetch = MockHTTPTransport(replies: [.init(status: 200, chunks: [tooBig], blocksAfterChunks: true)])
        await assertThrows(.invalidResponse) {
            _ = try await WebDAVClient(transport: fetch, credential: nil).downloadBackup(on: server, maxBytes: 10_000_000)
        }
        XCTAssertEqual(fetch.cancelledBodies, 1)

        let largest = MockHTTPTransport(replies: [.status(200, body: Data(count: RemoteHTTPStreamedResponse.maxChunkBytes))])
        let data = try await WebDAVClient(transport: largest, credential: nil).downloadBackup(on: server, maxBytes: 10_000_000)
        XCTAssertEqual(data.count, RemoteHTTPStreamedResponse.maxChunkBytes)
    }

    func testWeakOrMissingETagRestartsFromZero() async throws {
        let full = MockHTTPTransport.Reply.status(200, headers: ["content-length": "\(payload.count)"], body: payload)
        for first in [firstHalf(etag: "W/\"weak\"", lastModified: "Sun, 06 Nov 1994 08:49:37 GMT"), firstHalf(etag: nil)] {
            let (server, item, target) = try setUpDownload()
            let transport = MockHTTPTransport(replies: [first, full])
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
            XCTAssertEqual(try Data(contentsOf: target), payload)
            XCTAssertNil(transport.requests[1][header: "range"], "No strong validator, no resume")
            XCTAssertNil(transport.requests[1][header: "if-range"])
        }
    }

    func testResumeIsBoundToTheEffectiveURLAndExactRange() async throws {
        let full = MockHTTPTransport.Reply.status(200, headers: ["content-length": "\(payload.count)", "etag": "\"v1\""],
                                                  body: payload)
        do {
            let (server, item, target) = try setUpDownload()
            let replies: [MockHTTPTransport.Reply] = [
                .status(302, headers: ["location": "/books/v1/a.txt"]), firstHalf(),
                .status(302, headers: ["location": "/books/v2/a.txt"]), rest(from: 8), full,
            ]
            let transport = MockHTTPTransport(replies: replies)
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
            XCTAssertEqual(try Data(contentsOf: target), payload)
            let requests = transport.requests
            let original = "https://dav.example.test/books/a.txt"
            XCTAssertEqual(requests.map { $0.url.absoluteString }, [
                original, "https://dav.example.test/books/v1/a.txt",
                original, "https://dav.example.test/books/v2/a.txt", original,
            ])
            XCTAssertEqual(requests.map { $0[header: "range"] }, [nil, nil, "bytes=8-", "bytes=8-", nil],
                           "A 206 from another resource restarts from zero")
        }
        for bad in [rest(from: 8, range: "bytes 8-15/20"), rest(from: 8, etag: nil)] {
            let (server, item, target) = try setUpDownload()
            let transport = MockHTTPTransport(replies: [firstHalf(), bad, full])
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
            XCTAssertEqual(try Data(contentsOf: target), payload)
            XCTAssertNil(transport.requests[2][header: "range"])
        }
        do {
            let (server, item, target) = try setUpDownload()
            let short = MockHTTPTransport.Reply.status(206, headers: ["content-range": "bytes 8-19/20", "etag": "\"v1\""],
                                                       body: payload[8..<12])
            let transport = MockHTTPTransport(replies: [firstHalf(), short, rest(from: 12)])
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
            XCTAssertEqual(try Data(contentsOf: target), payload)
            XCTAssertEqual(transport.requests[2][header: "range"], "bytes=12-")
        }
        do {
            let (server, item, target) = try setUpDownload()
            let long = MockHTTPTransport.Reply.status(206, headers: ["content-range": "bytes 8-19/20", "etag": "\"v1\""],
                                                      body: payload.suffix(from: 8) + Data("!".utf8))
            let transport = MockHTTPTransport(replies: [firstHalf(), long])
            await assertThrows(.invalidResponse) {
                try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testShortBodyWithoutErrorIsResumed() async throws {
        let (server, item, target) = try setUpDownload()
        var short = firstHalf()
        short.failure = nil
        let transport = MockHTTPTransport(replies: [short, rest(from: 8)])
        try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
        XCTAssertEqual(try Data(contentsOf: target), payload)
        XCTAssertEqual(transport.requests[1][header: "range"], "bytes=8-")
    }

    func testBadContentRangeOrChangedETagRestartsFromZero() async throws {
        let full = MockHTTPTransport.Reply.status(200, headers: ["content-length": "\(payload.count)", "etag": "\"v1\""],
                                                  body: payload)
        for bad in [rest(from: 8, range: "bytes 4-19/20"), rest(from: 8, range: "bytes 8-19/99"),
                    rest(from: 8, range: "bytes 8-19/*"), rest(from: 8, etag: "\"v2\""), rest(from: 8, range: "garbage")] {
            let (server, item, target) = try setUpDownload()
            let transport = MockHTTPTransport(replies: [firstHalf(), bad, full])
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
            XCTAssertEqual(try Data(contentsOf: target), payload)
            let requests = transport.requests
            XCTAssertEqual(requests.count, 3)
            XCTAssertNil(requests[2][header: "range"], "A mismatched 206 must restart without Range")
        }
    }

    func testCanonicallyEquivalentETagsNeverSpliceEqualLengthVersions() async throws {
        let newPayload = Data("ZYXWVUTSRQPONMLKJIHG".utf8)
        let nfc = "\"\u{00E9}\""
        let nfd = "\"e\u{0301}\""
        XCTAssertEqual(payload.count, newPayload.count)
        XCTAssertEqual(nfc, nfd)
        XCTAssertFalse(nfc.utf8.elementsEqual(nfd.utf8))

        for (oldTag, newTag) in [(nfc, nfd), (nfd, nfc)] {
            for offset in 1..<payload.count {
                let (server, item, target) = try setUpDownload()
                let length = "\(payload.count)"
                let transport = MockHTTPTransport(replies: [
                    .init(status: 200, headers: ["content-length": length, "etag": oldTag],
                          chunks: [payload.prefix(offset)], failure: .connectionFailed(.interrupted)),
                    .status(206, headers: ["content-range": "bytes \(offset)-\(payload.count - 1)/\(length)",
                                           "etag": newTag], body: newPayload.dropFirst(offset)),
                    .status(200, headers: ["content-length": length, "etag": newTag], body: newPayload),
                ])
                try await WebDAVClient(transport: transport, credential: nil)
                    .download(item, from: server, to: target, maxBytes: UInt64(newPayload.count))

                let context = "Split at \(offset), old tag bytes \(Array(oldTag.utf8))"
                XCTAssertEqual(try Data(contentsOf: target), newPayload, context)
                let requests = transport.requests
                XCTAssertEqual(requests.map { $0[header: "range"] }, [nil, "bytes=\(offset)-", nil], context)
                XCTAssertEqual(requests.map { $0[header: "if-range"].map { Data($0.utf8) } },
                               [nil, Data(oldTag.utf8), nil], context)
            }
        }
    }

    func testFullResponseToRangeRequestTruncatesAndRestarts() async throws {
        let (server, item, target) = try setUpDownload()
        let changed = Data("ZYXWVUTSRQPONMLKJIHG".utf8)
        let transport = MockHTTPTransport(replies: [
            firstHalf(),
            .status(200, headers: ["content-length": "\(changed.count)", "etag": "\"v2\""], body: changed),
        ])
        try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
        XCTAssertEqual(try Data(contentsOf: target), changed)
    }

    func testResumeGivesUpAfterThreeRetriesAndDeletesFile() async throws {
        let (server, item, target) = try setUpDownload()
        let transport = MockHTTPTransport { _, _ in
            .init(status: 200, headers: ["content-length": "20"], chunks: [Data("abc".utf8)], failure: .connectionFailed(.interrupted))
        }
        await assertThrows(.connectionFailed(.interrupted)) {
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
        }
        XCTAssertEqual(transport.requests.count, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testUnexpectedStatusOnResumeFails() async throws {
        let (server, item, target) = try setUpDownload()
        let transport = MockHTTPTransport(replies: [firstHalf(), .status(416)])
        await assertThrows(.unexpectedStatus(416)) {
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testByteCapRejectsEarlyAndWhileStreaming() async throws {
        let (server, item, target) = try setUpDownload()
        let declared = MockHTTPTransport(replies: [.status(200, headers: ["content-length": "20"], body: payload)])
        await assertThrows(.byteLimitExceeded(limit: 10)) {
            try await WebDAVClient(transport: declared, credential: nil).download(item, from: server, to: target, maxBytes: 10)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        let undeclared = MockHTTPTransport(replies: [
            .init(status: 200, chunks: [payload.prefix(6), payload.dropFirst(6).prefix(6)]),
        ])
        await assertThrows(.byteLimitExceeded(limit: 10)) {
            try await WebDAVClient(transport: undeclared, credential: nil).download(item, from: server, to: target, maxBytes: 10)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        let exact = MockHTTPTransport(replies: [.status(200, body: payload)])
        try await WebDAVClient(transport: exact, credential: nil).download(item, from: server, to: target, maxBytes: 20)
        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    func testCancellationMidBodyDeletesPartialFile() async throws {
        let (server, item, target) = try setUpDownload()
        let transport = MockHTTPTransport(replies: [
            .init(status: 200, headers: ["content-length": "20"], chunks: [payload.prefix(5)], blocksAfterChunks: true),
        ])
        let (wrote, wroteContinuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await WebDAVClient(transport: transport, credential: nil).download(
                item, from: server, to: target, maxBytes: 100, progress: { _ in wroteContinuation.yield() }
            )
        }
        for await _ in wrote { break }
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        task.cancel()
        do {
            try await task.value
            XCTFail("A cancelled download must throw")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(transport.requests.count, 1, "Cancellation is not a resumable failure")
    }

    func testCancellationWhileWaitingForResponseDeletesFile() async throws {
        let (server, item, target) = try setUpDownload()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let transport = MockHTTPTransport { _, _ in
            startedContinuation.yield()
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .status(200)
        }
        let task = Task {
            try await WebDAVClient(transport: transport, credential: nil).download(item, from: server, to: target, maxBytes: 100)
        }
        for await _ in started { break }
        task.cancel()
        do {
            try await task.value
            XCTFail("A cancelled download must throw")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testMissingFileAndExistingTargetAndBadTarget() async throws {
        let (server, item, target) = try setUpDownload()
        let missing = MockHTTPTransport(replies: [.status(404)])
        await assertThrows(.itemNotFound("/books/a.txt")) {
            try await WebDAVClient(transport: missing, credential: nil).download(item, from: server, to: target, maxBytes: 10)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        try Data("keep".utf8).write(to: target)
        let untouched = MockHTTPTransport(replies: [])
        await assertThrows(.invalidTemporaryFileURL) {
            try await WebDAVClient(transport: untouched, credential: nil).download(item, from: server, to: target, maxBytes: 10)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        XCTAssertEqual(untouched.requests.count, 0)

        await assertThrows(.invalidTemporaryFileURL) {
            try await WebDAVClient(transport: untouched, credential: nil).download(
                item, from: server, to: XCTUnwrap(URL(string: "https://example.test/x")), maxBytes: 10
            )
        }
    }

    func testReplacingDownloadPathKeepsWritesAndCleanupOnOriginalFile() async throws {
        let directory = try makeScratchDirectory()
        let target = directory.appendingPathComponent("download")
        let original = directory.appendingPathComponent("original")
        let replacement = Data("keep this file".utf8)

        await assertThrows(.invalidTemporaryFileURL) {
            try await RemoteFileSink.write(to: target, maxBytes: 64) { sink in
                try sink.append(Data("first".utf8))
                try FileManager.default.moveItem(at: target, to: original)
                try replacement.write(to: target)
                try sink.reset()
                try sink.append(Data("second".utf8))
                XCTAssertEqual(try Data(contentsOf: original), Data("second".utf8))
            }
        }
        XCTAssertEqual(try Data(contentsOf: target), replacement)
        XCTAssertEqual(try Data(contentsOf: original), Data())
    }

    func testContentRangeParsing() {
        XCTAssertEqual(RemoteContentRange("bytes 8-19/20"), RemoteContentRange("bytes 8-19/20"))
        XCTAssertEqual(RemoteContentRange("bytes 8-19/20")?.complete, 20)
        XCTAssertNil(RemoteContentRange("bytes 8-19/*")?.complete)
        XCTAssertNotNil(RemoteContentRange("bytes 8-19/*"))
        for bad in ["bytes 9-8/20", "bytes 8-20/20", "items 0-1/2", "bytes +1-2/3", "bytes 1-2", nil] {
            XCTAssertNil(RemoteContentRange(bad), bad ?? "nil")
        }
    }
}
