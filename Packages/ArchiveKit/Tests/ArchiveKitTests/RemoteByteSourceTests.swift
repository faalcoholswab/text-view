@testable import ArchiveKit
import Foundation
import XCTest

final class RemoteByteSourceTests: XCTestCase {
    private enum TransportError: Error {
        case fileChanged
    }

    func testZIPOpenPreservesAsyncTransportFailure() async throws {
        let source = RemoteRandomAccessByteSource(byteCount: 22) { _, _ in
            throw TransportError.fileChanged
        }
        do {
            _ = try await RemoteRandomAccessByteSource.withBlockingIO {
                try ZipArchiveReader(source: source, limits: .comicBook)
            }
            XCTFail("Ignored the source error")
        } catch {
            XCTAssertEqual(error as? TransportError, .fileChanged)
        }
    }

    func testCancellingBlockingOperationCancelsAsyncRead() async throws {
        let (started, start) = AsyncStream<Void>.makeStream()
        let (response, holdResponse) = AsyncStream<Data>.makeStream()
        defer { holdResponse.finish() }
        let source = RemoteRandomAccessByteSource(byteCount: 22) { _, _ in
            start.yield(())
            start.finish()
            var waiting = response.makeAsyncIterator()
            _ = await waiting.next()
            try Task.checkCancellation()
            return Data(count: 22)
        }
        let opening = Task {
            try await RemoteRandomAccessByteSource.withBlockingIO {
                try ZipArchiveReader(source: source, limits: .comicBook)
            }
        }
        var waiting = started.makeAsyncIterator()
        _ = await waiting.next()
        opening.cancel()
        do {
            _ = try await opening.value
            XCTFail("Completed a cancelled ZIP read")
        } catch is CancellationError {
            // The response was never supplied; cancellation had to reach the suspended read.
        }
    }

    func testCancellationWakesWorkerBeforeNonCooperativeCallbackReturns() async throws {
        let (started, hold) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let workerExited = expectation(description: "The blocking ZIP worker exits while its callback is still held")
        let callbackExited = expectation(description: "The held callback eventually returns")
        let source = RemoteRandomAccessByteSource(byteCount: 22) { _, _ in
            defer { callbackExited.fulfill() }
            await withCheckedContinuation { continuation in
                hold.yield(continuation)
                hold.finish()
            }
            return Data(count: 22)
        }
        let opening = Task {
            try await RemoteRandomAccessByteSource.withBlockingIO {
                defer { workerExited.fulfill() }
                return try ZipArchiveReader(source: source, limits: .comicBook)
            }
        }

        var waiting = started.makeAsyncIterator()
        let heldCallback = await waiting.next()
        let release = try XCTUnwrap(heldCallback)
        opening.cancel()
        await fulfillment(of: [workerExited], timeout: 2)
        // Release even on regression so the blocked worker and detached task can exit.
        release.resume()
        await fulfillment(of: [callbackExited], timeout: 2)
        do {
            _ = try await opening.value
            XCTFail("Accepted a late result after cancellation")
        } catch is CancellationError {
            // The bridge must give the caller cancellation, not the late bytes.
        }
    }

    func testCancellationBeforeImmediateCallbackFailureWins() async throws {
        let opening = OpeningTask()
        let source = RemoteRandomAccessByteSource(byteCount: 22, read: { _, _ in
            // Cancel as soon as the async read starts, then fail without suspending or checking.
            opening.cancel()
            throw TransportError.fileChanged
        }, startRead: { body in
            // Finish the whole read before the bridge gets control back from starting it.
            let finished = DispatchSemaphore(value: 0)
            let job = Task.detached {
                await body()
                finished.signal()
            }
            finished.wait()
            return job
        })
        let task = Task {
            try await RemoteRandomAccessByteSource.withBlockingIO {
                opening.waitUntilInstalled()
                return try ZipArchiveReader(source: source, limits: .comicBook)
            }
        }
        opening.install(task)
        do {
            _ = try await task.value
            XCTFail("Completed a cancelled ZIP read")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)")
        }
    }
}

/// Lets the callback cancel the very task whose blocking worker is waiting for it.
private final class OpeningTask: @unchecked Sendable {
    private let lock = NSLock()
    private let installed = DispatchSemaphore(value: 0)
    private var task: Task<ZipArchiveReader, Error>?

    func install(_ task: Task<ZipArchiveReader, Error>) {
        lock.withLock { self.task = task }
        installed.signal()
    }

    func waitUntilInstalled() { installed.wait() }

    func cancel() { lock.withLock { task }?.cancel() }
}
