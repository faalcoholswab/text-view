import Foundation
import ReaderCore

/// A user name and password for one server. Deliberately not `Codable`: it exists only in memory and
/// in the app's device-only Keychain item, never in server settings, logs, or backups.
public struct RemoteCredential: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public var username: String
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }

    /// The API key occupies the secret field of the existing device-only credential record.
    public init(kavitaAPIKey: String) {
        self.init(username: "", password: kavitaAPIKey)
    }

    public var description: String { "RemoteCredential(username: \(username), password: <redacted>)" }
    public var debugDescription: String { description }
    /// `dump` and debugger views reflect stored properties; never expose the secret through them.
    public var customMirror: Mirror {
        Mirror(self, children: ["username": username, "password": "<redacted>"], displayStyle: .struct)
    }
}

public struct RemoteItem: Codable, Sendable, Hashable, Identifiable {
    public struct ID: Codable, Sendable, Hashable {
        public let serverID: UUID
        /// Backend key, opaque to callers; meaningful only on the issuing server.
        public let key: String

        public init(serverID: UUID, key: String) {
            self.serverID = serverID
            self.key = key
        }

        func requireServer(_ server: RemoteServer) throws {
            guard serverID == server.id else { throw RemoteLibraryError.serverMismatch }
        }
    }

    public let id: ID
    /// Display name. For files this is the name to save under, without any path.
    public let name: String
    public let isDirectory: Bool
    public var byteCount: UInt64?
    public var modifiedAt: Date?
    /// Lowercased extension (no dot) the downloaded file is saved with; from the file name for
    /// WebDAV and SMB, from the acquisition media type for OPDS. Nil for directories.
    public var fileExtension: String?
    /// One secondary line, such as an OPDS author list.
    public var detail: String?
    /// Absolute http(s) URL of a cover thumbnail, without credentials.
    public var thumbnailURL: URL?
    public var etag: String?

    public init(
        id: ID, name: String, isDirectory: Bool = false, byteCount: UInt64? = nil, modifiedAt: Date? = nil,
        fileExtension: String? = nil, detail: String? = nil, thumbnailURL: URL? = nil, etag: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.fileExtension = fileExtension
        self.detail = detail
        self.thumbnailURL = thumbnailURL
        self.etag = etag
    }
}

/// One page of a directory or catalog listing.
public struct RemoteListing: Sendable, Hashable {
    public var title: String?
    public var items: [RemoteItem]
    /// The next page of this listing; pass it to `list(_:on:)`.
    public var nextPage: RemoteItem.ID?
    /// A search entry point (OPDS OpenSearch description or templated link); pass it to `search(_:using:on:)`.
    public var search: RemoteItem.ID?
    /// The server returned more entries than the client can display in one listing.
    public var isTruncated: Bool

    public init(title: String? = nil, items: [RemoteItem], nextPage: RemoteItem.ID? = nil, search: RemoteItem.ID? = nil,
                isTruncated: Bool = false) {
        self.title = title
        self.items = items
        self.nextPage = nextPage
        self.search = search
        self.isTruncated = isTruncated
    }
}

public struct RemoteDownloadProgress: Sendable, Hashable {
    public let receivedBytes: UInt64
    /// Total size when the server reported one.
    public let expectedBytes: UInt64?

    public init(receivedBytes: UInt64, expectedBytes: UInt64?) {
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes
    }
}

public typealias RemoteDownloadProgressHandler = @Sendable (RemoteDownloadProgress) -> Void

public protocol RemoteLibrary: Sendable {
    /// Pass `nil` for the server's root. Reject IDs issued by another server.
    func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing

    /// Runs a search through an entry point from `RemoteListing.search`.
    func search(_ query: String, using search: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteListing

    /// Downloads a file issued by this server to a new, caller-owned temporary
    /// file URL in a trusted directory. Never overwrite an existing file.
    /// Enforce `maxBytes` on bytes written, honor task cancellation, and close
    /// and remove any file created by this attempt before throwing.
    func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                  maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws
}

/// The original download endpoint, for consumers such as HTTP Range readers.
public protocol RemoteHTTPDownloadLibrary: RemoteLibrary {
    /// The scoped GET, with an authorization header when available. Treat the request as secret.
    /// WebDAV can be challenge-only; use `sendDownloadRequest` rather than following redirects yourself.
    func downloadRequest(for item: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteHTTPRequest

    /// Sends the item's GET/HEAD with caller-added range/validator headers. Handles authentication,
    /// restricted redirects, and (Kavita) token renewal. The caller owns the returned response body.
    func sendDownloadRequest(_ request: RemoteHTTPRequest, for item: RemoteItem.ID,
                             on server: RemoteServer) async throws -> RemoteHTTPStreamedResponse
}

extension RemoteLibrary {
    public func search(_ query: String, using search: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteListing {
        try search.requireServer(server)
        throw RemoteLibraryError.searchUnavailable
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64) async throws {
        try await download(item, from: server, to: temporaryFileURL, maxBytes: maxBytes, progress: nil)
    }
}

/// Shared URL construction and bounded responses for native catalog APIs.
struct RemoteCatalogHTTP: Sendable {
    let http: RemoteHTTPClient
    let kind: RemoteServer.Kind

    func url(_ path: [String], on server: RemoteServer, query: [URLQueryItem] = []) throws -> URL {
        guard server.kind == kind else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        guard var parts = URLComponents(url: server.endpoint, resolvingAgainstBaseURL: false),
              let base = RemotePath.segments(percentEncodedPath: parts.percentEncodedPath),
              path.allSatisfy(RemotePath.isSafeName) else { throw RemoteLibraryError.invalidItem(path.joined(separator: "/")) }
        parts.percentEncodedPath = RemotePath.key(base + ["api"] + path, isDirectory: false)
        parts.queryItems = query.isEmpty ? nil : query
        // ASP.NET and Spring form-decode query strings, treating a literal "+" as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw RemoteLibraryError.invalidResponse }
        return url
    }

    func allows(_ url: URL, on server: RemoteServer) -> Bool {
        guard let base = URLComponents(url: server.endpoint, resolvingAgainstBaseURL: false)?
            .percentEncodedPath, let path = RemotePath.segments(percentEncodedPath: base) else { return false }
        return WebDAVClient.isInside(url, root: path + ["api"], endpoint: server.endpoint)
    }

    func fetch(_ request: RemoteHTTPRequest, on server: RemoteServer, notFound: RemoteLibraryError,
               maxBytes: Int = 8 * 1024 * 1024, accept: Set<Int> = [200], token: String? = nil) async throws
        -> (RemoteHTTPResponse, Data) {
        try await http.fetch(request, on: server, accept: accept, notFound: notFound, maxBytes: maxBytes,
                             oversize: .invalidResponse, bearerToken: token,
                             allowsRedirect: { self.allows($0, on: server) })
    }

    static func decode<T: Decodable>(_ data: Data, as type: T.Type) throws -> T {
        guard let decoded = try? JSONDecoder().decode(type, from: data) else { throw RemoteLibraryError.invalidResponse }
        return decoded
    }

    static func fileName(_ title: String, fallback: String, ext: String?) -> String {
        let name = title.replacingOccurrences(of: "/", with: "∕").replacingOccurrences(of: "\\", with: "∖")
            .replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = RemotePath.isSafeName(name) ? name : fallback
        guard let ext, RemotePath.fileExtension(of: safe) != ext else { return safe }
        return "\(safe).\(ext)"
    }
}

extension RemoteHTTPRequest {
    /// Prevent other URLs, methods, headers or a body from borrowing a backend's credentials.
    func downloadVariant(of base: Self, item: RemoteItem.ID) throws -> Self {
        let method = method.uppercased()
        guard ["GET", "HEAD"].contains(method), url == base.url, body == nil, bodyFileURL == nil else {
            throw RemoteLibraryError.invalidItem(item.key)
        }
        var request = base
        request.method = method
        request.timeout = timeout
        for name in ["range", "if-range", "if-match", "if-none-match", "accept-encoding"] {
            request[header: name] = self[header: name]
        }
        return request
    }
}

/// Why a request never produced an HTTP response.
public enum RemoteConnectionFailure: String, Codable, Sendable, Hashable {
    case offline, timedOut, cannotFindHost, cannotConnect, secureConnectionFailed
    /// App Transport Security refused plain HTTP to a non-local host.
    case insecureConnectionBlocked
    /// The connection dropped after the response started.
    case interrupted
    case other
}

public enum RemoteLibraryError: Error, Equatable, Sendable {
    // Configuration, IDs, and local files
    case unsupportedBackend(RemoteServer.Kind)
    case serverMismatch
    case unknownServer(UUID)
    /// The key does not name a resource this server may serve (other origin, outside the root, bad scheme).
    case invalidItem(String)
    case directoryNotFound(String)
    case itemNotFound(String)
    case itemIsDirectory(String)
    case invalidTemporaryFileURL
    case byteLimitExceeded(limit: UInt64)
    case searchUnavailable

    // Authentication (HTTP 401 / 403)
    /// The server asked for credentials and none are configured.
    case authenticationRequired
    /// The server rejected the configured credentials.
    case authenticationFailed
    /// The server offered only authentication schemes this app does not implement.
    case unsupportedAuthentication
    /// HTTP 403.
    case accessDenied

    // Connection and server
    case connectionFailed(RemoteConnectionFailure)
    /// The server has not been authorized to receive credentials over plaintext HTTP.
    case plaintextCredentialsNotAllowed
    /// Too many redirects, an HTTPS-to-HTTP downgrade, or a redirect to a non-HTTP(S) URL.
    case redirectRejected
    /// HTTP 5xx.
    case serverError(status: Int)
    /// Any other status the operation does not accept.
    case unexpectedStatus(Int)
    /// A malformed, unsafe, or oversized XML/JSON body, or a missing required header.
    case invalidResponse

    public enum Category: Sendable, Hashable {
        case configuration, authentication, connection, server, content
    }

    public var category: Category {
        switch self {
        case .authenticationRequired, .authenticationFailed, .unsupportedAuthentication, .accessDenied:
            return .authentication
        case .connectionFailed, .redirectRejected:
            return .connection
        case .serverError, .unexpectedStatus:
            return .server
        case .invalidResponse, .directoryNotFound, .itemNotFound, .itemIsDirectory, .byteLimitExceeded:
            return .content
        case .unsupportedBackend, .serverMismatch, .unknownServer, .invalidItem, .invalidTemporaryFileURL,
             .searchUnavailable, .plaintextCredentialsNotAllowed:
            return .configuration
        }
    }

    public var isAuthenticationError: Bool { category == .authentication }
}

extension RemoteLibraryError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedBackend(.smb):
            return "SMB 공유 폴더는 아직 연결할 수 없어요. 현재 단일 번들 빌드에서는 NAS의 WebDAV/OPDS 연결을 권장합니다."
        case .unsupportedBackend:
            return "이 연결 방식은 아직 지원하지 않아요."
        case .serverMismatch, .unknownServer:
            return "다른 서버의 항목이에요. 목록을 다시 불러와 주세요."
        case .invalidItem:
            return "이 서버에서 열 수 없는 주소의 항목이에요."
        case .directoryNotFound:
            return "폴더를 찾을 수 없어요. 이름이 바뀌었거나 삭제되었을 수 있어요."
        case .itemNotFound:
            return "파일을 찾을 수 없어요. 이름이 바뀌었거나 삭제되었을 수 있어요."
        case .itemIsDirectory:
            return "폴더는 내려받을 수 없어요."
        case .invalidTemporaryFileURL:
            return "내려받을 임시 파일을 만들 수 없어요."
        case let .byteLimitExceeded(limit):
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return "파일이 너무 커요. \(formatter.string(fromByteCount: Int64(clamping: limit)))까지 내려받을 수 있어요."
        case .searchUnavailable:
            return "이 목록에서는 검색할 수 없어요."
        case .authenticationRequired:
            return "이 서버는 로그인이 필요해요. 서버 설정에서 사용자 이름과 비밀번호를 입력해 주세요."
        case .authenticationFailed:
            return "사용자 이름이나 비밀번호가 맞지 않아요. 서버 설정에서 확인해 주세요."
        case .unsupportedAuthentication:
            return "서버가 지원하지 않는 로그인 방식을 요구해요. Basic 또는 Digest 인증을 켜 주세요."
        case .accessDenied:
            return "이 계정으로는 접근할 권한이 없어요. 서버의 공유 권한을 확인해 주세요."
        case .plaintextCredentialsNotAllowed:
            return "로그인 정보를 보내려면 HTTPS 주소를 사용하거나 서버 설정에서 ‘암호화되지 않은 연결 허용’을 켜 주세요."
        case let .connectionFailed(failure):
            switch failure {
            case .offline: return "인터넷이나 Wi-Fi에 연결되어 있지 않아요."
            case .timedOut: return "서버가 응답하지 않아요. 주소와 서버 상태를 확인해 주세요."
            case .cannotFindHost: return "서버 주소를 찾을 수 없어요. 주소를 확인해 주세요."
            case .cannotConnect: return "서버에 연결할 수 없어요. 주소, 포트, 서버 상태를 확인해 주세요."
            case .secureConnectionFailed: return "보안 연결(HTTPS)을 만들 수 없어요. 서버 인증서를 확인해 주세요."
            case .insecureConnectionBlocked:
                return "암호화되지 않은 HTTP 연결은 같은 네트워크의 기기(192.168.x.x, .local 주소)에만 쓸 수 있어요. 외부 주소는 HTTPS로 연결해 주세요."
            case .interrupted: return "전송 중에 연결이 끊겼어요. 다시 시도해 주세요."
            case .other: return "서버에 연결하지 못했어요."
            }
        case .redirectRejected:
            return "서버가 안전하지 않은 주소로 이동시키려 해서 연결을 멈췄어요."
        case let .serverError(status):
            return "서버에 문제가 생겼어요. (HTTP \(status))"
        case let .unexpectedStatus(status):
            return "서버가 예상하지 못한 응답을 보냈어요. (HTTP \(status))"
        case .invalidResponse:
            return "서버 응답을 읽을 수 없어요. WebDAV 또는 OPDS 주소가 맞는지 확인해 주세요."
        }
    }
}

public struct InMemoryRemoteLibrary: RemoteLibrary {
    public struct Fixture: Sendable {
        /// Use `"/"` for the root; each listed item's ID must name this fixture's server.
        fileprivate let directories: [String: [RemoteItem]]
        fileprivate let files: [String: Data]

        public init(directories: [String: [RemoteItem]], files: [String: Data]) {
            self.directories = directories
            self.files = files
        }
    }

    private let fixturesByServerID: [UUID: Fixture]
    private let didWriteChunk: (@Sendable (UInt64) async -> Void)?

    public init(fixturesByServerID: [UUID: Fixture]) {
        self.init(fixturesByServerID: fixturesByServerID, didWriteChunk: nil)
    }

    init(fixturesByServerID: [UUID: Fixture], didWriteChunk: (@Sendable (UInt64) async -> Void)?) {
        self.fixturesByServerID = fixturesByServerID
        self.didWriteChunk = didWriteChunk
    }

    public func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing {
        try directory?.requireServer(server)
        let key = directory?.key ?? "/"
        let fixture = try fixture(for: server)
        guard let items = fixture.directories[key] else { throw RemoteLibraryError.directoryNotFound(key) }
        for item in items { try item.id.requireServer(server) }
        return RemoteListing(items: items)
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws {
        try item.requireServer(server)
        try Task.checkCancellation()
        let fixture = try fixture(for: server)
        if fixture.directories[item.key] != nil ||
            fixture.directories.values.joined().contains(where: { $0.id == item && $0.isDirectory }) {
            throw RemoteLibraryError.itemIsDirectory(item.key)
        }
        guard let bytes = fixture.files[item.key] else { throw RemoteLibraryError.itemNotFound(item.key) }
        guard temporaryFileURL.isFileURL else { throw RemoteLibraryError.invalidTemporaryFileURL }

        try Data().write(to: temporaryFileURL, options: .withoutOverwriting)
        do {
            try await write(bytes, to: temporaryFileURL, maxBytes: maxBytes)
            try Task.checkCancellation()
        } catch {
            try FileManager.default.removeItem(at: temporaryFileURL)
            throw error
        }
    }

    private func write(_ data: Data, to url: URL, maxBytes: UInt64) async throws {
        let handle = try FileHandle(forWritingTo: url)
        do {
            var start = data.startIndex
            var written: UInt64 = 0
            while start < data.endIndex {
                try Task.checkCancellation()
                let count = min(64 * 1024, data.endIndex - start)
                guard UInt64(count) <= maxBytes - written else {
                    throw RemoteLibraryError.byteLimitExceeded(limit: maxBytes)
                }
                let end = start + count
                try handle.write(contentsOf: data[start..<end])
                written += UInt64(count)
                start = end
                if let didWriteChunk { await didWriteChunk(written) }
            }
        } catch {
            try? handle.close() // Preserve the write failure; the caller removes the file.
            throw error
        }
        try handle.close()
    }

    private func fixture(for server: RemoteServer) throws -> Fixture {
        guard let fixture = fixturesByServerID[server.id] else { throw RemoteLibraryError.unknownServer(server.id) }
        return fixture
    }
}
