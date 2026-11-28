#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import ReaderCore

/// Module-qualified so it never resolves to a type's own `close()` method.
private func posixClose(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    Darwin.close(fd)
    #else
    Glibc.close(fd)
    #endif
}

/// The download target shared by every backend: a file this attempt creates (never overwrites), written
/// through a `FileHandle` with the caller's byte cap enforced on bytes actually written.
final class RemoteFileSink {
    let url: URL
    let maxBytes: UInt64
    private(set) var written: UInt64 = 0
    private let handle: FileHandle
    private let identity: stat
    private var isClosed = false

    private init(url: URL, maxBytes: UInt64, mode: mode_t) throws {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw RemoteLibraryError.invalidTemporaryFileURL }
        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw RemoteLibraryError.invalidTemporaryFileURL }
        var file = stat()
        guard fstat(fd, &file) == 0 else {
            _ = posixClose(fd)
            throw RemoteLibraryError.invalidTemporaryFileURL
        }
        identity = file
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.url = url
        self.maxBytes = maxBytes
    }

    /// Creates the file, runs `body`, and closes it. On any error or cancellation the file is closed and removed.
    static func write<T>(to url: URL, maxBytes: UInt64, mode: mode_t = 0o600,
                         _ body: (RemoteFileSink) async throws -> T) async throws -> T {
        let sink = try RemoteFileSink(url: url, maxBytes: maxBytes, mode: mode)
        do {
            let result = try await body(sink)
            try Task.checkCancellation()
            guard sink.ownsPath else { throw RemoteLibraryError.invalidTemporaryFileURL }
            try sink.close()
            return result
        } catch {
            sink.discard()
            throw error
        }
    }

    func append(_ data: Data) throws {
        guard UInt64(data.count) <= maxBytes - written else { throw RemoteLibraryError.byteLimitExceeded(limit: maxBytes) }
        try handle.write(contentsOf: data)
        written += UInt64(data.count)
    }

    /// Truncates to zero bytes so a download can restart from the beginning.
    func reset() throws {
        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
        written = 0
    }

    func dataForCache(upTo limit: Int) throws -> Data? {
        guard written <= UInt64(limit) else { return nil }
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        return UInt64(data.count) == written ? data : nil
    }

    private var ownsPath: Bool {
        var entry = stat()
        guard lstat(url.path, &entry) == 0, identity.st_dev == entry.st_dev, identity.st_ino == entry.st_ino else {
            return false
        }
        #if canImport(Darwin)
        return identity.st_gen == entry.st_gen
        #else
        return true
        #endif
    }

    private func close() throws {
        isClosed = true
        try handle.close()
    }

    private func discard() {
        if !isClosed { try? handle.truncate(atOffset: 0) }
        if ownsPath { _ = unlink(url.path) }
        if !isClosed { try? close() }
    }
}

extension RemoteHTTPClient {
    struct CachedDownload: Sendable {
        let tag: String
        let responseURL: URL
        let data: Data
    }

    /// GETs `request` into a new file at `url`, resuming with `Range`/`If-Range` after a dropped connection.
    @discardableResult
    func download(_ request: RemoteHTTPRequest, on server: RemoteServer, notFound: RemoteLibraryError, to url: URL,
                  maxBytes: UInt64, progress: RemoteDownloadProgressHandler?,
                  bearerToken: String? = nil, cached: CachedDownload? = nil,
                  allowsRedirect: (URL) -> Bool = { _ in true }) async throws -> RemoteHTTPResponse {
        try await RemoteFileSink.write(to: url, maxBytes: maxBytes) { sink in
            try await stream(request, on: server, notFound: notFound, allowsRedirect: allowsRedirect,
                             into: sink, progress: progress, bearerToken: bearerToken, cached: cached)
        }
    }

    /// What a resume must match: the last full (200) response's final URL after redirects, its strong
    /// entity tag (nil: resuming is unsafe), and the first length stated for it (the 200's Content-Length,
    /// else the first accepted 206's Content-Range total).
    private struct ResumeAnchor {
        let url: URL
        let entityTag: String?
        let total: UInt64?
    }

    func stream(_ base: RemoteHTTPRequest, on server: RemoteServer, notFound: RemoteLibraryError,
                allowsRedirect: (URL) -> Bool, into sink: RemoteFileSink,
                progress: RemoteDownloadProgressHandler?, bearerToken: String? = nil,
                cached: CachedDownload?) async throws -> RemoteHTTPResponse {
        var retriesLeft = Self.maxResumeAttempts
        var isRetry = false
        let startedOnHTTP = base.url.scheme?.lowercased() == "http"
        var retryURL = base.url
        var anchor: ResumeAnchor?
        var fullResponse: RemoteHTTPResponse?

        /// Consumes one retry, or returns false when none are left. Without a strong entity tag a resume
        /// could splice two versions of the file, so the retry restarts from zero instead.
        func scheduleRetry() throws -> Bool {
            guard retriesLeft > 0 else { return false }
            retriesLeft -= 1
            isRetry = true
            if anchor?.entityTag == nil { try sink.reset() }
            return true
        }

        while true {
            try Task.checkCancellation()
            var request = base
            request.url = retryURL
            request[header: "range"] = nil
            request[header: "if-range"] = nil
            request[header: "if-none-match"] = isRetry ? nil : cached?.tag
            let resumeOffset = sink.written
            if resumeOffset > 0, let entityTag = anchor?.entityTag {
                request[header: "range"] = "bytes=\(resumeOffset)-"
                request[header: "if-range"] = entityTag
            }

            let streamed: RemoteHTTPStreamedResponse
            do {
                streamed = try await send(request, on: server, bearerToken: bearerToken) { target in
                    guard allowsRedirect(target) else { return false }
                    // After an HTTP upgrade, keep retries on HTTPS even if this hop fails before headers arrive.
                    if startedOnHTTP, target.scheme?.lowercased() == "https" { retryURL = target }
                    return true
                }
            } catch let error as RemoteLibraryError {
                guard case .connectionFailed = error, isRetry, try scheduleRetry() else { throw error }
                continue
            }
            let response = streamed.response
            /// The file length this body must bring the file to, when known.
            let end: UInt64?
            do {
                if response.statusCode == 304, !isRetry, let cached {
                    await streamed.cancelBody()
                    // A moved resource may have a coincidentally identical tag.
                    if response.url != cached.responseURL {
                        isRetry = true
                        continue
                    }
                    try sink.append(cached.data)
                    progress?(RemoteDownloadProgress(receivedBytes: sink.written, expectedBytes: sink.written))
                    return response
                }
                if resumeOffset > 0, response.statusCode == 206 {
                    // Accept only the exact remainder of the same entity from the same resource.
                    guard let resumed = anchor, let range = RemoteContentRange(response[header: "content-range"]),
                          range.first == resumeOffset, let complete = range.complete, range.last + 1 == complete,
                          resumed.total == nil || resumed.total == complete,
                          response.url == resumed.url, Self.strongETag(response) == resumed.entityTag
                    else {
                        await streamed.cancelBody()
                        try sink.reset()
                        guard try scheduleRetry() else { throw RemoteLibraryError.invalidResponse }
                        continue
                    }
                    // The first stated length binds every later range of this entity.
                    anchor = ResumeAnchor(url: resumed.url, entityTag: resumed.entityTag, total: complete)
                    end = complete
                } else {
                    try Self.check(response, accept: [200], notFound: notFound)
                    if resumeOffset > 0 { try sink.reset() }
                    end = try Self.contentLength(response)
                    fullResponse = response
                    anchor = ResumeAnchor(url: response.url, entityTag: Self.strongETag(response), total: end)
                }
                if let end, end > sink.maxBytes { throw RemoteLibraryError.byteLimitExceeded(limit: sink.maxBytes) }

                for try await chunk in streamed.body {
                    try Task.checkCancellation()
                    try Self.checkChunk(chunk)
                    if let end, UInt64(chunk.count) > end - sink.written { throw RemoteLibraryError.invalidResponse }
                    try sink.append(chunk)
                    progress?(RemoteDownloadProgress(receivedBytes: sink.written, expectedBytes: end))
                }
            } catch {
                await streamed.cancelBody()
                let normalized = Self.normalize(error)
                guard case RemoteLibraryError.connectionFailed = normalized, try scheduleRetry() else { throw normalized }
                continue
            }
            try Task.checkCancellation()
            if let end, sink.written < end {
                guard try scheduleRetry() else { throw RemoteLibraryError.connectionFailed(.interrupted) }
                continue
            }
            return fullResponse ?? response
        }
    }
}
