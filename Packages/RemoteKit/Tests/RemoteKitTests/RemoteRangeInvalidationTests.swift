import Foundation
import ReaderCore
import RemoteKit
import XCTest

final class RemoteRangeInvalidationTests: XCTestCase {
    func testCancelledPrefetchThatFindsChangedETagStillNotifiesObserver() async throws {
        let transport = HeldChangedRangeTransport()
        let server = try RemoteServer(name: "Test", kind: .webDAV,
                                      endpoint: XCTUnwrap(URL(string: "https://dav.example/books/")))
        let reader = try await RemoteRangeReader.openWebDAV(.init(serverID: server.id, key: "/books/test.cbz"),
                                                            on: server, credential: nil, transport: transport)
        let invalidated = expectation(description: "The reader reports the changed snapshot")
        await reader.onInvalidation { invalidated.fulfill() }

        let prefetch = Task { try await reader.read(at: 262_144, count: 1) }
        await transport.waitForHeldRequest()
        prefetch.cancel()
        do {
            _ = try await prefetch.value
            XCTFail("A cancelled prefetch returned bytes")
        } catch is CancellationError {
            // Its only waiter is gone before the server answers.
        }
        await transport.releaseChangedResponse()

        await fulfillment(of: [invalidated], timeout: 2)
    }
}

private actor HeldChangedRangeTransport: RemoteHTTPTransport {
    private var held: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        let range = request[header: "range"]
        let changed = range == "bytes=262144-524287"
        if changed {
            await withCheckedContinuation { continuation in
                held = continuation
                arrival?.resume()
                arrival = nil
            }
        }
        let (first, end) = changed ? (262_144, 524_287) : (0, 0)
        let data = Data(count: end - first + 1)
        return RemoteHTTPStreamedResponse(
            response: .init(statusCode: 206, url: request.url, headerFields: [
                "content-range": "bytes \(first)-\(end)/600000", "content-length": "\(data.count)",
                "etag": changed ? "\"changed\"" : "\"initial\""
            ]), body: AsyncThrowingStream { continuation in
                continuation.yield(data)
                continuation.finish()
            }
        )
    }

    func waitForHeldRequest() async {
        guard held == nil else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func releaseChangedResponse() {
        held?.resume()
        held = nil
    }
}
