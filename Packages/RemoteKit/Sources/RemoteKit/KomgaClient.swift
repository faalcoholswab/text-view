import Foundation
import ReaderCore

/// Komga REST v1. Directory IDs identify libraries or series, and file IDs identify books.
public struct KomgaClient: RemoteHTTPDownloadLibrary {
    public struct ReadProgress: Codable, Sendable, Hashable {
        /// Komga page numbers are one-based; omit the page when marking a book completed.
        public var page: Int?
        public var completed: Bool?

        public init(page: Int? = nil, completed: Bool? = nil) {
            self.page = page
            self.completed = completed
        }
    }

    private let api: RemoteCatalogHTTP

    public init(transport: any RemoteHTTPTransport, credential: RemoteCredential?) {
        api = RemoteCatalogHTTP(http: .init(transport: transport, credential: credential), kind: .komga)
    }

    public func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing {
        guard let directory else {
            let endpoint = try api.url(["v1", "libraries"], on: server)
            let (_, data) = try await api.fetch(.init(url: endpoint), on: server, notFound: .directoryNotFound("/"))
            let libraries = try RemoteCatalogHTTP.decode(data, as: [Library].self)
            let items = libraries.filter { Self.validID($0.id) }.map {
                self.item("library/\($0.id)", name: $0.name, directory: true, on: server)
            }
            return .init(items: RemotePath.sorted(items))
        }
        try directory.requireServer(server)
        let diagnosticKey = directory.key.remoteDiagnosticKey
        let key = directory.key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard key.count == 2 || key.count == 3, Self.validID(key[1]),
              let page = key.count == 3 ? Self.pageNumber(key[2]) : 0 else {
            throw RemoteLibraryError.invalidItem(diagnosticKey)
        }
        var query = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "size", value: "100")]
        let missing = RemoteLibraryError.directoryNotFound(diagnosticKey)
        switch key[0] {
        case "library":
            query.append(.init(name: "library_id", value: key[1]))
            query.append(.init(name: "sort", value: "metadata.titleSort,asc"))
            let endpoint = try api.url(["v1", "series"], on: server, query: query)
            let (_, data) = try await api.fetch(.init(url: endpoint), on: server, notFound: missing)
            let result = try RemoteCatalogHTTP.decode(data, as: Page<Series>.self)
            let items = try result.content.filter { Self.validID($0.id) && $0.deleted != true }.map { series in
                let cover = try self.api.url(["v1", "series", series.id, "thumbnail"], on: server)
                return self.item("series/\(series.id)", name: series.metadata?.title ?? series.name,
                                 directory: true, thumbnail: cover, on: server)
            }
            return .init(items: items, nextPage: nextPage(result, scope: "library", id: key[1], page: page, on: server))
        case "series":
            query.append(.init(name: "sort", value: "metadata.numberSort,asc"))
            let endpoint = try api.url(["v1", "series", key[1], "books"], on: server, query: query)
            let (_, data) = try await api.fetch(.init(url: endpoint), on: server, notFound: missing)
            let result = try RemoteCatalogHTTP.decode(data, as: Page<Book>.self)
            let items = try result.content.filter { Self.validID($0.id) && $0.deleted != true }.map { book in
                let cover = try self.api.url(["v1", "books", book.id, "thumbnail"], on: server)
                let ext = book.fileExtension
                let name = RemoteCatalogHTTP.fileName(book.metadata?.title ?? book.name, fallback: book.id, ext: ext)
                return self.item("book/\(book.id)", name: name, directory: false, extension: ext,
                                 bytes: book.sizeBytes, thumbnail: cover, on: server)
            }
            return .init(items: items, nextPage: nextPage(result, scope: "series", id: key[1], page: page, on: server))
        default:
            throw RemoteLibraryError.invalidItem(diagnosticKey)
        }
    }

    /// Pulls the current user's progress from the book DTO; nil means no progress was recorded.
    public func readProgress(for item: RemoteItem.ID, on server: RemoteServer) async throws -> ReadProgress? {
        try await fetchBook(item, on: server).readProgress?.payload
    }

    public func readProgressState(for item: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteProgressState {
        let book = try await fetchBook(item, on: server)
        let position = book.readProgress.map { progress in
            let date = RemoteProgressDate.parse(progress.lastModified)
            return RemoteProgressState.Position(pageIndex: progress.page.flatMap { $0 > 0 ? $0 - 1 : nil },
                                                completed: progress.completed == true, updatedAt: date,
                                                serverVersion: date == nil ? nil : progress.lastModified)
        }
        // BookLifecycle.kt separates page updates (DiViNa-compatible EPUB only) from
        // markReadProgressCompleted, which accepts any EPUB.
        let isEPUB = book.media?.mediaType?.lowercased() == "application/epub+zip" || book.fileExtension == "epub"
        return .init(pageCount: book.media?.pagesCount, position: position,
                     supportsPageUpdates: !isEPUB || book.media?.epubDivinaCompatible == true)
    }

    private func fetchBook(_ item: RemoteItem.ID, on server: RemoteServer) async throws -> Book {
        let url = try bookURL(item, on: server, suffix: [])
        let (_, data) = try await api.fetch(.init(url: url, headerFields: ["cache-control": "no-cache"]),
                                            on: server, notFound: .itemNotFound(item.key))
        return try RemoteCatalogHTTP.decode(data, as: Book.self)
    }

    public func updateReadProgress(_ progress: ReadProgress, for item: RemoteItem.ID, on server: RemoteServer) async throws {
        let url = try bookURL(item, on: server, suffix: ["read-progress"])
        guard progress.page.map({ $0 > 0 }) ?? (progress.completed == true) else {
            throw RemoteLibraryError.invalidItem(item.key)
        }
        let request = RemoteHTTPRequest(method: "PATCH", url: url, headerFields: ["content-type": "application/json"],
                                        body: try JSONEncoder().encode(progress))
        _ = try await api.fetch(request, on: server, notFound: .itemNotFound(item.key), maxBytes: 4096, accept: [204])
    }

    public func clearReadProgress(for item: RemoteItem.ID, on server: RemoteServer) async throws {
        let url = try bookURL(item, on: server, suffix: ["read-progress"])
        _ = try await api.fetch(.init(method: "DELETE", url: url), on: server,
                                notFound: .itemNotFound(item.key), maxBytes: 4096, accept: [204])
    }

    public func thumbnail(for item: RemoteItem, on server: RemoteServer, maxBytes: Int) async throws -> Data {
        try item.id.requireServer(server)
        let key = item.id.key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard key.count == 2, Self.validID(key[1]), ["book", "series"].contains(key[0]) else {
            throw RemoteLibraryError.invalidItem(item.id.key.remoteDiagnosticKey)
        }
        let url = try api.url(["v1", key[0] == "book" ? "books" : "series", key[1], "thumbnail"], on: server)
        let (_, data) = try await api.fetch(.init(url: url), on: server, notFound: .itemNotFound(item.id.key),
                                            maxBytes: max(0, maxBytes))
        return data
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws {
        let request = try fileRequest(for: item, on: server)
        try await api.http.download(request, on: server, notFound: .itemNotFound(item.key), to: temporaryFileURL,
                                    maxBytes: maxBytes, progress: progress,
                                    allowsRedirect: { self.api.allows($0, on: server) })
    }

    private func fileRequest(for item: RemoteItem.ID, on server: RemoteServer) throws -> RemoteHTTPRequest {
        .init(url: try bookURL(item, on: server, suffix: ["file"]))
    }

    public func downloadRequest(for item: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteHTTPRequest {
        try await api.http.preparedRequest(fileRequest(for: item, on: server), on: server, preemptiveBasic: true)
    }

    public func sendDownloadRequest(_ request: RemoteHTTPRequest, for item: RemoteItem.ID,
                                    on server: RemoteServer) async throws -> RemoteHTTPStreamedResponse {
        let scoped = try request.downloadVariant(of: fileRequest(for: item, on: server), item: item)
        return try await api.http.send(scoped, on: server, allowsRedirect: { self.api.allows($0, on: server) })
    }

    private func bookURL(_ item: RemoteItem.ID, on server: RemoteServer, suffix: [String]) throws -> URL {
        try item.requireServer(server)
        let parts = item.key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts[0] == "book", Self.validID(parts[1]) else {
            if ["series", "library"].contains(parts.first ?? "") {
                throw RemoteLibraryError.itemIsDirectory(item.key.remoteDiagnosticKey)
            }
            throw RemoteLibraryError.invalidItem(item.key.remoteDiagnosticKey)
        }
        return try api.url(["v1", "books", parts[1]] + suffix, on: server)
    }

    private func item(_ key: String, name: String, directory: Bool, extension ext: String? = nil,
                      bytes: UInt64? = nil, thumbnail: URL? = nil, on server: RemoteServer) -> RemoteItem {
        .init(id: .init(serverID: server.id, key: key), name: name, isDirectory: directory, byteCount: bytes,
              fileExtension: ext, thumbnailURL: thumbnail)
    }

    private static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func pageNumber(_ value: String) -> Int? {
        guard let page = RemoteHTTPClient.decimal(value), page <= UInt64(Int32.max) else { return nil }
        return Int(page)
    }

    private func nextPage<T>(_ result: Page<T>, scope: String, id: String, page: Int, on server: RemoteServer)
        -> RemoteItem.ID? {
        guard page < Int(Int32.max), result.last != true, page + 1 < (result.totalPages ?? page + 1) else { return nil }
        return .init(serverID: server.id, key: "\(scope)/\(id)/\(page + 1)")
    }

    private struct Library: Decodable { let id: String; let name: String }
    private struct Metadata: Decodable { let title: String? }
    private struct Series: Decodable { let id: String; let name: String; let metadata: Metadata?; let deleted: Bool? }
    private struct Page<T: Decodable>: Decodable {
        let content: [T]
        let totalPages: Int?
        let last: Bool?
    }
    private struct Book: Decodable {
        struct Media: Decodable {
            let mediaType: String?
            let pagesCount: Int?
            let epubDivinaCompatible: Bool?
        }
        struct Progress: Decodable {
            let page: Int?
            let completed: Bool?
            let lastModified: String?
            var payload: ReadProgress { .init(page: page, completed: completed) }
        }
        let id: String
        let name: String
        let url: String?
        let sizeBytes: UInt64?
        let metadata: Metadata?
        let media: Media?
        let readProgress: Progress?
        let deleted: Bool?

        var fileExtension: String? {
            if let url, let ext = RemotePath.fileExtension(of: URL(string: url)?.lastPathComponent ?? url),
               BookFormat(fileExtension: ext) != nil { return ext }
            switch media?.mediaType?.lowercased() {
            case "application/epub+zip": return "epub"
            case "application/pdf": return "pdf"
            case "application/zip", "application/x-cbz", "application/vnd.comicbook+zip": return "cbz"
            case "application/x-rar-compressed", "application/vnd.rar", "application/x-cbr",
                 "application/vnd.comicbook-rar": return "cbr"
            default: return RemotePath.fileExtension(of: name)
            }
        }
    }
}
