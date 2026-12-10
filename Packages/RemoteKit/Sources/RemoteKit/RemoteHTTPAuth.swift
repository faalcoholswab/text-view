import Foundation

struct RemoteAuthChallenge: Sendable, Hashable {
    let scheme: String
    let parameters: [String: String]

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
        while index < bytes.count, RemoteHTTPClient.isTokenByte(bytes[index]) { index += 1 }
        return Array(bytes[start..<index])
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
    let algorithmWasSent: Bool
    let usesQualityOfProtection: Bool
    let hashesUsername: Bool
    let stale: Bool
    let domain: [String]?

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
                       cnonce: String) throws -> String {
        let count = String(nonceCount, radix: 16)
        let paddedCount = String(repeating: "0", count: max(0, 8 - count.count)) + count
        let username = hashesUsername ? algorithm.hash("\(credential.username):\(realm)") : credential.username
        var fields = [
            "username=\(try quoted(username))",
            "realm=\(try quoted(realm))",
            "uri=\(try quoted(uri))",
        ]
        if algorithmWasSent { fields.append("algorithm=\(algorithm.name)") }
        fields.append("nonce=\(try quoted(nonce))")
        if usesQualityOfProtection {
            fields.append("nc=\(paddedCount)")
            fields.append("cnonce=\(try quoted(cnonce))")
            fields.append("qop=auth")
        }
        let digest = response(credential: credential, method: method, uri: uri, nonceCount: paddedCount, cnonce: cnonce)
        fields.append("response=\(try quoted(digest))")
        if let opaque { fields.append("opaque=\(try quoted(opaque))") }
        if hashesUsername { fields.append("userhash=true") }
        return "Digest " + fields.joined(separator: ", ")
    }

    private func quoted(_ value: String) throws -> String {
        guard value.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else {
            throw RemoteLibraryError.authenticationFailed
        }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

enum RemoteAuthScheme: Sendable, Hashable {
    case basic(realm: String, unicodeNormalized: Bool)
    case digest(RemoteDigestChallenge)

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

    var realmKey: String {
        switch self {
        case let .basic(realm, _): return "basic:" + realm
        case let .digest(challenge): return "digest:" + challenge.realm
        }
    }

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

actor RemoteAuthState {
    static let maxProtectionSpaces = 16

    private struct Cached {
        let origin: RemoteOrigin
        var scheme: RemoteAuthScheme
        var spaces: [String]
    }

    private static let maxNonceEntries = 128
    private var cache: [UUID: Cached] = [:]
    private var credentialOrigin: RemoteOrigin?
    private var nonceCounts: [String: UInt32] = [:]
    private var nonceOrder: [String] = []
    private let makeCNonce: @Sendable () -> String

    init(makeCNonce: @escaping @Sendable () -> String = RemoteAuthState.randomCNonce) {
        self.makeCNonce = makeCNonce
    }

    static let randomCNonce: @Sendable () -> String = {
        var generator = SystemRandomNumberGenerator()
        return RemoteHash.hex((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    func credential(_ credential: RemoteCredential?, for origin: RemoteOrigin) -> RemoteCredential? {
        guard let credential else { return nil }
        if let credentialOrigin { return credentialOrigin == origin ? credential : nil }
        credentialOrigin = origin
        return credential
    }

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

    func install(_ scheme: RemoteAuthScheme, challengedBy request: RemoteHTTPRequest, serverID: UUID,
                 origin: RemoteOrigin, credential: RemoteCredential) throws -> String {
        let header = try authorization(scheme, for: request, credential: credential)
        var spaces: [String] = []
        if let cached = cache[serverID], cached.origin == origin, cached.scheme.realmKey == scheme.realmKey {
            spaces = cached.spaces
        }
        for space in scheme.protectionSpace(challengedURL: request.url, origin: origin) where !spaces.contains(space) {
            spaces.append(space)
        }
        if spaces.count > Self.maxProtectionSpaces { spaces.removeFirst(spaces.count - Self.maxProtectionSpaces) }
        cache[serverID] = Cached(origin: origin, scheme: scheme, spaces: spaces)
        return header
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
            let header = try challenge.authorization(
                credential: credential, method: request.method, uri: Self.requestTarget(request.url),
                nonceCount: count, cnonce: makeCNonce()
            )
            if nonceCounts[challenge.nonce] == nil {
                if nonceOrder.count >= Self.maxNonceEntries {
                    nonceCounts.removeValue(forKey: nonceOrder.removeFirst())
                }
                nonceOrder.append(challenge.nonce)
            }
            nonceCounts[challenge.nonce] = count
            return header
        }
    }

    static func requestTarget(_ url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        var target = components?.percentEncodedPath ?? "/"
        if target.isEmpty { target = "/" }
        if let query = components?.percentEncodedQuery { target += "?" + query }
        return target
    }

    static func path(of url: URL) -> String {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        return path.isEmpty ? "/" : path
    }
}
