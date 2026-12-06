import Dispatch
import Foundation

// Callers need the original transport error to choose between retry and reopen.
struct RemoteByteSourceFailure: Error {
    let underlying: Error
}

// Blocking reads must stay off the main thread and cooperative executors.
public struct RemoteRandomAccessByteSource: RandomAccessByteSource {
    typealias ReadStarter = @Sendable (@escaping @Sendable () async -> Void) -> Task<Void, Never>

    public let byteCount: UInt64
    private let readBytes: @Sendable (UInt64, Int) async throws -> Data
    private let startRead: ReadStarter

    public init(byteCount: UInt64, read: @escaping @Sendable (UInt64, Int) async throws -> Data) {
        self.init(byteCount: byteCount, read: read) { body in
            Task.detached(priority: .userInitiated) { await body() }
        }
    }

    init(byteCount: UInt64, read: @escaping @Sendable (UInt64, Int) async throws -> Data,
         startRead: @escaping ReadStarter) {
        self.byteCount = byteCount
        self.readBytes = read
        self.startRead = startRead
    }

    private static let queue = DispatchQueue(label: "ArchiveKit.remoteZIP", qos: .userInitiated, attributes: .concurrent)
    private static let operationKey = "ArchiveKit.RemoteRandomAccessByteSource.operation"

    public static func withBlockingIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let operation = ReadOperation()
        return try await withTaskCancellationHandler {
            let value: T = try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    let thread = Thread.current
                    thread.threadDictionary[operationKey] = operation
                    defer { thread.threadDictionary.removeObject(forKey: operationKey) }
                    continuation.resume(with: Result {
                        do {
                            try operation.checkCancellation()
                            return try work()
                        } catch {
                            try operation.checkCancellation()
                            throw error
                        }
                    })
                }
            }
            try Task.checkCancellation()
            return value
        } onCancel: {
            operation.cancel()
        }
    }

    public func read(at offset: UInt64, count: Int) throws -> Data {
        dispatchPrecondition(condition: .onQueue(Self.queue))
        let operation = Thread.current.threadDictionary[Self.operationKey] as! ReadOperation
        try operation.checkCancellation()
        guard count >= 0, offset <= byteCount, UInt64(count) <= byteCount - offset else {
            throw ZipFileError.shortRead
        }
        guard count > 0 else { return Data() }
        let output = ReadOutput()
        guard operation.begin(output) else { throw CancellationError() }
        defer { operation.clear() }
        let readBytes = self.readBytes
        let job = startRead {
            let result: Result<Data, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await readBytes(offset, count))
            } catch {
                result = .failure(error)
            }
            output.resolve(result)
        }
        operation.attach(job)
        let result = output.wait()
        do {
            let bytes = try result.get()
            guard bytes.count == count else { throw ZipFileError.shortRead }
            return bytes
        } catch let error as ZipFileError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RemoteByteSourceFailure(underlying: error)
        }
    }

    private final class ReadOperation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var output: ReadOutput?
        private var job: Task<Void, Never>?

        func begin(_ output: ReadOutput) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                self.output = output
                return true
            }
        }

        func attach(_ job: Task<Void, Never>) {
            let alreadyCancelled = lock.withLock {
                guard !cancelled else { return true }
                self.job = job
                return false
            }
            if alreadyCancelled { job.cancel() }
        }

        func clear() {
            lock.withLock {
                output = nil
                job = nil
            }
        }

        func checkCancellation() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }

        func cancel() {
            let (output, job) = lock.withLock {
                cancelled = true
                return (self.output, self.job)
            }
            // The async transport may ignore cancellation.
            output?.resolve(.failure(CancellationError()))
            job?.cancel()
        }
    }

    private final class ReadOutput: @unchecked Sendable {
        private let lock = NSLock()
        private let ready = DispatchSemaphore(value: 0)
        private var result: Result<Data, Error>?

        func resolve(_ result: Result<Data, Error>) {
            let won = lock.withLock {
                guard self.result == nil else { return false }
                self.result = result
                return true
            }
            if won { ready.signal() }
        }

        func wait() -> Result<Data, Error> {
            ready.wait()
            return lock.withLock { result! }
        }
    }
}
