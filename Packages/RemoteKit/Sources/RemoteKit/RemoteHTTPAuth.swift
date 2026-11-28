import Foundation

/// One challenge from a `WWW-Authenticate` header (RFC 9110 §11.6.1).
struct RemoteAuthChallenge: Sendable, Hashable {
    /// Lowercased scheme name.
    let scheme: String
    /// Parameter names lowercased; quoted values unescaped.
    let parameters: [String: String]

    /// Parses every challenge in a header value. Several challenges may share one header (repeated headers are
    /// joined with ", "), and quoted strings may contain commas and backslash-escaped quotes.
    static func parse(_ header: String) -> [RemoteAuthChallenge] {
        var challenges: [RemoteAuthChallenge] = []
        var scheme: String?
        var parameters: [String: String] = [:]
        func flush() {
            if let scheme { challenges.append(RemoteAuthChallenge(scheme: scheme, parameters: parameters)) }
            scheme = nil
            parameters = [:]
        }
        for element in splitElements(Array(header.utf8)) {
            var index = 0
            skipSpaces(element, &index)
            let token = readToken(element, &index)
            guard !token.isEmpty else { continue }
            var probe = index
            skipSpaces(element, &probe)
            if probe < element.count, element[probe] == UInt8(ascii: "=") {
                // `name=value` continues the current challenge (unless it is a token68 like `abc==`).
                guard scheme != nil else { continue }
                if let (name, value) = parseParameter(element) { parameters[name] = value }
                continue
            }
            flush()
            scheme = String(decoding: token, as: UTF8.self).lowercased()
            let rest = Array(element[probe...])
            if !rest.isEmpty, let (name, value) = parseParameter(rest) { parameters[name] = value }
        }
        flush()
        return challenges
    }

    /// Splits on commas outside quoted strings.
    private static func splitElements(_ bytes: [UInt8]) -> [[UInt8]] {
        var elements: [[UInt8]] = []
        var current: [UInt8] = []
        var inQuotes = false
        var escaped = false
        for byte in bytes {
            if inQuotes {
                current.append(byte)
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inQuotes = false
                }
            } else if byte == UInt8(ascii: ",") {
                elements.append(current)
                current = []
            } else {
                if byte == UInt8(ascii: "\"") { inQuotes = true }
                current.append(byte)
            }
        }
        elements.append(current)
        return elements
    }

    private static func parseParameter(_ bytes: [UInt8]) -> (String, String)? {
        var index = 0
        skipSpaces(bytes, &index)
        let name = readToken(bytes, &index)
        skipSpaces(bytes, &index)
        guard !name.isEmpty, index < bytes.count, bytes[index] == UInt8(ascii: "=") else { return nil }
        index += 1
        skipSpaces(bytes, &index)
        var value: [UInt8] = []
        if index < bytes.count, bytes[index] == UInt8(ascii: "\"") {
            index += 1
            var closed = false
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == UInt8(ascii: "\\"), index < bytes.count {
                    value.append(bytes[index])
                    index += 1
                } else if byte == UInt8(ascii: "\"") {
                    closed = true
                    break
                } else {
                    value.append(byte)
                }
            }
            guard closed else { return nil }
        } else {
            value = readToken(bytes, &index)
        }
        return (String(decoding: name, as: UTF8.self).lowercased(), String(decoding: value, as: UTF8.self))
    }

    private static func skipSpaces(_ bytes: [UInt8], _ index: inout Int) {
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x09 { index += 1 }
    }

    private static func readToken(_ bytes: [UInt8], _ index: inout Int) -> [UInt8] {
        let start = index
        while index < bytes.count, isTokenByte(bytes[index]) { index += 1 }
        return Array(bytes[start..<index])
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return true
        default:
            return Array("!#$%&'*+-.^_`|~".utf8).contains(byte)
        }
    }
}

enum RemoteDigestAlgorithm: Sendable, Hashable {
    case md5, md5Session, sha256, sha256Session

    init?(_ name: String?) {
        switch name?.uppercased() {
        case nil, "MD5": self = .md5
        case "MD5-SESS": self = .md5Session
        case "SHA-256": self = .sha256
        case "SHA-256-SESS": self = .sha256Session
        default: return nil
        }
    }

    var name: String {
        switch self {
        case .md5: return "MD5"
        case .md5Session: return "MD5-sess"
        case .sha256: return "SHA-256"
        case .sha256Session: return "SHA-256-sess"
        }
    }

    var isSession: Bool { self == .md5Session || self == .sha256Session }
    var isSHA256: Bool { self == .sha256 || self == .sha256Session }

    func hash(_ string: String) -> String {
        let bytes = Array(string.utf8)
        return RemoteHash.hex(isSHA256 ? RemoteHash.sha256(bytes) : RemoteHash.md5(bytes))
    }
}

struct RemoteDigestChallenge: Sendable, Hashable {
    let realm: String
    let nonce: String
    let opaque: String?
    let algorithm: RemoteDigestAlgorithm
    /// Whether the server sent `algorithm`; legacy servers that omit it get none back.
    let algorithmWasSent: Bool
    /// `qop=auth`; false for legacy RFC 2069 challenges without `qop`.
    let usesQualityOfProtection: Bool
    let hashesUsername: Bool
    let stale: Bool
    /// The `domain` URIs (RFC 7616 §3.3) as sent, unresolved; nil when the challenge has no `domain`.
    let domain: [String]?

    /// Nil when the challenge needs something this client does not implement (unknown algorithm,
    /// `auth-int` only, missing nonce).
    init?(_ challenge: RemoteAuthChallenge) {
        let parameters = challenge.parameters
        guard challenge.scheme == "digest", let nonce = parameters["nonce"], !nonce.isEmpty,
              let algorithm = RemoteDigestAlgorithm(parameters["algorithm"]) else { return nil }
        if let qop = parameters["qop"] {
            let options = qop.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard options.contains("auth") else { return nil }
            usesQualityOfProtection = true
        } else {
            usesQualityOfProtection = false
        }
        self.realm = parameters["realm"] ?? ""
        self.nonce = nonce
        self.opaque = parameters["opaque"]
        self.algorithm = algorithm
        self.algorithmWasSent = parameters["algorithm"] != nil
        self.hashesUsername = parameters["userhash"]?.lowercased() == "true"
        self.stale = parameters["stale"]?.lowercased() == "true"
        self.domain = parameters["domain"].map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init) }
    }

    /// The `response` value of RFC 7616 §3.4.1.
    func response(credential: RemoteCredential, method: String, uri: String, nonceCount: String, cnonce: String) -> String {
        var ha1 = algorithm.hash("\(credential.username):\(realm):\(credential.password)")
        if algorithm.isSession { ha1 = algorithm.hash("\(ha1):\(nonce):\(cnonce)") }
        let ha2 = algorithm.hash("\(method):\(uri)")
        if usesQualityOfProtection {
            return algorithm.hash("\(ha1):\(nonce):\(nonceCount):\(cnonce):auth:\(ha2)")
        }
        return algorithm.hash("\(ha1):\(nonce):\(ha2)")
    }

    func authorization(credential: RemoteCredential, method: String, uri: String, nonceCount: UInt32,
                       cnonce: String) -> String {
        let count = String(nonceCount, radix: 16)
        let paddedCount = String(repeating: "0", count: max(0, 8 - count.count)) + count
        let username = hashesUsername ? algorithm.hash("\(credential.username):\(realm)") : credential.username
        var fields = [
            "username=\(quoted(username))",
            "realm=\(quoted(realm))",
            "uri=\(quoted(uri))",
        ]
        if algorithmWasSent { fields.append("algorithm=\(algorithm.name)") }
        fields.append("nonce=\(quoted(nonce))")
        if usesQualityOfProtection {
            fields.append("nc=\(paddedCount)")
            fields.append("cnonce=\(quoted(cnonce))")
            fields.append("qop=auth")
        }
        let digest = response(credential: credential, method: method, uri: uri, nonceCount: paddedCount, cnonce: cnonce)
        fields.append("response=\(quoted(digest))")
        if let opaque { fields.append("opaque=\(quoted(opaque))") }
        if hashesUsername { fields.append("userhash=true") }
        return "Digest " + fields.joined(separator: ", ")
    }

    private func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

enum RemoteAuthScheme: Sendable, Hashable {
    /// `unicodeNormalized`: the challenge sent `charset="UTF-8"`, so user-id and password are NFC-normalized
    /// (RFC 7617 §2.1).
    case basic(realm: String, unicodeNormalized: Bool)
    case digest(RemoteDigestChallenge)

    /// Digest SHA-256 > Digest MD5 > Basic. Throws `.unsupportedAuthentication` when nothing usable is offered.
    static func select(from challenges: [RemoteAuthChallenge]) throws -> RemoteAuthScheme {
        var best: (rank: Int, scheme: RemoteAuthScheme)?
        for challenge in challenges {
            let candidate: (Int, RemoteAuthScheme)
            if challenge.scheme == "basic" {
                let charset = challenge.parameters["charset"]?.uppercased()
                candidate = (1, .basic(realm: challenge.parameters["realm"] ?? "", unicodeNormalized: charset == "UTF-8"))
            } else if let digest = RemoteDigestChallenge(challenge) {
                candidate = (digest.algorithm.isSHA256 ? 3 : 2, .digest(digest))
            } else {
                continue
            }
            if best == nil || candidate.0 > best!.rank { best = candidate }
        }
        guard let best else { throw RemoteLibraryError.unsupportedAuthentication }
        return best.scheme
    }

    var isStale: Bool {
        if case let .digest(challenge) = self { return challenge.stale }
        return false
    }

    /// Basic and Digest realms are separate protection spaces even when they share a name.
    var realmKey: String {
        switch self {
        case let .basic(realm, _): return "basic:" + realm
        case let .digest(challenge): return "digest:" + challenge.realm
        }
    }

    /// Path prefixes (percent-encoded) the credentials may be sent to without a new challenge. Digest uses its
    /// same-origin `domain` URIs when given (RFC 7616 §3.3); otherwise the directory of the challenged URI
    /// and below (RFC 7617 §2.2).
    func protectionSpace(challengedURL: URL, origin: RemoteOrigin) -> [String] {
        if case let .digest(challenge) = self, let domain = challenge.domain {
            return domain.compactMap { uri in
                guard let url = URL(string: uri, relativeTo: challengedURL)?.absoluteURL, RemoteOrigin(url) == origin
                else { return nil }
                return RemoteAuthState.path(of: url)
            }
        }
        let path = RemoteAuthState.path(of: challengedURL)
        guard let slash = path.lastIndex(of: "/") else { return ["/"] }
        return [String(path[...slash])]
    }
}

/// Per-client authentication memory: per server, the last accepted challenge bound to the endpoint origin
/// and its protection space (for preemptive authorization), and the nonce count of every Digest nonce in use.
actor RemoteAuthState {
    static let maxProtectionSpaces = 16

    private struct Cached {
        let origin: RemoteOrigin
        var scheme: RemoteAuthScheme
        var spaces: [String]
    }

    private var cache: [UUID: Cached] = [:]
    private var credentialOrigin: RemoteOrigin?
    private var nonceCounts: [String: UInt32] = [:]
    private let makeCNonce: @Sendable () -> String

    init(makeCNonce: @escaping @Sendable () -> String = RemoteAuthState.randomCNonce) {
        self.makeCNonce = makeCNonce
    }

    static let randomCNonce: @Sendable () -> String = {
        var generator = SystemRandomNumberGenerator()
        return RemoteHash.hex((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// The client's credential for an endpoint origin. It is bound to the first origin it is used with; for any
    /// other origin (a server whose endpoint moved) the client behaves as if no credential were configured.
    func credential(_ credential: RemoteCredential?, for origin: RemoteOrigin) -> RemoteCredential? {
        guard let credential else { return nil }
        if let credentialOrigin { return credentialOrigin == origin ? credential : nil }
        credentialOrigin = origin
        return credential
    }

    /// The `Authorization` value from the cached challenge, or nil when nothing is cached for this endpoint
    /// origin or the request lies outside the challenged protection space. A cache entry for another origin
    /// (the server's endpoint changed) is dropped.
    func preemptiveAuthorization(for request: RemoteHTTPRequest, serverID: UUID, origin: RemoteOrigin,
                                 credential: RemoteCredential) throws -> String? {
        guard let cached = cache[serverID] else { return nil }
        guard cached.origin == origin else {
            cache[serverID] = nil
            return nil
        }
        let path = Self.path(of: request.url)
        guard cached.spaces.contains(where: { path.utf8.starts(with: $0.utf8) }) else { return nil }
        return try authorization(cached.scheme, for: request, credential: credential)
    }

    /// Remembers a challenge answered for `request` and returns the `Authorization` value for it.
    func install(_ scheme: RemoteAuthScheme, challengedBy request: RemoteHTTPRequest, serverID: UUID,
                 origin: RemoteOrigin, credential: RemoteCredential) throws -> String {
        var spaces: [String] = []
        if let cached = cache[serverID], cached.origin == origin, cached.scheme.realmKey == scheme.realmKey {
            spaces = cached.spaces
        }
        for space in scheme.protectionSpace(challengedURL: request.url, origin: origin) where !spaces.contains(space) {
            spaces.append(space)
        }
        if spaces.count > Self.maxProtectionSpaces { spaces.removeFirst(spaces.count - Self.maxProtectionSpaces) }
        cache[serverID] = Cached(origin: origin, scheme: scheme, spaces: spaces)
        return try authorization(scheme, for: request, credential: credential)
    }

    func forget(serverID: UUID) {
        cache[serverID] = nil
    }

    private func authorization(_ scheme: RemoteAuthScheme, for request: RemoteHTTPRequest,
                               credential: RemoteCredential) throws -> String {
        switch scheme {
        case let .basic(_, unicodeNormalized):
            var username = credential.username
            var password = credential.password
            if unicodeNormalized {
                username = username.precomposedStringWithCanonicalMapping
                password = password.precomposedStringWithCanonicalMapping
            }
            // RFC 7617 §2: a user-id containing ":" cannot be represented.
            guard !username.contains(":") else { throw RemoteLibraryError.authenticationFailed }
            return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        case let .digest(challenge):
            let count = (nonceCounts[challenge.nonce] ?? 0) &+ 1
            nonceCounts[challenge.nonce] = count
            return challenge.authorization(credential: credential, method: request.method,
                                           uri: Self.requestTarget(request.url), nonceCount: count, cnonce: makeCNonce())
        }
    }

    /// The origin-form request target (RFC 9112 §3.2.1) used as the Digest `uri`.
    static func requestTarget(_ url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        var target = components?.percentEncodedPath ?? "/"
        if target.isEmpty { target = "/" }
        if let query = components?.percentEncodedQuery { target += "?" + query }
        return target
    }

    /// The percent-encoded path, "/" when empty.
    static func path(of url: URL) -> String {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        return path.isEmpty ? "/" : path
    }
}
