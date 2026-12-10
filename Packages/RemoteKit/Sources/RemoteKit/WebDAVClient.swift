#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import ReaderCore

// Keep the finalized archive's regular file at an immutable private path until upload completes.
@_spi(FullLibraryBackup) public protocol FinalizedWebDAVArchive: Sendable {
    var archiveFileURL: URL { get }
}

public struct WebDAVClient: RemoteHTTPDownloadLibrary {
    public static let backupFileName = "text-view-backup.json"
    // Older clients read and write only the canonical backup name.
    public static let archiveFileName = "text-view-backup.tvbackup"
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
        let listingSegments: [String]
        if RemoteOrigin(response.url) == RemoteOrigin(server.endpoint),
           let redirectedPath = URLComponents(url: response.url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
           let redirectedSegments = RemotePath.segments(percentEncodedPath: redirectedPath),
           RemotePath.hasPrefix(redirectedSegments, root) {
            listingSegments = redirectedSegments
        } else {
            listingSegments = segments
        }
        let (items, truncated) = try Self.parseMultistatus(data, directory: listingSegments, responseURL: response.url,
                                                           endpoint: server.endpoint, serverID: server.id)
        let listing = RemoteListing(title: listingSegments.count > root.count ? listingSegments.last : nil,
                                    items: items, isTruncated: truncated)
        let tag = RemoteHTTPClient.entityTag(response[header: "etag"])
        await cache.storeListing(tag.map { CachedListing(tag: $0, url: response.url, listing: listing) }, key: cacheKey)
        return listing
    }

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
                // If-Match needs a strong tag (RFC 9110 §13.1.1); weak tags leave cleanup relying on the unique staging name.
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

    public static func archiveFileName(isComplete: Bool) -> String {
        isComplete ? archiveFileName : incompleteArchiveFileName
    }

    public struct ArchiveSummary: Sendable, Equatable {
        public var isComplete: Bool
        public var exportedAt: Date

        public init(isComplete: Bool, exportedAt: Date) {
            self.isComplete = isComplete
            self.exportedAt = exportedAt
        }
    }

    public static func preferredArchive(_ candidates: [(name: String, summary: ArchiveSummary)]) -> String? {
        candidates.max { lhs, rhs in
            if lhs.summary.isComplete != rhs.summary.isComplete { return !lhs.summary.isComplete }
            return lhs.summary.exportedAt < rhs.summary.exportedAt
        }?.name
    }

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

    static func isInside(_ url: URL, root: [String], endpoint: URL) -> Bool {
        guard RemoteOrigin(url) == RemoteOrigin(endpoint),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let segments = RemotePath.segments(percentEncodedPath: path)
        else { return false }
        return RemotePath.hasPrefix(segments, root)
    }

    private func rootSegments(of server: RemoteServer) throws -> [String] {
        guard server.kind == .webDAV else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        guard let path = URLComponents(url: server.endpoint, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let segments = RemotePath.segments(percentEncodedPath: path) else {
            throw RemoteLibraryError.invalidItem(server.endpoint.remoteDiagnosticString)
        }
        return segments
    }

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

    static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <D:propfind xmlns:D="DAV:"><D:prop><D:displayname/><D:resourcetype/><D:getcontentlength/>\
    <D:getlastmodified/><D:getcontenttype/><D:getetag/></D:prop></D:propfind>
    """.utf8)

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

    private static func isSuccess(_ status: String?) -> Bool {
        guard let status else { return false }
        let parts = status.split(separator: " ")
        return parts.count >= 2 && parts[1] == "200"
    }

    // Some WebDAV servers send unescaped spaces or non-ASCII in hrefs; encode them before resolving.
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

struct HTTPDateParser {
    private let formatter: DateFormatter

    init() {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    }

    func date(from string: String) -> Date? { Self.canonicalIMFDate(string) ?? formatter.date(from: string) }

    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"].map { Array($0.utf8) }
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        .map { Array($0.utf8) }

    // ICU resolves the parsed day of month over the weekday token, so a valid but wrong weekday is ignored.
    static func canonicalIMFDate(_ string: String) -> Date? {
        let b = Array(string.utf8)
        guard b.count == 29, b[3] == 0x2C, b[4] == 0x20, b[7] == 0x20, b[11] == 0x20, b[16] == 0x20,
              b[19] == 0x3A, b[22] == 0x3A, b[25] == 0x20, b[26] == 0x47, b[27] == 0x4D, b[28] == 0x54,
              weekdays.contains(where: { $0.elementsEqual(b[0..<3]) }),
              let month = months.firstIndex(where: { $0.elementsEqual(b[8..<11]) }).map({ $0 + 1 }),
              let day = number(b[5..<7]), let year = number(b[12..<16]), let hour = number(b[17..<19]),
              let minute = number(b[20..<22]), let second = number(b[23..<25]),
              (1970...9999).contains(year), hour < 24, minute < 60, second < 60,
              (1...daysIn(month: month, year: year)).contains(day) else { return nil }
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        return Date(timeIntervalSince1970: TimeInterval(days * 86_400 + hour * 3_600 + minute * 60 + second))
    }

    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for digit in digits {
            guard (0x30...0x39).contains(digit) else { return nil }
            value = value * 10 + Int(digit - 0x30)
        }
        return value
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    // Range validators need exact IMF-fixdate (RFC 9110 §5.6.7); DateFormatter can normalize malformed fields.
    func strictDate(from string: String) -> Date? {
        guard string.utf8.count == 29, string.hasSuffix(" GMT"), let date = formatter.date(from: string),
              formatter.string(from: date) == string else { return nil }
        return date
    }
}
