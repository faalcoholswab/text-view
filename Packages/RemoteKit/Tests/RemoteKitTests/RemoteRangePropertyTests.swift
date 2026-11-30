import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class RemoteRangePropertyTests: XCTestCase {
    func testChangedBlockValidatorAtomicallyInvalidatesPreviouslyReadBlocks() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let item = RemoteItem.ID(serverID: server.id, key: "/books/book.cbz")
        let block = RemoteRangeReader.blockSize
        for tail in 1...3 {
            for firstTag in ["\"one\"", "\"two\""] {
                for nextTag in [nil, firstTag, "\"changed\"", "W/\(firstTag)"] as [String?] {
                    let total = block + tail
                    var tailFields = ["content-range": "bytes \(block)-\(total - 1)/\(total)"]
                    tailFields["etag"] = nextTag
                    let transport = MockHTTPTransport(replies: [
                        .status(206, headers: ["content-range": "bytes 0-0/\(total)", "etag": firstTag], body: Data([1])),
                        .status(206, headers: ["content-range": "bytes 0-\(block - 1)/\(total)", "etag": firstTag],
                                body: Data(repeating: 1, count: block)),
                        .status(206, headers: tailFields, body: Data(repeating: 2, count: tail)),
                    ])
                    let label = "tail=\(tail) opened=\(firstTag) later=\(nextTag ?? "none")"
                    let reader = try await RemoteRangeReader.openWebDAV(item, on: server, credential: nil, transport: transport)
                    let first = try await reader.read(at: 0, count: 1)
                    XCTAssertEqual(first, Data([1]), label)
                    if nextTag == firstTag {
                        let across = try await reader.read(at: UInt64(block - 1), count: tail + 1)
                        XCTAssertEqual(across, Data([1] + Array(repeating: 2, count: tail)), label)
                    } else {
                        for offset in [block, 0] {
                            do {
                                _ = try await reader.read(at: UInt64(offset), count: 1)
                                XCTFail("Returned bytes from an invalidated snapshot: \(label) offset=\(offset)")
                            } catch {
                                XCTAssertEqual(error as? RemoteRangeError, .representationChanged, label)
                            }
                        }
                    }
                    XCTAssertEqual(transport.requests.count, 3, label)
                    XCTAssertEqual(transport.requests.map { $0[header: "if-match"] }, [nil, firstTag, firstTag], label)
                }
            }
        }
    }

    func testDownloadResumesOnlyFromTheExactOffsetAndMatchingStrongValidator() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let item = RemoteItem.ID(serverID: server.id, key: "/books/book.cbz")
        let directory = try makeScratchDirectory()
        let full = Data([1, 2, 3, 4, 5, 6])
        for cut in 1..<full.count {
            for (validator, canResume) in [(nil, false), ("W/\"v1\"", false), ("\"v1\"", true)] as [(String?, Bool)] {
                let target = directory.appendingPathComponent(UUID().uuidString)
                var headers = ["content-length": "\(full.count)"]
                headers["etag"] = validator
                let interrupted = MockHTTPTransport.Reply(status: 200, headers: headers, chunks: [full.prefix(cut)],
                                                        failure: .connectionFailed(.interrupted))
                let restart = MockHTTPTransport.Reply.status(200, body: full)
                let resume = MockHTTPTransport.Reply.status(206, headers: [
                    "etag": "\"v1\"", "content-range": "bytes \(cut)-\(full.count - 1)/\(full.count)",
                ], body: Data(full.dropFirst(cut)))
                let transport = MockHTTPTransport(replies: [interrupted, canResume ? resume : restart])
                let label = "cut=\(cut) validator=\(validator ?? "none")"
                do {
                    try await WebDAVClient(transport: transport, credential: nil)
                        .download(item, from: server, to: target, maxBytes: UInt64(full.count))
                    XCTAssertEqual(try Data(contentsOf: target), full, label)
                    XCTAssertEqual(transport.requests.map { $0[header: "range"] }, [nil, canResume ? "bytes=\(cut)-" : nil], label)
                    XCTAssertEqual(transport.requests.map { $0[header: "if-range"] }, [nil, canResume ? validator : nil], label)
                } catch { XCTFail("\(label): \(error)") }
            }
        }
    }

    func testInvalidationIsDeliveredEvenWhenTheOnlyBlockWaiterHasCancelled() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/books/")
        let item = RemoteItem.ID(serverID: server.id, key: "/books/book.cbz")
        let start = RemoteRangeReader.blockSize
        for count in 1...3 {
            for cancelled in [false, true] {
                let label = "count=\(count) cancelled=\(cancelled)"
                let arrived = XCTestExpectation(description: "Block request reached the transport")
                let invalidated = XCTestExpectation(description: "Snapshot invalidation was delivered")
                let finished = XCTestExpectation(description: "Block waiter finished")
                let (held, release) = AsyncStream<Void>.makeStream()
                let total = start + count
                let transport = MockHTTPTransport { _, index in
                    if index == 0 {
                        return .status(206, headers: ["content-range": "bytes 0-0/\(total)", "etag": "\"initial\""], body: Data([1]))
                    }
                    arrived.fulfill()
                    var iterator = held.makeAsyncIterator()
                    _ = await iterator.next()
                    return .status(206, headers: ["content-range": "bytes \(start)-\(total - 1)/\(total)", "etag": "\"updated\""],
                                   body: Data(count: count))
                }
                let reader = try await RemoteRangeReader.openWebDAV(item, on: server, credential: nil, transport: transport)
                await reader.onInvalidation { invalidated.fulfill() }
                let request = Task {
                    defer { finished.fulfill() }
                    return try await reader.read(at: UInt64(start), count: count)
                }
                defer { release.finish(); request.cancel() }
                guard await XCTWaiter.fulfillment(of: [arrived], timeout: 1) == .completed else {
                    return XCTFail("Block request did not arrive: \(label)")
                }
                if cancelled {
                    request.cancel()
                    guard await XCTWaiter.fulfillment(of: [finished], timeout: 1) == .completed else {
                        return XCTFail("Cancelled waiter did not finish before the response: \(label)")
                    }
                    do {
                        _ = try await request.value
                        XCTFail("Cancelled waiter returned data: \(label)")
                    } catch is CancellationError {
                    } catch { XCTFail("\(label): \(error)") }
                }
                release.finish()
                let events = cancelled ? [invalidated] : [invalidated, finished]
                guard await XCTWaiter.fulfillment(of: events, timeout: 1) == .completed else {
                    return XCTFail("Block response did not invalidate the snapshot: \(label)")
                }
                if !cancelled {
                    do {
                        _ = try await request.value
                        XCTFail("Waiter returned a changed snapshot: \(label)")
                    } catch { XCTAssertEqual(error as? RemoteRangeError, .representationChanged, label) }
                }
                XCTAssertEqual(transport.requests.count, 2, label)
            }
        }
    }
}
