#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import ReaderCore

/// Owns a finalized regular file in private storage. Its path and bytes must not change during upload.
@_spi(FullLibraryBackup) public protocol FinalizedWebDAVArchive: Sendable {
    var archiveFileURL: URL { get }
}

/// WebDAV directory listing (PROPFIND, Depth 1), file downloads, and the library backup file.
///
/// Item keys are canonical percent-encoded absolute paths on the server endpoint's origin
/// (see `RemotePath`); directory keys end with "/".
public struct WebDAVClient: RemoteHTTPDownloadLibrary {
    public static let backupFileName = "text-view-backup.json"
    /// The latest complete full backup. Older app versions read and write only this name.
    public static let archiveFileName = "text-view-backup.tvbackup"
    /// A full backup that lacks some book files; it never replaces the complete one.
    public static let incompleteArchiveFileName = "text-view-backup-incomplete.tvbackup"
    public static let maxBackupBytes = 32 * 1024 * 1024
    static let maxListingBytes = 32 * 1024 * 1024
    static let maxListingEntries = 20_000
    static let davNamespace = "DAV:"

    private let http: RemoteHTTPClient
    private let cache = Cache()
    private static let maxCachedFileBytes = 2 * 1024 * 1024

    private struct CachedListing: Sendable {
        let tag: String
        let url: URL
        let listing: RemoteListing
    }

    private struct CacheKey: Hashable, Sendable {
        let server: RemoteServer
        let resource: String
    }

    private actor Cache {
        var listings: [CacheKey: CachedListing] = [:]
        var files: [CacheKey: RemoteHTTPClient.CachedDownload] = [:]

        func listing(_ key: CacheKey) -> CachedListing? { listings[key] }
        func file(_ key: CacheKey) -> RemoteHTTPClient.CachedDownload? { files[key] }

        func storeListing(_ value: CachedListing?, key: CacheKey) {
            if listings.count >= 4, listings[key] == nil, let first = listings.keys.first { listings.removeValue(forKey: first) }
            listings[key] = value
        }

        func storeFile(_ value: RemoteHTTPClient.CachedDownload?, key: CacheKey) {
            if files.count >= 4, files[key] == nil, let first = files.keys.first { files.removeValue(forKey: first) }
            files[key] = value
        }
    }

    public init(transport: any RemoteHTTPTransport, credential: RemoteCredential?) {
        http = RemoteHTTPClient(transport: transport, credential: credential)
    }

    init(transport: any RemoteHTTPTransport, credential: RemoteCredential?, makeCNonce: @escaping @Sendable () -> String) {
        http = RemoteHTTPClient(transport: transport, credential: credential, makeCNonce: makeCNonce)
    }

    public func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing {
        let root = try rootSegments(of: server)
        var segments = root
        if let directory {
            try directory.requireServer(server)
            segments = try resolve(directory.key, root: root)
            guard directory.key.hasSuffix("/") || RemotePath.isSame(segments, root) else {
                throw RemoteLibraryError.invalidItem(directory.key)
            }
        }
        let key = RemotePath.key(segments, isDirectory: true)
        let cacheKey = CacheKey(server: server, resource: key)
        let cached = await cache.listing(cacheKey)
        var request = RemoteHTTPRequest(
            method: "PROPFIND", url: try url(for: key, on: server),
            headerFields: ["depth": "1", "content-type": "application/xml; charset=utf-8"], body: Self.propfindBody
        )
        request[header: "if-none-match"] = cached?.tag
        func fetch(_ request: RemoteHTTPRequest, conditional: Bool) async throws -> (RemoteHTTPResponse, Data) {
            try await http.fetch(
                request, on: server, accept: conditional ? [207, 304] : [207], notFound: .directoryNotFound(key),
                maxBytes: Self.maxListingBytes, oversize: .invalidResponse,
                allowsRedirect: { Self.isInside($0, root: root, endpoint: server.endpoint) }
            )
        }
        var response: RemoteHTTPResponse
        var data: Data
        do {
            (response, data) = try await fetch(request, conditional: cached != nil)
        } catch RemoteLibraryError.unexpectedStatus(412) where cached != nil {
            // RFC 9110 uses 412, not 304, for a failed If-None-Match on a non-GET/HEAD method.
            request[header: "if-none-match"] = nil
            (response, data) = try await fetch(request, conditional: false)
        }
        if response.statusCode == 304 {
            if let cached, response.url == cached.url { return cached.listing }
            request[header: "if-none-match"] = nil
            (response, data) = try await fetch(request, conditional: false)
        }
        let (items, truncated) = try Self.parseMultistatus(data, directory: segments, responseURL: response.url,
                                                           endpoint: server.endpoint, serverID: server.id)
        let listing = RemoteListing(title: segments.count > root.count ? segments.last : nil,
                                    items: items, isTruncated: truncated)
        // Only a validator on the whole PROPFIND representation protects the listing of children.
        let tag = RemoteHTTPClient.entityTag(response[header: "etag"])
        await cache.storeListing(tag.map { CachedListing(tag: $0, url: response.url, listing: listing) }, key: cacheKey)
        return listing
    }

    /// WebDAV has no search entry points (`RemoteListing.search` is always nil).
    public func search(_ query: String, using search: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteListing {
        _ = try rootSegments(of: server)
        try search.requireServer(server)
        throw RemoteLibraryError.searchUnavailable
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws {
        let root = try rootSegments(of: server)
        try item.requireServer(server)
        let request = try fileRequest(for: item, on: server)
        let cacheKey = CacheKey(server: server, resource: item.key)
        let cached = await cache.file(cacheKey)
        var updated: RemoteHTTPClient.CachedDownload?
        let response = try await RemoteFileSink.write(to: temporaryFileURL, maxBytes: maxBytes) { sink in
            let response = try await http.stream(
                request, on: server, notFound: .itemNotFound(item.key),
                allowsRedirect: { Self.isInside($0, root: root, endpoint: server.endpoint) },
                into: sink, progress: progress, cached: cached
            )
            if response.statusCode != 304, let tag = RemoteHTTPClient.entityTag(response[header: "etag"]),
               let bytes = try? sink.dataForCache(upTo: Self.maxCachedFileBytes) {
                updated = .init(tag: tag, responseURL: response.url, data: bytes)
            }
            return response
        }
        if response.statusCode != 304 { await cache.storeFile(updated, key: cacheKey) }
    }

    private func fileRequest(for item: RemoteItem.ID, on server: RemoteServer) throws -> RemoteHTTPRequest {
        let root = try rootSegments(of: server)
        try item.requireServer(server)
        let segments = try resolve(item.key, root: root)
        if item.key.hasSuffix("/") || RemotePath.isSame(segments, root) { throw RemoteLibraryError.itemIsDirectory(item.key) }
        return RemoteHTTPRequest(url: try url(for: item.key, on: server))
    }

    public func downloadRequest(for item: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteHTTPRequest {
        try await http.preparedRequest(fileRequest(for: item, on: server), on: server)
    }

    public func sendDownloadRequest(_ request: RemoteHTTPRequest, for item: RemoteItem.ID,
                                    on server: RemoteServer) async throws -> RemoteHTTPStreamedResponse {
        let root = try rootSegments(of: server)
        let scoped = try request.downloadVariant(of: fileRequest(for: item, on: server), item: item)
        return try await http.send(scoped, on: server,
                                   allowsRedirect: { Self.isInside($0, root: root, endpoint: server.endpoint) })
    }

    /// Writes the backup to `text-view-backup.json` in the endpoint directory, replacing any earlier one.
    /// Only same-origin 307/308 redirects inside the endpoint root are followed, so success always comes
    /// from the server that received the PUT and its body.
    public func uploadBackup(_ data: Data, on server: RemoteServer) async throws {
        let root = try rootSegments(of: server)
        guard data.count <= Self.maxBackupBytes else {
            throw RemoteLibraryError.byteLimitExceeded(limit: UInt64(Self.maxBackupBytes))
        }
        let key = RemotePath.key(root + [Self.backupFileName], isDirectory: false)
        let request = RemoteHTTPRequest(method: "PUT", url: try url(for: key, on: server),
                                        headerFields: ["content-type": "application/json"], body: data)
        let streamed = try await http.send(request, on: server,
                                           allowsRedirect: { Self.isInside($0, root: root, endpoint: server.endpoint) })
        await streamed.cancelBody()
        try RemoteHTTPClient.check(streamed.response, accept: [200, 201, 204],
                                   notFound: .directoryNotFound(RemotePath.key(root, isDirectory: true)))
    }

    /// Reads `text-view-backup.json` from the endpoint directory. A missing backup is
    /// `.itemNotFound("text-view-backup.json")`.
    public func downloadBackup(on server: RemoteServer, maxBytes: Int) async throws -> Data {
        let root = try rootSegments(of: server)
        let key = RemotePath.key(root + [Self.backupFileName], isDirectory: false)
        let limit = max(0, maxBytes)
        let (_, data) = try await http.fetch(
            RemoteHTTPRequest(url: try url(for: key, on: server)), on: server, accept: [200],
            notFound: .itemNotFound(Self.backupFileName), maxBytes: limit, oversize: .byteLimitExceeded(limit: UInt64(limit)),
            allowsRedirect: { Self.isInside($0, root: root, endpoint: server.endpoint) }
        )
        return data
    }

    /// Streams an archive to a hidden staging file in the endpoint directory, then publishes it with MOVE.
    /// Authentication retries replay a private snapshot of the source file.
    public func uploadArchive(
        from fileURL: URL, named fileName: String = WebDAVClient.archiveFileName,
        on server: RemoteServer, progress: RemoteUploadProgressHandler? = nil
    ) async throws {
        guard fileURL.isFileURL else { throw RemoteLibraryError.invalidTemporaryFileURL }
        try await uploadArchive(.external(fileURL), named: fileName, on: server, progress: progress)
    }

    @_spi(FullLibraryBackup) public func uploadFinalizedArchive(
        _ archive: any FinalizedWebDAVArchive, named fileName: String = WebDAVClient.archiveFileName,
        on server: RemoteServer, progress: RemoteUploadProgressHandler? = nil
    ) async throws {
        defer { withExtendedLifetime(archive) {} }
        try await uploadArchive(.finalized(archive), named: fileName, on: server, progress: progress)
    }

    private enum ArchiveSource {
        case external(URL)
        case finalized(any FinalizedWebDAVArchive)
    }

    private func uploadArchive(
        _ source: ArchiveSource, named fileName: String, on server: RemoteServer, progress: RemoteUploadProgressHandler?
    ) async throws {
        guard RemotePath.isSafeName(fileName) else { throw RemoteLibraryError.invalidTemporaryFileURL }
        let root = try rootSegments(of: server)
        let directoryKey = RemotePath.key(root, isDirectory: true)
        let finalKey = RemotePath.key(root + [fileName], isDirectory: false)
        let finalURL = try url(for: finalKey, on: server)
        let pendingKey = RemotePath.key(root + [".text-view-backup-\(UUID().uuidString).upload"], isDirectory: false)
        let pendingURL = try url(for: pendingKey, on: server)
        func put(_ file: URL) async throws -> RemoteHTTPResponse {
            let request = RemoteHTTPRequest(
                method: "PUT", url: pendingURL, headerFields: ["content-type": "application/zip", "if-none-match": "*"],
                bodyFileURL: file
            )
            let streamed = try await http.send(request, on: server, uploadProgress: progress, allowsRedirect: { _ in false })
            await streamed.cancelBody()
            try RemoteHTTPClient.check(streamed.response, accept: [200, 201, 204], notFound: .directoryNotFound(directoryKey))
            return streamed.response
        }

        let putResponse: RemoteHTTPResponse
        switch source {
        case let .finalized(archive):
            putResponse = try await put(archive.archiveFileURL)
        case let .external(fileURL):
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            guard mkdir(directory.path, 0o700) == 0 else { throw RemoteLibraryError.invalidTemporaryFileURL }
            defer { _ = rmdir(directory.path) }
            let snapshot = directory.appendingPathComponent("archive")
            try await Self.copyArchive(from: fileURL, to: snapshot)
            defer { _ = unlink(snapshot.path) }
            putResponse = try await put(snapshot)
        }
        try Task.checkCancellation()
        do {
            let moveRequest = RemoteHTTPRequest(
                method: "MOVE", url: pendingURL,
                headerFields: ["destination": finalURL.absoluteString, "overwrite": "T"]
            )
            let moveStreamed = try await http.send(moveRequest, on: server, allowsRedirect: { _ in false })
            await moveStreamed.cancelBody()
            try RemoteHTTPClient.check(
                moveStreamed.response, accept: [200, 201, 204], notFound: .directoryNotFound(directoryKey)
            )
        } catch let error as RemoteLibraryError {
            // A lost MOVE response leaves the staging URL's ownership uncertain.
            if case .connectionFailed = error { throw error }
            if RemoteHTTPClient.entityTag(putResponse[header: "etag"]) != nil {
                // If-Match compares strongly (RFC 9110 §13.1.1), so a weak tag never matches; the staging name is this upload's own.
                try? await removeStagedUpload(at: pendingURL, on: server, matching: RemoteHTTPClient.strongETag(putResponse))
            }
            throw error
        }
    }

    private static func copyArchive(from source: URL, to snapshot: URL) async throws {
        guard !source.path.utf8.contains(0) else { throw RemoteLibraryError.invalidTemporaryFileURL }
        // O_NONBLOCK lets fstat reject a FIFO without waiting for a writer.
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteLibraryError.invalidTemporaryFileURL }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var file = stat()
        guard fstat(fd, &file) == 0, (file.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), file.st_size >= 0 else {
            throw RemoteLibraryError.invalidTemporaryFileURL
        }
        let size = UInt64(file.st_size)
        try await RemoteFileSink.write(to: snapshot, maxBytes: size, mode: 0o400) { sink in
            while sink.written < size {
                try Task.checkCancellation()
                let count = Int(min(size - sink.written, 256 * 1024))
                guard let bytes = try input.read(upToCount: count), !bytes.isEmpty else {
                    throw RemoteLibraryError.invalidTemporaryFileURL
                }
                try sink.append(bytes)
            }
        }
    }

    private func removeStagedUpload(at stagedURL: URL, on server: RemoteServer, matching tag: String?) async throws {
        let deleteRequest = RemoteHTTPRequest(
            method: "DELETE", url: stagedURL, headerFields: tag.map { ["if-match": $0] } ?? [:]
        )
        func remove() async throws {
            let streamed = try await http.send(deleteRequest, on: server, allowsRedirect: { _ in false })
            await streamed.cancelBody()
            try RemoteHTTPClient.check(streamed.response, accept: [200, 202, 204, 404, 410], notFound: .invalidResponse)
        }
        do {
            try await remove()
        } catch RemoteLibraryError.connectionFailed, RemoteLibraryError.serverError {
            try await remove()
        }
    }

    /// Where a full backup is published: one missing any book file goes beside the latest complete
    /// backup instead of over it.
    public static func archiveFileName(isComplete: Bool) -> String {
        isComplete ? archiveFileName : incompleteArchiveFileName
    }

    /// What a downloaded archive's manifest says, as far as choosing between generations goes.
    public struct ArchiveSummary: Sendable, Equatable {
        public var isComplete: Bool
        public var exportedAt: Date

        public init(isComplete: Bool, exportedAt: Date) {
            self.isComplete = isComplete
            self.exportedAt = exportedAt
        }
    }

    /// The archive to restore: a complete one first (the newest if both are), else the newer partial.
    /// Nil only when there is none. Older versions published incomplete archives under the canonical
    /// name, so the canonical file alone does not prove completeness.
    public static func preferredArchive(_ candidates: [(name: String, summary: ArchiveSummary)]) -> String? {
        candidates.max { lhs, rhs in
            if lhs.summary.isComplete != rhs.summary.isComplete { return !lhs.summary.isComplete }
            return lhs.summary.exportedAt < rhs.summary.exportedAt
        }?.name
    }

    /// Downloads the archive to restore and returns its name and file. The canonical backup comes
    /// first (single-file backups from older versions included). Only when it is missing or its
    /// manifest (`inspect`) says it is incomplete is the incomplete generation fetched as well,
    /// into `alternateFileURL`, and the two compared with `preferredArchive`. If the alternate
    /// cannot be downloaded or inspected while a valid canonical archive is already in hand, that
    /// archive is kept and `alternateUnchecked` is set so the caller can warn; cancellation and any
    /// failure without a usable archive still throw.
    public func downloadLatestArchive(
        on server: RemoteServer, to temporaryFileURL: URL, alternateFileURL: URL, maxBytes: UInt64,
        progress: RemoteDownloadProgressHandler? = nil,
        inspect: (URL) async throws -> ArchiveSummary
    ) async throws -> (name: String, fileURL: URL, alternateUnchecked: Bool) {
        var found: [(name: String, summary: ArchiveSummary, url: URL)] = []
        var alternateUnchecked = false
        for (name, url) in [(Self.archiveFileName, temporaryFileURL), (Self.incompleteArchiveFileName, alternateFileURL)] {
            do {
                try await downloadArchive(named: name, on: server, to: url, maxBytes: maxBytes, progress: progress)
                let summary = try await inspect(url)
                found.append((name, summary, url))
                if summary.isComplete { break }
            } catch RemoteLibraryError.itemNotFound {
                continue
            } catch {
                if error is CancellationError || Task.isCancelled || found.isEmpty { throw error }
                alternateUnchecked = true
            }
        }
        guard let name = Self.preferredArchive(found.map { ($0.name, $0.summary) }),
              let chosen = found.first(where: { $0.name == name }) else {
            throw RemoteLibraryError.itemNotFound(Self.archiveFileName)
        }
        return (name, chosen.url, alternateUnchecked)
    }

    /// Streams `text-view-backup.tvbackup` from the endpoint directory to a new caller-owned temporary file.
    public func downloadArchive(
        named fileName: String = WebDAVClient.archiveFileName, on server: RemoteServer,
        to temporaryFileURL: URL, maxBytes: UInt64, progress: RemoteDownloadProgressHandler? = nil
    ) async throws {
        guard RemotePath.isSafeName(fileName) else { throw RemoteLibraryError.invalidTemporaryFileURL }
        let root = try rootSegments(of: server)
        let key = RemotePath.key(root + [fileName], isDirectory: false)
        let request = RemoteHTTPRequest(url: try url(for: key, on: server))
        try await http.download(
            request, on: server, notFound: .itemNotFound(fileName), to: temporaryFileURL,
            maxBytes: maxBytes, progress: progress,
            allowsRedirect: { Self.isInside($0, root: root, endpoint: server.endpoint) }
        )
    }

    /// Whether a redirect target stays on the endpoint's origin and inside its root folder.
    static func isInside(_ url: URL, root: [String], endpoint: URL) -> Bool {
        guard RemoteOrigin(url) == RemoteOrigin(endpoint),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let segments = RemotePath.segments(percentEncodedPath: path)
        else { return false }
        return RemotePath.hasPrefix(segments, root)
    }

    // MARK: Keys

    private func rootSegments(of server: RemoteServer) throws -> [String] {
        guard server.kind == .webDAV else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        guard let path = URLComponents(url: server.endpoint, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let segments = RemotePath.segments(percentEncodedPath: path) else {
            throw RemoteLibraryError.invalidItem(server.endpoint.remoteDiagnosticString)
        }
        return segments
    }

    /// Decoded segments of a canonical key inside the endpoint root.
    private func resolve(_ key: String, root: [String]) throws -> [String] {
        guard key.hasPrefix("/"), let segments = RemotePath.segments(percentEncodedPath: key),
              RemotePath.key(segments, isDirectory: key.hasSuffix("/")) == key, RemotePath.hasPrefix(segments, root)
        else { throw RemoteLibraryError.invalidItem(key.remoteDiagnosticKey) }
        return segments
    }

    private func url(for key: String, on server: RemoteServer) throws -> URL {
        guard var components = URLComponents(url: server.endpoint, resolvingAgainstBaseURL: false) else {
            throw RemoteLibraryError.invalidItem(key)
        }
        components.percentEncodedPath = key
        guard let url = components.url else { throw RemoteLibraryError.invalidItem(key) }
        return url
    }

    // MARK: PROPFIND

    static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <D:propfind xmlns:D="DAV:"><D:prop><D:displayname/><D:resourcetype/><D:getcontentlength/>\
    <D:getlastmodified/><D:getcontenttype/><D:getetag/></D:prop></D:propfind>
    """.utf8)

    /// Direct children of `directory` from a 207 multistatus body. Entries on another origin, outside the
    /// directory, with undecodable or unsafe names, dot-files, and the directory itself are skipped.
    static func parseMultistatus(_ data: Data, directory: [String], responseURL: URL, endpoint: URL,
                                 serverID: UUID) throws -> ([RemoteItem], Bool) {
        let limits = SafeXML.Limits(maxBytes: maxListingBytes, maxElements: 600_000, maxDepth: 32)
        let document = try SafeXML.parse(data, limits: limits)
        guard document.name == "multistatus", document.namespace == davNamespace else {
            throw RemoteLibraryError.invalidResponse
        }
        let responses = document.children("response", namespace: davNamespace)
        let origin = RemoteOrigin(endpoint)
        let dates = HTTPDateParser()
        var seen = Set<String>()
        var items: [RemoteItem] = []
        for response in responses {
            guard let href = response.child("href", namespace: davNamespace)?.trimmedText, !href.isEmpty,
                  let url = resolveHref(href, relativeTo: responseURL), RemoteOrigin(url) == origin,
                  let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
                  let segments = RemotePath.segments(percentEncodedPath: path),
                  segments.count == directory.count + 1, RemotePath.hasPrefix(segments, directory),
                  let name = segments.last, !name.hasPrefix(".")
            else { continue }
            let properties = response.children("propstat", namespace: davNamespace)
                .filter { isSuccess($0.child("status", namespace: davNamespace)?.trimmedText) }
                .compactMap { $0.child("prop", namespace: davNamespace) }
            guard !properties.isEmpty else { continue }
            func property(_ name: String) -> SafeXMLElement? {
                properties.lazy.compactMap { $0.child(name, namespace: davNamespace) }.first
            }
            let isDirectory = property("resourcetype")?.child("collection", namespace: davNamespace) != nil
            let key = RemotePath.key(segments, isDirectory: isDirectory)
            guard seen.insert(key).inserted else { continue }
            items.append(RemoteItem(
                id: .init(serverID: serverID, key: key), name: name, isDirectory: isDirectory,
                byteCount: isDirectory ? nil : property("getcontentlength").flatMap { RemoteHTTPClient.decimal($0.trimmedText) },
                modifiedAt: property("getlastmodified").flatMap { dates.date(from: $0.trimmedText) },
                fileExtension: isDirectory ? nil : RemotePath.fileExtension(of: name),
                etag: RemoteHTTPClient.entityTag(property("getetag")?.trimmedText)
            ))
        }
        return (Array(RemotePath.sorted(items).prefix(maxListingEntries)), items.count > maxListingEntries)
    }

    /// `HTTP/1.1 200 OK`.
    private static func isSuccess(_ status: String?) -> Bool {
        guard let status else { return false }
        let parts = status.split(separator: " ")
        return parts.count >= 2 && parts[1] == "200"
    }

    /// Resolves an href against the response URL. Raw non-ASCII bytes and spaces some servers send
    /// unescaped are percent-encoded first so they parse.
    static func resolveHref(_ href: String, relativeTo base: URL) -> URL? {
        let hex = Array("0123456789ABCDEF".utf8)
        var escaped: [UInt8] = []
        for byte in href.utf8 {
            if byte > 0x7E || byte <= 0x20 {
                escaped += [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]]
            } else {
                escaped.append(byte)
            }
        }
        return URL(string: String(decoding: escaped, as: UTF8.self), relativeTo: base)?.absoluteURL
    }
}

/// RFC 9110 §5.6.7 IMF-fixdate (`getlastmodified`). One formatter per listing; `DateFormatter` is not Sendable.
struct HTTPDateParser {
    private let formatter: DateFormatter

    init() {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    }

    func date(from string: String) -> Date? { formatter.date(from: string) }

    /// A range validator needs a valid IMF-fixdate. DateFormatter can normalize malformed fields.
    func strictDate(from string: String) -> Date? {
        guard string.utf8.count == 29, string.hasSuffix(" GMT"), let date = formatter.date(from: string),
              formatter.string(from: date) == string else { return nil }
        return date
    }
}
