import Foundation
import ReaderCore

/// Scheme, lowercased host, and effective port. Credentials only ever go to the server endpoint's origin.
struct RemoteOrigin: Sendable, Hashable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased(), !host.isEmpty
        else { return nil }
        let defaultPort: Int
        switch scheme {
        case "http": defaultPort = 80
        case "https": defaultPort = 443
        case "smb": defaultPort = 445
        default: return nil
        }
        self.scheme = scheme
        self.host = host
        self.port = components.port ?? defaultPort
    }

    var isHTTP: Bool { scheme == "http" || scheme == "https" }
}

/// Capture the credential's destination before the first call, including the feed or mount path.
struct RemoteEndpointBinding: Sendable {
    private let serverID: UUID?
    private let kind: RemoteServer.Kind?
    private let origin: RemoteOrigin?
    private let path: String?

    init(_ server: RemoteServer?) {
        serverID = server?.id
        kind = server?.kind
        origin = server.flatMap { RemoteOrigin($0.endpoint) }
        path = server.flatMap { Self.path(of: $0) }
    }

    func require(_ server: RemoteServer, credential: RemoteCredential?) throws {
        if serverID == nil && credential == nil { return }
        guard server.id == serverID, server.kind == kind, let origin, origin == RemoteOrigin(server.endpoint),
              let path, path == Self.path(of: server) else { throw RemoteLibraryError.serverMismatch }
    }

    private static func path(of server: RemoteServer) -> String? {
        guard let parts = URLComponents(url: server.endpoint, resolvingAgainstBaseURL: true),
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil else { return nil }
        // OPDS uses the feed URL directly; an encoded slash is not a mount separator.
        if server.kind == .opds { return parts.percentEncodedPath }
        guard let segments = RemotePath.segments(percentEncodedPath: parts.percentEncodedPath) else { return nil }
        return RemotePath.key(segments, isDirectory: false)
    }
}

/// The HTTP core shared by the HTTP libraries: origin-scoped Basic/Digest and bearer authentication,
/// redirect policy, status mapping, capped bodies, and resumable downloads.
struct RemoteHTTPClient: Sendable {
    static let maxRedirects = 5
    static let maxResumeAttempts = 3

    let transport: any RemoteHTTPTransport
    let credential: RemoteCredential?
    let auth: RemoteAuthState
    private let endpointBinding: RemoteEndpointBinding?

    /// Carries the factory's endpoint through the backend initializer without hiding the actual
    /// transport from consumers such as OPDS's public-peer checks.
    struct ConfiguredTransport: RemoteHTTPTransport {
        let underlying: any RemoteHTTPTransport
        let binding: RemoteEndpointBinding

        func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
            try await underlying.send(request)
        }

        func send(_ request: RemoteHTTPRequest,
                  uploadProgress: RemoteUploadProgressHandler?) async throws -> RemoteHTTPStreamedResponse {
            try await underlying.send(request, uploadProgress: uploadProgress)
        }
    }

    init(transport: any RemoteHTTPTransport, credential: RemoteCredential?,
         makeCNonce: @escaping @Sendable () -> String = RemoteAuthState.randomCNonce) {
        let configured = transport as? ConfiguredTransport
        self.transport = configured?.underlying ?? transport
        self.endpointBinding = configured?.binding
        self.credential = credential
        self.auth = RemoteAuthState(makeCNonce: makeCNonce)
    }

    // MARK: Requests

    /// Methods whose redirects may be rewritten to GET (RFC 9110 §15.4); every other method is a write.
    static let safeMethods: Set<String> = ["GET", "HEAD", "OPTIONS", "PROPFIND"]

    /// The origin of a URL RemoteKit may request: http(s) without user info, else nil.
    static func requestOrigin(_ url: URL) -> RemoteOrigin? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.percentEncodedUser == nil, components.percentEncodedPassword == nil,
              let origin = RemoteOrigin(url), origin.isHTTP
        else { return nil }
        return origin
    }

    private func boundCredential(for server: RemoteServer, origin: RemoteOrigin) async throws -> RemoteCredential? {
        guard let credential else { return nil }
        try endpointBinding?.require(server, credential: credential)
        // Directly initialized clients pin their first server origin even if policy prevents sending.
        return await auth.credential(credential, for: origin)
    }

    private static func requireCredentialTransport(to origin: RemoteOrigin?, on server: RemoteServer) throws {
        guard let origin, origin == Self.requestOrigin(server.endpoint) else { throw RemoteLibraryError.serverMismatch }
        if origin.scheme == "http", !RemoteHTTPConsent.shared.allowsCredentials(for: server) {
            throw RemoteLibraryError.plaintextCredentialsNotAllowed
        }
    }

    /// Sends a request and follows redirects. Returns the first response that is neither a redirect nor
    /// 401/403; those throw. Authorization is attached only to requests for `server.endpoint`'s origin.
    ///
    /// Every hop must pass `allowsRedirect`. A request with a body never leaves its origin, and a write is
    /// followed only through 307/308, so its body and method always reach the server that answers.
    func send(_ request: RemoteHTTPRequest, on server: RemoteServer,
              uploadProgress: RemoteUploadProgressHandler? = nil,
              bearerToken: String? = nil,
              containsLoginCredentials: Bool = false,
              allowsRedirect: (URL) -> Bool = { _ in true }) async throws -> RemoteHTTPStreamedResponse {
        guard let serverOrigin = Self.requestOrigin(server.endpoint) else {
            throw RemoteLibraryError.invalidItem(server.endpoint.remoteDiagnosticString)
        }
        guard var origin = Self.requestOrigin(request.url) else {
            throw RemoteLibraryError.invalidItem(request.url.remoteDiagnosticString)
        }
        let credential = try await boundCredential(for: server, origin: serverOrigin)
        let isWrite = !Self.safeMethods.contains(request.method.uppercased())
        var current = request
        current[header: "authorization"] = nil
        var redirects = 0
        while true {
            try Task.checkCancellation()
            // Check each hop before sending a login payload or entering the same-origin auth loop.
            if containsLoginCredentials || (origin == serverOrigin && (credential != nil || bearerToken != nil)) {
                try Self.requireCredentialTransport(to: origin, on: server)
            }
            let streamed: RemoteHTTPStreamedResponse
            if origin == serverOrigin {
                if let bearerToken {
                    var authorized = current
                    authorized[header: "authorization"] = "Bearer \(bearerToken)"
                    streamed = try await exchange(authorized, on: server, uploadProgress: uploadProgress,
                                                  containsLoginCredentials: containsLoginCredentials)
                    if streamed.response.statusCode == 401 {
                        await streamed.cancelBody()
                        throw RemoteLibraryError.authenticationFailed
                    }
                } else {
                    streamed = try await sendAuthenticated(
                        current, on: server, origin: serverOrigin, credential: credential,
                        uploadProgress: uploadProgress, containsLoginCredentials: containsLoginCredentials
                    )
                }
            } else {
                streamed = try await exchange(current, on: server, uploadProgress: uploadProgress)
                // Never re-authenticate to another origin, so a challenge there is a refusal.
                if streamed.response.statusCode == 401 {
                    await streamed.cancelBody()
                    throw RemoteLibraryError.accessDenied
                }
            }
            let status = streamed.response.statusCode
            if status == 403 {
                await streamed.cancelBody()
                throw RemoteLibraryError.accessDenied
            }
            guard [301, 302, 303, 307, 308].contains(status) else { return streamed }
            let location = streamed.response[header: "location"]
            await streamed.cancelBody()

            redirects += 1
            guard redirects <= Self.maxRedirects, let location,
                  let resolved = URL(string: location.trimmingCharacters(in: .whitespaces), relativeTo: current.url),
                  var components = URLComponents(url: resolved.absoluteURL, resolvingAgainstBaseURL: false)
            else { throw RemoteLibraryError.redirectRejected }
            components.fragment = nil
            let hasBody = current.body != nil || current.bodyFileURL != nil
            guard let targetURL = components.url, let target = Self.requestOrigin(targetURL),
                  !(origin.scheme == "https" && target.scheme == "http"),
                  !hasBody || target == origin,
                  !isWrite || status == 307 || status == 308,
                  allowsRedirect(targetURL)
            else { throw RemoteLibraryError.redirectRejected }

            var next = current
            next.url = targetURL
            let method = current.method.uppercased()
            if (status == 303 && method != "HEAD") || ((status == 301 || status == 302) && method == "POST") {
                next.method = "GET"
                next.body = nil
                next.bodyFileURL = nil
                next[header: "content-type"] = nil
                next[header: "content-length"] = nil
            }
            current = next
            origin = target
        }
    }

    func preparedRequest(_ original: RemoteHTTPRequest, on server: RemoteServer,
                         preemptiveBasic: Bool = false) async throws -> RemoteHTTPRequest {
        var request = original
        guard let origin = Self.requestOrigin(request.url), let serverOrigin = Self.requestOrigin(server.endpoint),
              let credential = try await boundCredential(for: server, origin: serverOrigin),
              origin == serverOrigin else { return request }
        request[header: "authorization"] = try await auth.preemptiveAuthorization(
            for: request, serverID: server.id, origin: origin, credential: credential
        )
        try Self.requireCredentialTransport(to: origin, on: server)
        if request[header: "authorization"] == nil, preemptiveBasic {
            request[header: "authorization"] = "Basic " + Data("\(credential.username):\(credential.password)".utf8).base64EncodedString()
        }
        return request
    }

    private func sendAuthenticated(_ original: RemoteHTTPRequest, on server: RemoteServer,
                                   origin: RemoteOrigin, credential: RemoteCredential?,
                                   uploadProgress: RemoteUploadProgressHandler?,
                                   containsLoginCredentials: Bool) async throws -> RemoteHTTPStreamedResponse {
        let serverID = server.id
        var request = original
        var sentAuthorization = false
        if let credential, let value = try await auth.preemptiveAuthorization(
            for: request, serverID: serverID, origin: origin, credential: credential
        ) {
            request[header: "authorization"] = value
            sentAuthorization = true
        }
        // A preemptive header built from a cached challenge may be answered with a fresh challenge once;
        // a Digest `stale=true` gets one more retry. Anything beyond that means the credentials are wrong.
        var answeredFreshChallenge = false
        var usedStaleRetry = false
        while true {
            let streamed = try await exchange(request, on: server, uploadProgress: uploadProgress,
                                              containsLoginCredentials: containsLoginCredentials)
            guard streamed.response.statusCode == 401 else { return streamed }
            let header = streamed.response[header: "www-authenticate"] ?? ""
            await streamed.cancelBody()
            guard let credential else { throw RemoteLibraryError.authenticationRequired }
            let scheme = try RemoteAuthScheme.select(from: RemoteAuthChallenge.parse(header))
            if sentAuthorization {
                if scheme.isStale, !usedStaleRetry {
                    usedStaleRetry = true
                } else if answeredFreshChallenge {
                    await auth.forget(serverID: serverID)
                    throw RemoteLibraryError.authenticationFailed
                }
            }
            answeredFreshChallenge = true
            request[header: "authorization"] = try await auth.install(
                scheme, challengedBy: request, serverID: serverID, origin: origin, credential: credential
            )
            sentAuthorization = true
        }
    }

    private func exchange(
        _ request: RemoteHTTPRequest, on server: RemoteServer, uploadProgress: RemoteUploadProgressHandler?,
        containsLoginCredentials: Bool = false
    ) async throws -> RemoteHTTPStreamedResponse {
        try Task.checkCancellation()
        // A challenge or retry can arrive after the user revoked consent.
        if containsLoginCredentials || request[header: "authorization"] != nil {
            try Self.requireCredentialTransport(to: Self.requestOrigin(request.url), on: server)
        }
        do {
            return try await transport.send(request, uploadProgress: uploadProgress)
        } catch {
            throw Self.normalize(error)
        }
    }

    /// Keeps `CancellationError` and RemoteKit errors; anything else a transport throws is a connection failure.
    static func normalize(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let remote = error as? RemoteLibraryError {
            switch remote {
            case let .invalidItem(key): return RemoteLibraryError.invalidItem(key.remoteDiagnosticKey)
            case let .directoryNotFound(key): return RemoteLibraryError.directoryNotFound(key.remoteDiagnosticKey)
            case let .itemNotFound(key): return RemoteLibraryError.itemNotFound(key.remoteDiagnosticKey)
            case let .itemIsDirectory(key): return RemoteLibraryError.itemIsDirectory(key.remoteDiagnosticKey)
            default: return remote
            }
        }
        if Task.isCancelled { return CancellationError() }
        return RemoteLibraryError.connectionFailed(.other)
    }

    /// Sends a request and collects a body of at most `maxBytes` bytes.
    func fetch(_ request: RemoteHTTPRequest, on server: RemoteServer, accept: Set<Int>, notFound: RemoteLibraryError,
               maxBytes: Int, oversize: RemoteLibraryError,
               bearerToken: String? = nil,
               containsLoginCredentials: Bool = false,
               allowsRedirect: (URL) -> Bool = { _ in true }) async throws -> (RemoteHTTPResponse, Data) {
        let streamed = try await send(request, on: server, bearerToken: bearerToken,
                                      containsLoginCredentials: containsLoginCredentials, allowsRedirect: allowsRedirect)
        var data = Data()
        do {
            try Self.check(streamed.response, accept: accept, notFound: notFound)
            // A 304's Content-Length can describe the selected representation, not the empty body.
            if streamed.response.statusCode == 304 {
                await streamed.cancelBody()
                try Task.checkCancellation()
                return (streamed.response, data)
            }
            if let length = try Self.contentLength(streamed.response), length > UInt64(maxBytes) { throw oversize }
            for try await chunk in streamed.body {
                try Task.checkCancellation()
                try Self.checkChunk(chunk)
                guard chunk.count <= maxBytes - data.count else { throw oversize }
                data.append(chunk)
            }
        } catch {
            await streamed.cancelBody()
            throw Self.normalize(error)
        }
        try Task.checkCancellation()
        return (streamed.response, data)
    }

    /// A body chunk larger than `RemoteHTTPStreamedResponse.maxChunkBytes` breaks the transport contract.
    static func checkChunk(_ chunk: Data) throws {
        guard chunk.count <= RemoteHTTPStreamedResponse.maxChunkBytes else { throw RemoteLibraryError.invalidResponse }
    }

    // MARK: Status and headers

    static func check(_ response: RemoteHTTPResponse, accept: Set<Int>, notFound: RemoteLibraryError) throws {
        let status = response.statusCode
        if accept.contains(status) { return }
        switch status {
        case 401: throw RemoteLibraryError.authenticationFailed
        case 403: throw RemoteLibraryError.accessDenied
        case 404, 410: throw notFound
        case 500...599: throw RemoteLibraryError.serverError(status: status)
        default: throw RemoteLibraryError.unexpectedStatus(status)
        }
    }

    /// Nil when absent; repeated identical values (joined with ", ") are accepted, anything else is invalid.
    static func contentLength(_ response: RemoteHTTPResponse) throws -> UInt64? {
        guard let value = response[header: "content-length"] else { return nil }
        let values = try value.split(separator: ",", omittingEmptySubsequences: false).map { part -> UInt64 in
            guard let number = decimal(part.trimmingCharacters(in: .whitespaces)) else {
                throw RemoteLibraryError.invalidResponse
            }
            return number
        }
        guard let first = values.first, values.allSatisfy({ $0 == first }) else { throw RemoteLibraryError.invalidResponse }
        return first
    }

    static func decimal(_ string: String) -> UInt64? {
        guard !string.isEmpty, string.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return UInt64(string)
    }

    /// A strong entity tag, or nil for weak or missing tags (RFC 9110 §13.1.5: If-Range needs a strong validator).
    static func strongETag(_ response: RemoteHTTPResponse) -> String? {
        guard let tag = entityTag(response[header: "etag"]), !tag.hasPrefix("W/") else { return nil }
        return tag
    }

    /// A single HTTP entity-tag, safe to echo as a conditional header (never a wildcard or list).
    static func entityTag(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespaces), value.utf8.count <= 1024 else { return nil }
        let tag = value.hasPrefix("W/") ? value.dropFirst(2) : value[...]
        guard tag.utf8.count >= 2, tag.first == "\"", tag.last == "\"",
              tag.dropFirst().dropLast().utf8.allSatisfy({ $0 == 0x21 || (0x23...0x7E).contains($0) || $0 >= 0x80 })
        else { return nil }
        return value
    }
}

extension RemoteHTTPStreamedResponse {
    /// Terminates a body RemoteKit will not read further, so the transport cancels the request and releases
    /// what it buffered. A `next()` in a cancelled consumer task fires the stream's `onTermination(.cancelled)`;
    /// the child drains (bounded) buffered chunks until that cancellation arrives.
    func cancelBody() async {
        let body = body
        await withTaskGroup(of: Void.self) { group in
            // Start the consumer already cancelled so it cannot pull from the transport first.
            group.cancelAll()
            group.addTask {
                var iterator = body.makeAsyncIterator()
                while (try? await iterator.next()) != nil {}
            }
        }
    }
}

/// `Content-Range: bytes first-last/complete` (RFC 9110 §14.4).
struct RemoteContentRange: Sendable, Hashable {
    let first: UInt64
    let last: UInt64
    /// Nil for `*`.
    let complete: UInt64?

    init?(_ header: String?) {
        guard let header else { return nil }
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = value.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let halves = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let bounds = halves[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let first = RemoteHTTPClient.decimal(String(bounds[0])),
              let last = RemoteHTTPClient.decimal(String(bounds[1])), first <= last else { return nil }
        if halves[1] == "*" {
            complete = nil
        } else {
            guard let complete = RemoteHTTPClient.decimal(String(halves[1])), last < complete else { return nil }
            self.complete = complete
        }
        self.first = first
        self.last = last
    }
}
