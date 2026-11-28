#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import ReaderCore

/// A transport whose ordinary exchanges can enforce public IP destinations at connection time.
public protocol OPDSPublicPeerTransport: RemoteHTTPTransport {
    /// Return true only if every connection for this hostname is restricted to public peer addresses,
    /// including retries and DNS changes. A DNS lookup before sending cannot provide this guarantee.
    func enforcesPublicPeer(forHost host: String) -> Bool
}

/// OPDS 1.x (Atom) and OPDS 2 (JSON) catalogs over the shared HTTP core.
///
/// Directory, next-page, and file keys are absolute http(s) URLs (catalog links may point at other hosts;
/// credentials still go only to the endpoint's origin). Search keys are `opensearch:<description URL>` or
/// `template:<URL template>`.
public struct OPDSClient: RemoteLibrary {
    static let feedAccept = "application/atom+xml;profile=opds-catalog, application/opds+json, " +
        "application/atom+xml;q=0.9, application/json;q=0.8, */*;q=0.1"
    static let openSearchAccept = "application/opensearchdescription+xml, application/xml;q=0.9, */*;q=0.1"
    static let openSearchPrefix = "opensearch:"
    static let templatePrefix = "template:"

    private let http: RemoteHTTPClient
    private let openSearchCache = OpenSearchCache()

    public init(transport: any RemoteHTTPTransport, credential: RemoteCredential?) {
        http = RemoteHTTPClient(transport: transport, credential: credential)
    }

    init(transport: any RemoteHTTPTransport, credential: RemoteCredential?, makeCNonce: @escaping @Sendable () -> String) {
        http = RemoteHTTPClient(transport: transport, credential: credential, makeCNonce: makeCNonce)
    }

    public func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing {
        try requireKind(server)
        guard let directory else {
            return try await listing(at: server.endpoint, notFound: .directoryNotFound(server.endpoint.absoluteString), on: server)
        }
        try directory.requireServer(server)
        return try await listing(at: Self.httpURL(directory.key, relativeTo: server.endpoint),
                                 notFound: .directoryNotFound(directory.key), on: server)
    }

    public func search(_ query: String, using search: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteListing {
        try requireKind(server)
        try search.requireServer(server)
        let template: String
        let baseURL: URL
        if search.key.hasPrefix(Self.openSearchPrefix) {
            let descriptionURL = try Self.httpURL(String(search.key.dropFirst(Self.openSearchPrefix.count)),
                                                  relativeTo: server.endpoint)
            (template, baseURL) = try await openSearchDescription(at: descriptionURL, on: server)
        } else if search.key.hasPrefix(Self.templatePrefix) {
            template = String(search.key.dropFirst(Self.templatePrefix.count))
            baseURL = server.endpoint
        } else {
            throw RemoteLibraryError.invalidItem(search.key.remoteDiagnosticKey)
        }
        let url = try OPDSParser.searchURL(template: template, query: query, baseURL: baseURL)
        guard baseURL.scheme?.lowercased() != "https" || url.scheme?.lowercased() == "https" else {
            throw RemoteLibraryError.accessDenied
        }
        return try await listing(at: url, notFound: .directoryNotFound(url.absoluteString), on: server)
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws {
        try requireKind(server)
        try item.requireServer(server)
        let url = try Self.httpURL(item.key, relativeTo: server.endpoint)
        let allows = try destinationPolicy(for: url, on: server)
        let request = RemoteHTTPRequest(url: url, headerFields: ["accept": "*/*"])
        try await http.download(request, on: server, notFound: .itemNotFound(item.key), to: temporaryFileURL,
                                maxBytes: maxBytes, progress: progress, allowsRedirect: allows)
    }

    /// The publication's cover thumbnail bytes, at most `maxBytes`. By default, all requests
    /// (including redirects) must stay on the configured server's origin.
    public func thumbnail(for item: RemoteItem, on server: RemoteServer, maxBytes: Int,
                          allowsExternalCovers: Bool = false) async throws -> Data {
        try requireKind(server)
        try item.id.requireServer(server)
        guard let thumbnailURL = item.thumbnailURL else { throw RemoteLibraryError.itemNotFound(item.id.key.remoteDiagnosticKey) }
        let url = try Self.httpURL(thumbnailURL.absoluteString, relativeTo: server.endpoint)
        let allowsCoverURL = try destinationPolicy(for: url, on: server, allowsExternal: allowsExternalCovers)
        let limit = max(0, maxBytes)
        let (_, data) = try await http.fetch(
            RemoteHTTPRequest(url: url, headerFields: ["accept": "image/*"]), on: server, accept: [200],
            notFound: .itemNotFound(url.absoluteString), maxBytes: limit, oversize: .byteLimitExceeded(limit: UInt64(limit)),
            allowsRedirect: allowsCoverURL
        )
        return data
    }

    // MARK: Feeds

    private func openSearchDescription(at url: URL, on server: RemoteServer) async throws -> (String, URL) {
        try Task.checkCancellation()
        let allows = try destinationPolicy(for: url, on: server)
        let requestID: UInt64
        switch await openSearchCache.lookup(for: server, url: url) {
        case let .hit(template): return (template, url)
        case let .miss(id): requestID = id
        }
        let started = ContinuousClock.now
        let request = RemoteHTTPRequest(url: url, headerFields: ["accept": Self.openSearchAccept])
        let (response, data) = try await http.fetch(
            request, on: server, accept: [200], notFound: .searchUnavailable,
            maxBytes: OPDSParser.maxFeedBytes, oversize: .invalidResponse, allowsRedirect: allows
        )
        let template = try OPDSParser.parseOpenSearchDescription(data, baseURL: response.url)
        try Task.checkCancellation()
        // No redirect-chain or variant cache. Results feeds are always fetched.
        if response.url == url, let lifetime = Self.openSearchFreshness(response) {
            let expires = started.advanced(by: .seconds(min(lifetime, 300)))
            await openSearchCache.save(template, for: server, url: url, expires: expires, requestID: requestID)
        }
        return (template, response.url)
    }

    /// Only explicitly fresh responses are reusable. Unhandled cache directives, variants
    /// and malformed freshness values fall back to the original network path.
    private static func openSearchFreshness(_ response: RemoteHTTPResponse) -> Int64? {
        guard response[header: "vary"] == nil, response[header: "pragma"] == nil,
              let control = response[header: "cache-control"] else { return nil }
        var maxAge: Int64?
        for raw in control.split(separator: ",", omittingEmptySubsequences: false) {
            let directive = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if ["public", "private", "immutable", "must-revalidate", "no-transform"].contains(directive) { continue }
            guard directive.hasPrefix("max-age="), maxAge == nil,
                  let seconds = deltaSeconds(directive.dropFirst("max-age=".count)), seconds > 0 else { return nil }
            maxAge = seconds
        }
        guard let maxAge else { return nil }
        var age: Int64 = 0
        if let raw = response[header: "age"] {
            guard let seconds = deltaSeconds(raw.trimmingCharacters(in: .whitespaces)[...]) else { return nil }
            age = seconds
        }
        if let raw = response[header: "date"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            guard let date = formatter.date(from: raw) else { return nil }
            let apparentAge = Date().timeIntervalSince(date).rounded(.up)
            if apparentAge >= Double(maxAge) { return nil }
            if apparentAge > 0 { age = max(age, Int64(apparentAge)) }
        }
        guard age < maxAge else { return nil }
        return maxAge - age
    }

    private static func deltaSeconds(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }

    /// One parsed description per client, held only in memory and scoped to the full server.
    private actor OpenSearchCache {
        enum Lookup {
            case hit(String)
            case miss(UInt64)
        }

        private var entry: (server: RemoteServer, url: URL, template: String, expires: ContinuousClock.Instant, requestID: UInt64)?
        private var lastRequestID: UInt64 = 0

        func lookup(for server: RemoteServer, url: URL) -> Lookup {
            if let entry, entry.server == server, entry.url == url, entry.expires > .now {
                return .hit(entry.template)
            }
            lastRequestID += 1
            return .miss(lastRequestID)
        }

        func save(_ template: String, for server: RemoteServer, url: URL, expires: ContinuousClock.Instant, requestID: UInt64) {
            // Keep the newer request's precedence even if its cached description has since expired.
            guard expires > .now, requestID > (entry?.requestID ?? 0) else { return }
            entry = (server, url, template, expires, requestID)
        }
    }

    private func listing(at url: URL, notFound: RemoteLibraryError, on server: RemoteServer) async throws -> RemoteListing {
        let allows = try destinationPolicy(for: url, on: server)
        let request = RemoteHTTPRequest(url: url, headerFields: ["accept": Self.feedAccept])
        let (response, data) = try await http.fetch(request, on: server, accept: [200], notFound: notFound,
                                                    maxBytes: OPDSParser.maxFeedBytes, oversize: .invalidResponse,
                                                    allowsRedirect: allows)
        let feed = try OPDSParser.parseFeed(data, contentType: response[header: "content-type"], baseURL: response.url)
        return Self.listing(from: feed, serverID: server.id, requiresHTTPS: response.url.scheme?.lowercased() == "https")
    }

    static func listing(from feed: OPDSFeed, serverID: UUID, requiresHTTPS: Bool = false) -> RemoteListing {
        // Item keys outlive this response. Preserve its downgrade boundary before issuing them.
        func allows(_ absoluteLink: String) -> Bool {
            !requiresHTTPS || absoluteLink.prefix(8).lowercased() == "https://"
        }
        var seen = Set<String>()
        var items: [RemoteItem] = []
        for entry in feed.navigation where allows(entry.url.absoluteString) && seen.insert(entry.url.absoluteString).inserted {
            items.append(RemoteItem(id: .init(serverID: serverID, key: entry.url.absoluteString), name: entry.title,
                                    isDirectory: true, detail: entry.summary))
        }
        for publication in feed.publications {
            let authors = publication.authors.isEmpty ? nil : publication.authors.joined(separator: ", ")
            let thumbnail = publication.thumbnailURL.flatMap { allows($0.absoluteString) ? $0 : nil }
            for acquisition in publication.acquisitions where allows(acquisition.url.absoluteString) &&
                seen.insert(acquisition.url.absoluteString).inserted {
                items.append(RemoteItem(
                    id: .init(serverID: serverID, key: acquisition.url.absoluteString), name: publication.title,
                    byteCount: acquisition.byteCount, fileExtension: acquisition.fileExtension, detail: authors,
                    thumbnailURL: thumbnail
                ))
            }
        }
        let search: RemoteItem.ID? = feed.search.flatMap { link in
            switch link {
            case let .openSearchDescription(url):
                guard allows(url.absoluteString) else { return nil }
                return .init(serverID: serverID, key: openSearchPrefix + url.absoluteString)
            case let .template(template):
                guard allows(template) else { return nil }
                return .init(serverID: serverID, key: templatePrefix + template)
            }
        }
        let next = feed.nextURL.flatMap { allows($0.absoluteString) ? $0 : nil }
        return RemoteListing(title: feed.title, items: items,
                             nextPage: next.map { .init(serverID: serverID, key: $0.absoluteString) },
                             search: search)
    }

    private func requireKind(_ server: RemoteServer) throws {
        guard server.kind == .opds else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
    }

    static func httpURL(_ key: String, relativeTo base: URL? = nil) throws -> URL {
        let resolved = URL(string: key, relativeTo: base)?.absoluteURL
        guard !key.isEmpty, let url = resolved, RemoteHTTPClient.requestOrigin(url) != nil else {
            throw RemoteLibraryError.invalidItem(resolved?.remoteDiagnosticString ?? "<redacted>")
        }
        return url
    }

    private func destinationPolicy(for initialURL: URL, on server: RemoteServer,
                                   allowsExternal: Bool = true) throws -> (URL) -> Bool {
        guard let catalog = RemoteHTTPClient.requestOrigin(server.endpoint) else {
            throw RemoteLibraryError.invalidItem(server.endpoint.remoteDiagnosticString)
        }
        let transport = http.transport as? any OPDSPublicPeerTransport
        func allows(_ url: URL) -> Bool {
            guard let target = RemoteHTTPClient.requestOrigin(url),
                  catalog.scheme != "https" || target.scheme == "https" else { return false }
            if catalog == target { return true }
            guard allowsExternal else { return false }
            if catalog.host == target.host { return true }
            let host = target.host
            guard let rawHost = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedHost,
                  !rawHost.contains("%"),
                  host.utf8.allSatisfy({ (0x21...0x7E).contains($0) && !"/\\?#@%".utf8.contains($0) })
            else { return false }
            let name = host.hasSuffix(".") ? String(host.dropLast()) : host
            if let isPublic = Self.isPublicIPLiteral(name) { return isPublic && name == host }
            guard name.contains("."), !name.hasSuffix(".localhost"), !name.hasSuffix(".local"),
                  !name.contains(":"), !name.contains("["), !name.contains("]") else { return false }
            return transport?.enforcesPublicPeer(forHost: host) == true
        }
        guard allows(initialURL) else { throw RemoteLibraryError.accessDenied }
        return allows
    }

    /// Only canonical IP literals can bypass a transport's DNS peer checks.
    private static func isPublicIPLiteral(_ host: String) -> Bool? {
        var v4 = in_addr()
        if inet_aton(host, &v4) == 1 {
            return withUnsafeBytes(of: &v4) { bytes in
                guard host == "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])" else { return false }
                switch (bytes[0], bytes[1], bytes[2]) {
                case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _),
                     (100, 64...127, _), (169, 254, _), (172, 16...31, _), (192, 168, _),
                     (192, 0, 0), (192, 0, 2), (192, 88, 99), (198, 18...19, _),
                     (198, 51, 100), (203, 0, 113): return false
                default: return true
                }
            }
        }
        let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, literal, &v6) == 1 else { return nil }
        return withUnsafeBytes(of: &v6) { bytes in
            // Global unicast only. Exclude special-purpose and 6to4 prefixes that can tunnel to IPv4.
            guard bytes[0] >> 5 == 1 else { return false }
            switch (bytes[0], bytes[1], bytes[2], bytes[3]) {
            case (0x20, 0x01, 0...1, _), (0x20, 0x01, 0x0D, 0xB8), (0x20, 0x02, _, _),
                 (0x3F, 0xFF, 0...15, _): return false
            default: return true
            }
        }
    }
}
