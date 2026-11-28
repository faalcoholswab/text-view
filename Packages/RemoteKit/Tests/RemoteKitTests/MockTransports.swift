import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

/// A scripted in-memory HTTP transport. The handler sees each request and its zero-based index.
final class MockHTTPTransport: RemoteHTTPTransport, @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        /// Thrown by the body stream after `chunks`.
        var failure: RemoteLibraryError?
        /// Keep the body open after `chunks` until the consuming task is cancelled.
        var blocksAfterChunks = false

        static func status(_ status: Int, headers: [String: String] = [:], body: Data = Data()) -> Reply {
            Reply(status: status, headers: headers, chunks: body.isEmpty ? [] : [body])
        }

        static func text(_ status: Int, _ body: String, headers: [String: String] = [:]) -> Reply {
            .status(status, headers: headers, body: Data(body.utf8))
        }
    }

    typealias Handler = @Sendable (RemoteHTTPRequest, Int) async throws -> Reply

    private let lock = NSLock()
    private var recorded: [RemoteHTTPRequest] = []
    private var recordedBodies: [Data?] = []
    private var cancelled = 0
    private let handler: Handler

    /// Bodies whose stream terminated unfinished (`onTermination(.cancelled)`).
    var cancelledBodies: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    /// Replies in order; extra requests fail the test.
    convenience init(replies: [Reply]) {
        self.init { _, index in
            guard index < replies.count else {
                XCTFail("Unexpected request #\(index + 1)")
                return .status(599)
            }
            return replies[index]
        }
    }

    var requests: [RemoteHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var requestFileBodies: [Data?] {
        lock.lock()
        defer { lock.unlock() }
        return recordedBodies
    }

    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        try await send(request, uploadProgress: nil)
    }

    func send(_ request: RemoteHTTPRequest, uploadProgress: RemoteUploadProgressHandler?) async throws -> RemoteHTTPStreamedResponse {
        let fileData = try request.bodyFileURL.map { try Data(contentsOf: $0) }
        let index: Int = {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(request)
            recordedBodies.append(fileData)
            return recorded.count - 1
        }()
        try Task.checkCancellation()
        if let fileData {
            uploadProgress?(UInt64(fileData.count), UInt64(fileData.count))
        }
        let reply = try await handler(request, index)
        let response = RemoteHTTPResponse(statusCode: reply.status, url: request.url, headerFields: reply.headers)
        let body = AsyncThrowingStream<Data, Error> { continuation in
            continuation.onTermination = { [weak self] termination in
                guard case .cancelled = termination, let self else { return }
                self.lock.lock()
                self.cancelled += 1
                self.lock.unlock()
            }
            for chunk in reply.chunks { continuation.yield(chunk) }
            if let failure = reply.failure {
                continuation.finish(throwing: failure)
            } else if !reply.blocksAfterChunks {
                continuation.finish()
            }
        }
        return RemoteHTTPStreamedResponse(response: response, body: body)
    }
}

/// An in-memory SMB share keyed by `SMBPath.description`.
final class MockSMBTransport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    let directories: [String: [SMBDirectoryEntry]]
    let files: [String: Data]
    let credentialSeen = LockedBox<RemoteCredential?>(nil)

    init(directories: [String: [SMBDirectoryEntry]], files: [String: Data]) {
        self.directories = directories
        self.files = files
    }

    var log: [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    private func record(_ call: String) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    func contentsOfDirectory(at path: SMBPath, credential: RemoteCredential?) async throws -> [SMBDirectoryEntry] {
        record("list \(path)")
        credentialSeen.value = credential
        guard let entries = directories[path.description] else {
            throw RemoteLibraryError.directoryNotFound(path.description)
        }
        return entries
    }

    func read(_ path: SMBPath, offset: UInt64, length: Int, credential: RemoteCredential?) async throws -> Data {
        record("read \(path) \(offset) \(length)")
        guard let data = files[path.description] else { throw RemoteLibraryError.itemNotFound(path.description) }
        guard offset < UInt64(data.count) else { return Data() }
        let start = Int(offset)
        return data.subdata(in: start..<min(data.count, start + length))
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

extension XCTestCase {
    func assertThrows(_ expected: RemoteLibraryError, file: StaticString = #filePath, line: UInt = #line,
                      _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as RemoteLibraryError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Expected \(expected), got \(error)", file: file, line: line)
        }
    }

    func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func makeServer(_ kind: RemoteServer.Kind, _ endpoint: String) throws -> RemoteServer {
        try RemoteServer(name: "테스트", kind: kind, endpoint: XCTUnwrap(URL(string: endpoint)), credentialID: UUID())
    }
}

let mufasa = RemoteCredential(username: "Mufasa", password: "Circle of Life")
let rfcCNonce = "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ"
let rfcNonce = "7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v"
let rfcOpaque = "FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS"

/// The value of one `name=value` field in an Authorization header, quotes removed.
func authorizationField(_ header: String?, _ name: String) -> String? {
    guard let header else { return nil }
    let challenge = RemoteAuthChallenge.parse(header).first
    return challenge?.parameters[name]
}
