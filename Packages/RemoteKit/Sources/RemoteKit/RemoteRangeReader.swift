import Foundation
import ReaderCore

public enum RemoteRangeError: LocalizedError, Equatable, Sendable {
    case rangeNotSupported
    case representationChanged
    case unknownSize
    case invalidRead

    public var errorDescription: String? {
        switch self {
        case .rangeNotSupported: return "The server does not support HTTP byte ranges. Download the file to read it."
        case .representationChanged: return "The remote file changed while reading. Reopen it to continue."
        case .unknownSize: return "The server did not report the size of the remote file."
        case .invalidRead: return "The requested bytes are outside the remote file."
        }
    }
}

/// A backend-provided GET for the actual archive (not a page/transcoding endpoint). Redirects
/// always stay on the initial request's origin and may be further restricted by the provider.
/// A provider's Bearer authorization is handled by RemoteHTTPClient and limited to the server's
/// origin. `Accept` is the only caller header forwarded directly; Basic and Digest use the configured credential.
public struct RemoteRangeRequest: Sendable {
    public let request: RemoteHTTPRequest
    let allowsRedirect: @Sendable (URL) -> Bool

    public init(_ request: RemoteHTTPRequest, allowsRedirect: @escaping @Sendable (URL) -> Bool = { _ in true }) {
        self.request = request
        self.allowsRedirect = allowsRedirect
    }
}

/// A per-open snapshot for positional reads. Caches aligned blocks, never the whole file;
/// simultaneous callers share in-flight blocks and cancel a fetch when its last caller leaves.
public actor RemoteRangeReader {
    public static let blockSize = 256 * 1024
    public static let defaultCacheBlocks = 16
    public nonisolated let byteCount: UInt64

    private typealias Fetch = @Sendable (UInt64, Int) async throws -> Data
    private typealias SendRange = @Sendable (RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse
    private let fetch: Fetch
    private let capacity: Int
    private var blocks: [UInt64: Data] = [:]
    private var recency: [UInt64] = []
    private var pending: [UInt64: Pending] = [:]
    private var invalidated = false
    private var invalidationHandlers: [@Sendable () -> Void] = []

    private struct Pending {
        let token: UUID
        let job: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data, Error>]
    }

    private init(byteCount: UInt64, cacheBlocks: Int, fetch: @escaping Fetch) {
        self.byteCount = byteCount
        self.capacity = max(1, cacheBlocks)
        self.fetch = fetch
    }

    public static func openHTTP(
        _ request: RemoteRangeRequest, item: RemoteItem.ID, on server: RemoteServer,
        credential: RemoteCredential?, transport: any RemoteHTTPTransport, cacheBlocks: Int = defaultCacheBlocks
    ) async throws -> RemoteRangeReader {
        try item.requireServer(server)
        guard server.kind.usesHTTP else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        let http = RemoteHTTPClient(transport: transport, credential: credential)
        return try await openHTTP(request.request, item: item, cacheBlocks: cacheBlocks) { input in
            try await http.sendRange(input, using: request, on: server)
        }
    }

    /// Uses the library's original download endpoint and authenticated request path for every block.
    public static func openHTTP(
        _ item: RemoteItem.ID, on server: RemoteServer, library: any RemoteHTTPDownloadLibrary,
        cacheBlocks: Int = defaultCacheBlocks
    ) async throws -> RemoteRangeReader {
        try item.requireServer(server)
        guard server.kind.usesHTTP else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        let request = try await library.downloadRequest(for: item, on: server)
        return try await openHTTP(request, item: item, cacheBlocks: cacheBlocks) { input in
            try await library.sendDownloadRequest(input, for: item, on: server)
        }
    }

    private static func openHTTP(
        _ request: RemoteHTTPRequest, item: RemoteItem.ID, cacheBlocks: Int, send: @escaping SendRange
    ) async throws -> RemoteRangeReader {
        guard request.method.uppercased() == "GET", request.body == nil, request.bodyFileURL == nil else {
            throw RemoteLibraryError.invalidItem(item.key.remoteDiagnosticKey)
        }
        // Do not trust listing metadata or HEAD. A one-byte GET proves range support and pins
        // the final URL, size and validator before any ZIP offsets are interpreted.
        let (version, _) = try await RemoteHTTPClient.fetchRange(request, item: item, from: 0, through: 0, send: send)
        return RemoteRangeReader(byteCount: version.byteCount, cacheBlocks: cacheBlocks) { offset, count in
            try await RemoteHTTPClient.fetchRange(request, item: item, from: offset,
                                                 through: offset + UInt64(count - 1), version: version, send: send).1
        }
    }

    public static func openWebDAV(
        _ item: RemoteItem.ID, on server: RemoteServer, credential: RemoteCredential?,
        transport: any RemoteHTTPTransport, cacheBlocks: Int = defaultCacheBlocks
    ) async throws -> RemoteRangeReader {
        guard server.kind == .webDAV else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        let library = WebDAVClient(transport: transport, credential: credential)
        return try await openHTTP(item, on: server, library: library, cacheBlocks: cacheBlocks)
    }

    public static func openSMB(
        _ item: RemoteItem.ID, on server: RemoteServer, credential: RemoteCredential?,
        transport: any SMBTransport, cacheBlocks: Int = defaultCacheBlocks
    ) async throws -> RemoteRangeReader {
        guard server.kind == .smb else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        try item.requireServer(server)
        let root = try SMBPath(url: server.endpoint)
        let segments = try filePath(item, under: [root.share] + root.components)
        let path = try SMBPath(host: root.host, port: root.port, share: root.share,
                               components: Array(segments.dropFirst()))
        let attributes = try await transport.attributesOfItem(at: path, credential: credential)
        try Task.checkCancellation()
        guard !attributes.isDirectory else { throw RemoteLibraryError.itemIsDirectory(item.key) }
        guard let size = attributes.byteCount else { throw RemoteRangeError.unknownSize }
        guard attributes.modifiedAt != nil else { throw RemoteRangeError.rangeNotSupported }
        let validate: @Sendable () async throws -> Void = {
            guard try await transport.attributesOfItem(at: path, credential: credential) == attributes else {
                throw RemoteRangeError.representationChanged
            }
        }
        return RemoteRangeReader(byteCount: size, cacheBlocks: cacheBlocks) { offset, count in
            do {
                // A pathname can be replaced while the transport is reading it.
                try await validate()
                let bytes = try await transport.read(path, offset: offset, length: count, credential: credential)
                try await validate()
                guard bytes.count == count else { throw RemoteLibraryError.invalidResponse }
                return bytes
            } catch RemoteLibraryError.itemNotFound(_), RemoteLibraryError.directoryNotFound(_),
                    RemoteLibraryError.itemIsDirectory(_) {
                throw RemoteRangeError.representationChanged
            }
        }
    }

    private static func filePath(_ item: RemoteItem.ID, under root: [String]) throws -> [String] {
        let directory = item.key.hasSuffix("/")
        guard let segments = RemotePath.segments(percentEncodedPath: item.key),
              RemotePath.key(segments, isDirectory: directory) == item.key, RemotePath.hasPrefix(segments, root)
        else { throw RemoteLibraryError.invalidItem(item.key.remoteDiagnosticKey) }
        guard !directory, segments.count > root.count else { throw RemoteLibraryError.itemIsDirectory(item.key) }
        return segments
    }

    /// Calls `handler` once when the snapshot is invalidated (immediately if it already is),
    /// whichever request found the change, including one whose callers were all cancelled.
    /// It runs on the reader's actor, so it should only hand the event to its owner.
    public func onInvalidation(_ handler: @escaping @Sendable () -> Void) {
        if invalidated { handler() } else { invalidationHandlers.append(handler) }
    }

    /// Returns exactly `count` bytes or throws, including when a snapshot has been invalidated.
    public func read(at offset: UInt64, count: Int) async throws -> Data {
        try Task.checkCancellation()
        guard !invalidated else { throw RemoteRangeError.representationChanged }
        guard count >= 0, offset <= byteCount, UInt64(count) <= byteCount - offset else {
            throw RemoteRangeError.invalidRead
        }
        let stride = UInt64(Self.blockSize)
        var position = offset
        var result = Data()
        while result.count < count {
            let start = position - position % stride
            let block = try await block(at: start)
            try Task.checkCancellation()
            guard !invalidated else { throw RemoteRangeError.representationChanged }
            let first = Int(position - start)
            let take = min(count - result.count, block.count - first)
            result.append(block.dropFirst(first).prefix(take))
            position += UInt64(take)
        }
        return result
    }

    private func block(at start: UInt64) async throws -> Data {
        if let bytes = blocks[start] {
            touch(start)
            return bytes
        }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if invalidated {
                    continuation.resume(throwing: RemoteRangeError.representationChanged)
                } else if let bytes = blocks[start] {
                    touch(start)
                    continuation.resume(returning: bytes)
                } else if pending[start] != nil {
                    pending[start]?.waiters[waiter] = continuation
                } else {
                    let token = UUID()
                    let length = Int(min(UInt64(Self.blockSize), byteCount - start))
                    let job = Task {
                        let result: Result<Data, Error>
                        do { result = .success(try await fetch(start, length)) }
                        catch { result = .failure(error) }
                        finish(start, token: token, result: result)
                    }
                    pending[start] = Pending(token: token, job: job, waiters: [waiter: continuation])
                }
            }
        } onCancel: {
            Task { await self.cancel(start, waiter: waiter) }
        }
    }

    private func touch(_ start: UInt64) {
        if let index = recency.firstIndex(of: start) { recency.remove(at: index) }
        recency.append(start)
    }

    private func finish(_ start: UInt64, token: UUID, result: Result<Data, Error>) {
        if case let .failure(error) = result, (error as? RemoteRangeError) == .representationChanged {
            invalidate(with: error)
            return
        }
        guard let block = pending[start], block.token == token else { return }
        pending[start] = nil
        if case let .success(bytes) = result {
            blocks[start] = bytes
            touch(start)
            if recency.count > capacity { blocks[recency.removeFirst()] = nil }
        }
        for waiter in block.waiters.values { waiter.resume(with: result) }
    }

    private func invalidate(with error: Error) {
        guard !invalidated else { return }
        invalidated = true
        blocks.removeAll()
        recency.removeAll()
        let stale = pending
        pending.removeAll()
        for block in stale.values {
            block.job.cancel()
            for waiter in block.waiters.values { waiter.resume(throwing: error) }
        }
        let handlers = invalidationHandlers
        invalidationHandlers.removeAll()
        for handler in handlers { handler() }
    }

    private func cancel(_ start: UInt64, waiter: UUID) {
        guard var block = pending[start], let waiting = block.waiters.removeValue(forKey: waiter) else { return }
        if block.waiters.isEmpty {
            pending[start] = nil
            block.job.cancel()
        } else {
            pending[start] = block
        }
        waiting.resume(throwing: CancellationError())
    }
}
