import Foundation
import ReaderCore

/// Kavita's native API: library → series → volume → chapter.
public struct KavitaClient: RemoteHTTPDownloadLibrary {
    public struct ReadProgress: Codable, Hashable, Sendable {
        public var libraryId: Int
        public var seriesId: Int
        public var volumeId: Int
        public var chapterId: Int
        /// Kavita's native page value (0-based; page count signifies completion).
        public var pageNum: Int
        public var bookScrollId: String?

        public init(libraryID: Int, seriesID: Int, volumeID: Int, chapterID: Int, page: Int,
                    bookScrollID: String? = nil) {
            libraryId = libraryID
            seriesId = seriesID
            volumeId = volumeID
            chapterId = chapterID
            pageNum = page
            bookScrollId = bookScrollID
        }
    }

    public struct ProgressContext: Codable, Equatable, Sendable {
        public let libraryId: Int
        public let seriesId: Int
        public let volumeId: Int
        public let pages: Int?
    }

    private let api: RemoteCatalogHTTP
    private let credential: RemoteCredential?
    private let binding: RemoteEndpointBinding
    private let tokens = Tokens()
    private static let pageSize = 100

    @available(*, deprecated, message: "Pass the credential's server to init(for:transport:credential:).")
    public init(transport: any RemoteHTTPTransport, credential: RemoteCredential?) {
        self.init(for: nil, transport: transport, credential: credential)
    }

    public init(for server: RemoteServer?, transport: any RemoteHTTPTransport, credential: RemoteCredential?) {
        api = RemoteCatalogHTTP(http: .init(transport: transport, credential: nil), kind: .kavita)
        self.credential = credential
        binding = RemoteEndpointBinding(server)
    }

    public func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing {
        guard let directory else {
            let url = try api.url(["Library", "libraries"], on: server)
            let (_, data) = try await fetch(.init(url: url), on: server, missing: .directoryNotFound("/"))
            let libraries = try RemoteCatalogHTTP.decode(data, as: [Named].self)
            return .init(items: RemotePath.sorted(libraries.filter { $0.id > 0 }.map {
                self.item("library/\($0.id)", name: $0.name ?? "Library \($0.id)", directory: true, on: server)
            }))
        }
        try directory.requireServer(server)
        let diagnosticKey = directory.key.remoteDiagnosticKey
        let key = directory.key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard key.count >= 2, let id = Self.positiveID(key[1]) else { throw RemoteLibraryError.invalidItem(diagnosticKey) }
        let missing = RemoteLibraryError.directoryNotFound(diagnosticKey)
        switch (key[0], key.count) {
        case ("library", 2):
            return try await series(libraryID: id, page: 1, on: server, missing: missing)
        case ("library", 3):
            guard let page = Self.positiveID(key[2]) else { throw RemoteLibraryError.invalidItem(diagnosticKey) }
            return try await series(libraryID: id, page: page, on: server, missing: missing)
        case ("series", 2):
            let volumes = try await volumes(seriesID: id, on: server, missing: missing)
            let items = try volumes.filter { $0.id > 0 }.map { volume in
                let cover = try self.imageURL("volume", id: volume.id, on: server)
                return self.item("volume/\(id)/\(volume.id)", name: volume.title, directory: true,
                                 thumbnail: cover, on: server)
            }
            return .init(items: items)
        case ("volume", 3):
            guard let volumeID = Self.positiveID(key[2]) else { throw RemoteLibraryError.invalidItem(diagnosticKey) }
            let volumes = try await volumes(seriesID: id, on: server, missing: missing)
            guard let volume = volumes.first(where: { $0.id == volumeID }) else { throw missing }
            let chapters = try (volume.chapters ?? []).filter { $0.id > 0 }.map { chapter in
                let cover = try self.imageURL("chapter", id: chapter.id, on: server)
                let ext = chapter.fileExtension
                let name = RemoteCatalogHTTP.fileName(chapter.label, fallback: "Chapter \(chapter.id)", ext: ext)
                return self.item("chapter/\(chapter.id)", name: name, directory: false, extension: ext,
                                 bytes: chapter.byteCount, thumbnail: cover, on: server)
            }
            return .init(title: volume.title, items: chapters)
        default:
            throw RemoteLibraryError.invalidItem(diagnosticKey)
        }
    }

    private func series(libraryID: Int, page: Int, on server: RemoteServer,
                        missing: RemoteLibraryError) async throws -> RemoteListing {
        let url = try api.url(["Series", "v2"], on: server, query: [
            .init(name: "PageNumber", value: String(page)), .init(name: "PageSize", value: String(Self.pageSize)),
        ])
        let body = try JSONEncoder().encode(SeriesFilter(statements: [.init(value: String(libraryID))]))
        let request = RemoteHTTPRequest(method: "POST", url: url, headerFields: ["content-type": "application/json"], body: body)
        let (response, data) = try await fetch(request, on: server, missing: missing)
        let series = try RemoteCatalogHTTP.decode(data, as: [Series].self)
        let items = try series.filter { $0.id > 0 && ($0.libraryId == nil || $0.libraryId == libraryID) }.map { entry in
            let cover = try self.imageURL("series", id: entry.id, on: server)
            return self.item("series/\(entry.id)", name: entry.name ?? "Series \(entry.id)", directory: true,
                             thumbnail: cover, on: server)
        }
        let totalPages = response[header: "pagination"].flatMap {
            try? JSONDecoder().decode(Pagination.self, from: Data($0.utf8)).totalPages
        }
        let hasMore = totalPages.map { page < $0 } ?? (series.count == Self.pageSize)
        let next: RemoteItem.ID? = hasMore && page < Int(Int32.max)
            ? .init(serverID: server.id, key: "library/\(libraryID)/\(page + 1)") : nil
        return .init(items: items, nextPage: next)
    }

    private func volumes(seriesID: Int, on server: RemoteServer, missing: RemoteLibraryError) async throws -> [Volume] {
        let url = try api.url(["Series", "volumes"], on: server, query: [.init(name: "seriesId", value: String(seriesID))])
        let (_, data) = try await fetch(.init(url: url), on: server, missing: missing)
        return try RemoteCatalogHTTP.decode(data, as: [Volume].self)
    }

    public func readProgress(for item: RemoteItem.ID, on server: RemoteServer) async throws -> ReadProgress? {
        try await fetchProgress(item, on: server)?.progress
    }

    public func readProgressState(for item: RemoteItem.ID, on server: RemoteServer,
                                  context: ProgressContext) async throws -> RemoteProgressState {
        let result = try await fetchProgress(item, on: server)
        let position = result.map { reply in
            let page = reply.progress.pageNum
            let completed = context.pages.map { $0 > 0 && page >= $0 } ?? false
            let index = completed ? context.pages.map { $0 - 1 } : (page >= 0 ? page : nil)
            let date = RemoteProgressDate.parse(reply.lastModifiedUtc)
            return RemoteProgressState.Position(pageIndex: index, completed: completed, updatedAt: date,
                                                serverVersion: date == nil ? nil : reply.lastModifiedUtc)
        }
        return .init(pageCount: context.pages, position: position)
    }

    private func fetchProgress(_ item: RemoteItem.ID, on server: RemoteServer) async throws -> ProgressReply? {
        let chapter = try chapterID(item, on: server)
        let url = try api.url(["Reader", "get-progress"], on: server, query: [.init(name: "chapterId", value: String(chapter))])
        let (_, data) = try await fetch(.init(url: url, headerFields: ["cache-control": "no-cache"]),
                                        on: server, missing: .itemNotFound(item.key))
        let result = try RemoteCatalogHTTP.decode(data, as: ProgressReply.self)
        guard result.progress.chapterId == chapter else { throw RemoteLibraryError.invalidResponse }
        return result.progress.volumeId == 0 ? nil : result
    }

    public func updateReadProgress(_ progress: ReadProgress, for item: RemoteItem.ID, on server: RemoteServer) async throws {
        let chapter = try chapterID(item, on: server)
        guard progress.chapterId == chapter, progress.volumeId > 0, progress.libraryId > 0,
              progress.seriesId > 0, progress.pageNum >= 0 else { throw RemoteLibraryError.invalidItem(item.key) }
        let url = try api.url(["Reader", "progress"], on: server)
        let request = RemoteHTTPRequest(method: "POST", url: url, headerFields: ["content-type": "application/json"],
                                        body: try JSONEncoder().encode(progress))
        _ = try await fetch(request, on: server, missing: .itemNotFound(item.key), maxBytes: 4096, accept: [200, 204])
    }

    /// Saves progress for a chapter even when the user hasn't read it before. The reader endpoint
    /// supplies the library/series/volume context required by Kavita's progress write.
    public func updateReadProgress(page: Int, bookScrollID: String? = nil, for item: RemoteItem.ID,
                                   on server: RemoteServer) async throws {
        guard page >= 0 else { throw RemoteLibraryError.invalidItem(item.key.remoteDiagnosticKey) }
        let context = try await progressContext(for: item, on: server)
        try await updateReadProgress(page: page, bookScrollID: bookScrollID, for: item, on: server, context: context)
    }

    public func progressContext(for item: RemoteItem.ID, on server: RemoteServer) async throws -> ProgressContext {
        let chapter = try chapterID(item, on: server)
        let url = try api.url(["Reader", "chapter-info"], on: server, query: [
            .init(name: "chapterId", value: String(chapter)), .init(name: "extractPdf", value: "false"),
            .init(name: "includeDimensions", value: "false"),
        ])
        let (_, data) = try await fetch(.init(url: url), on: server, missing: .itemNotFound(item.key))
        return try RemoteCatalogHTTP.decode(data, as: ProgressContext.self)
    }

    public func updateReadProgress(page: Int, bookScrollID: String? = nil, for item: RemoteItem.ID,
                                   on server: RemoteServer, context: ProgressContext) async throws {
        let chapter = try chapterID(item, on: server)
        try await updateReadProgress(.init(libraryID: context.libraryId, seriesID: context.seriesId,
                                           volumeID: context.volumeId, chapterID: chapter, page: page,
                                           bookScrollID: bookScrollID), for: item, on: server)
    }

    public func thumbnail(for item: RemoteItem, on server: RemoteServer, maxBytes: Int) async throws -> Data {
        try item.id.requireServer(server)
        let key = item.id.key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let scope = key.first, let rawID = key.last, let id = Self.positiveID(rawID),
              (scope == "volume" && key.count == 3) || (["chapter", "series"].contains(scope) && key.count == 2) else {
            throw RemoteLibraryError.invalidItem(item.id.key.remoteDiagnosticKey)
        }
        let url = try imageURL(scope, id: id, on: server)
        let (_, data) = try await fetch(.init(url: url), on: server, missing: .itemNotFound(item.id.key),
                                        maxBytes: max(0, maxBytes))
        return data
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws {
        let request = try fileRequest(for: item, on: server)
        _ = try await authorized(on: server) { token in
            try await self.api.http.download(request, on: server, notFound: .itemNotFound(item.key),
                                             to: temporaryFileURL, maxBytes: maxBytes, progress: progress,
                                             bearerToken: token, allowsRedirect: { self.api.allows($0, on: server) })
        }
    }

    private func fileRequest(for item: RemoteItem.ID, on server: RemoteServer) throws -> RemoteHTTPRequest {
        let id = try chapterID(item, on: server)
        return .init(url: try api.url(["Download", "chapter"], on: server,
                                      query: [.init(name: "chapterId", value: String(id))]))
    }

    /// Send this GET through `sendDownloadRequest` to authenticate within the bound Kavita mount.
    public func downloadRequest(for item: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteHTTPRequest {
        let request = try fileRequest(for: item, on: server)
        try binding.require(server, credential: credential)
        try Task.checkCancellation()
        return request
    }

    public func sendDownloadRequest(_ request: RemoteHTTPRequest, for item: RemoteItem.ID,
                                    on server: RemoteServer) async throws -> RemoteHTTPStreamedResponse {
        let scoped = try request.downloadVariant(of: fileRequest(for: item, on: server), item: item)
        return try await authorized(on: server) { token in
            try await self.api.http.send(scoped, on: server, bearerToken: token,
                                         allowsRedirect: { self.api.allows($0, on: server) })
        }
    }

    private func imageURL(_ scope: String, id: Int, on server: RemoteServer) throws -> URL {
        try api.url(["Image", "\(scope)-cover"], on: server, query: [.init(name: "\(scope)Id", value: String(id))])
    }

    private func chapterID(_ item: RemoteItem.ID, on server: RemoteServer) throws -> Int {
        try item.requireServer(server)
        let parts = item.key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts[0] == "chapter", let id = Self.positiveID(parts[1]) else {
            if ["volume", "series", "library"].contains(parts.first ?? "") {
                throw RemoteLibraryError.itemIsDirectory(item.key.remoteDiagnosticKey)
            }
            throw RemoteLibraryError.invalidItem(item.key.remoteDiagnosticKey)
        }
        return id
    }

    private func item(_ key: String, name: String, directory: Bool, extension ext: String? = nil,
                      bytes: UInt64? = nil, thumbnail: URL? = nil, on server: RemoteServer) -> RemoteItem {
        .init(id: .init(serverID: server.id, key: key), name: name, isDirectory: directory, byteCount: bytes,
              fileExtension: ext, thumbnailURL: thumbnail)
    }

    private func fetch(_ request: RemoteHTTPRequest, on server: RemoteServer, missing: RemoteLibraryError,
                       maxBytes: Int = 8 * 1024 * 1024, accept: Set<Int> = [200]) async throws -> (RemoteHTTPResponse, Data) {
        try await authorized(on: server) { token in
            try await self.api.fetch(request, on: server, notFound: missing, maxBytes: maxBytes, accept: accept, token: token)
        }
    }

    private func authorized<T>(on server: RemoteServer, _ operation: (String) async throws -> T) async throws -> T {
        let token = try await token(on: server)
        do {
            return try await operation(token)
        } catch RemoteLibraryError.authenticationFailed {
            await tokens.invalidate(token, for: server)
            return try await operation(self.token(on: server))
        }
    }

    private func token(on server: RemoteServer) async throws -> String {
        guard server.kind == .kavita else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        try binding.require(server, credential: credential)
        let value = try await tokens.get(for: server) { try await self.authenticate(on: server) }
        try Task.checkCancellation()
        return value
    }

    private func authenticate(on server: RemoteServer) async throws -> String {
        guard let credential, !credential.password.isEmpty else { throw RemoteLibraryError.authenticationRequired }
        var request: RemoteHTTPRequest
        if credential.username.isEmpty {
            // The plugin token exchange takes the key in its query. Never follow a login redirect.
            let url = try api.url(["Plugin", "authenticate"], on: server, query: [
                .init(name: "apiKey", value: credential.password), .init(name: "pluginName", value: "Text View"),
            ])
            request = .init(method: "POST", url: url)
        } else {
            let url = try api.url(["Account", "login"], on: server)
            let body = try JSONEncoder().encode(Login(username: credential.username, password: credential.password))
            request = .init(method: "POST", url: url, headerFields: ["content-type": "application/json"], body: body)
        }
        request[header: "cache-control"] = "no-store"
        let (_, data): (RemoteHTTPResponse, Data)
        do {
            (_, data) = try await api.http.fetch(request, on: server, accept: [200], notFound: .authenticationFailed,
                                                maxBytes: 256 * 1024, oversize: .invalidResponse,
                                                containsLoginCredentials: true,
                                                allowsRedirect: { _ in false })
        } catch RemoteLibraryError.authenticationRequired {
            throw RemoteLibraryError.authenticationFailed
        } catch RemoteLibraryError.unexpectedStatus(400) {
            throw RemoteLibraryError.authenticationFailed
        } catch let error as RemoteLibraryError {
            // A transport diagnostic for this exchange may carry the complete login URL.
            switch error {
            case .invalidItem, .directoryNotFound, .itemNotFound, .itemIsDirectory:
                throw RemoteLibraryError.invalidResponse
            default: throw error
            }
        }
        let token = try RemoteCatalogHTTP.decode(data, as: LoginResult.self).token
        guard !token.isEmpty, token.utf8.count <= 16 * 1024, token.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
        }) else { throw RemoteLibraryError.invalidResponse }
        return token
    }

    private static func positiveID(_ raw: String) -> Int? {
        guard let value = RemoteHTTPClient.decimal(raw), value > 0, value <= UInt64(Int32.max) else { return nil }
        return Int(value)
    }

    private actor Tokens {
        private struct Entry {
            let id: UUID
            let task: Task<String, Error>
        }

        private var pending: [RemoteServer: Entry] = [:]
        private var cached: [RemoteServer: String] = [:]

        func get(for server: RemoteServer, authenticate: @escaping @Sendable () async throws -> String) async throws -> String {
            try Task.checkCancellation()
            if let token = cached[server] { return token }
            if let entry = pending[server] { return try await entry.task.value }
            let entry = Entry(id: UUID(), task: Task { try await authenticate() })
            pending[server] = entry
            defer { if pending[server]?.id == entry.id { pending[server] = nil } }
            let token = try await entry.task.value
            if cached.count >= 8, let first = cached.keys.first { cached[first] = nil }
            cached[server] = token
            return token
        }

        func invalidate(_ token: String, for server: RemoteServer) {
            if cached[server] == token { cached[server] = nil }
        }
    }

    private struct Login: Encodable { let username: String; let password: String }
    private struct LoginResult: Decodable { let token: String }
    private struct Named: Decodable { let id: Int; let name: String? }
    private struct Series: Decodable { let id: Int; let name: String?; let libraryId: Int? }
    private struct Pagination: Decodable { let totalPages: Int }
    private struct ProgressReply: Decodable {
        let progress: ReadProgress
        let lastModifiedUtc: String?
        private enum CodingKeys: String, CodingKey { case lastModifiedUtc }

        init(from decoder: Decoder) throws {
            progress = try ReadProgress(from: decoder)
            lastModifiedUtc = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .lastModifiedUtc)
        }
    }
    private struct SeriesFilter: Encodable {
        struct Statement: Encodable {
            let comparison = 0 // Equal
            let field = 19 // Libraries
            let value: String
        }
        struct Sort: Encodable {
            let sortField = 1 // SortName
            let isAscending = true
        }
        let statements: [Statement]
        let combination = 1 // And
        let sortOptions = Sort()
    }
    private struct Volume: Decodable {
        let id: Int
        let name: String?
        let minNumber: Double?
        let number: Int?
        let chapters: [Chapter]?
        var title: String {
            if let name, !name.isEmpty { return name }
            if let number, number > 0 { return "Volume \(number)" }
            if let minNumber, minNumber > 0 { return "Volume \(minNumber.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))))" }
            return "Chapters"
        }
    }
    private struct Chapter: Decodable {
        struct File: Decodable {
            let bytes: UInt64?
            let format: Int?
            let `extension`: String?
            let filePath: String?
        }
        let id: Int
        let range: String?
        let title: String?
        let titleName: String?
        let format: Int?
        let files: [File]?

        var label: String {
            [titleName, title, range].compactMap { $0 }.first { !$0.isEmpty } ?? "Chapter \(id)"
        }

        // The download endpoint returns the original for a single non-image file and a ZIP otherwise.
        var fileExtension: String? {
            if let files, files.count > 1 { return "cbz" }
            let file = files?.first
            let format = file?.format ?? format
            if format == 0 { return "cbz" }
            let ext = file?.extension?.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                ?? file?.filePath.flatMap(RemotePath.fileExtension)
            if let ext, BookFormat(fileExtension: ext) != nil { return ext }
            switch format {
            case 1: return "cbz"
            case 3: return "epub"
            case 4: return "pdf"
            default: return nil
            }
        }

        var byteCount: UInt64? {
            guard let files, files.count == 1, let file = files.first, (file.format ?? format) != 0 else { return nil }
            return file.bytes
        }
    }
}
