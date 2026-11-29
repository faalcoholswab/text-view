import Foundation

/// A 256-bit pairing key. Its description, debug description and mirror never show the bytes,
/// so it cannot leak through logs, `dump` or string interpolation; only Keychain storage
/// encodes the long-term secret. `==` compares in constant time.
public struct ReaderRemotePairingSecret: Equatable, Sendable, Codable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let byteCount = 32
    public let bytes: Data

    public init?(bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = Data(bytes)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let secret = Self(bytes: try container.decode(Data.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "A pairing secret has 32 bytes.")
        }
        self = secret
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bytes)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        ReaderRemotePairing.constantTimeEquals(lhs.bytes, rhs.bytes)
    }

    public var description: String { "ReaderRemotePairingSecret(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// One paired device, as either side stores it: the reading device keeps one per remote, a
/// remote keeps one per reading device (`name` is the other device's name).
public struct ReaderRemotePairing: Equatable, Sendable, Codable, CustomStringConvertible {
    public static let maxNameLength = 64
    /// Random bytes behind a pairing or host ID (shown as twice as many hex digits).
    public static let idByteCount = 16

    public let version: Int
    public let id: String
    public let name: String
    public let pairedAt: Date
    public let secret: ReaderRemotePairingSecret

    public init(id: String, name: String, pairedAt: Date, secret: ReaderRemotePairingSecret) {
        version = ReaderRemoteProtocol.pairingVersion
        self.id = id
        self.name = Self.sanitizedName(name)
        self.pairedAt = pairedAt
        self.secret = secret
    }

    private enum CodingKeys: String, CodingKey { case version, id, name, pairedAt, secret }

    public init(from decoder: Decoder) throws {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self),
              (try? values.decode(Int.self, forKey: .version)) == ReaderRemoteProtocol.pairingVersion else {
            throw PairingStorageError.unsupportedVersion
        }
        let id = try values.decode(String.self, forKey: .id)
        guard Self.isValidID(id) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "Not a pairing ID.")
        }
        self.init(
            id: id,
            name: try values.decode(String.self, forKey: .name),
            pairedAt: try values.decode(Date.self, forKey: .pairedAt),
            secret: try values.decode(ReaderRemotePairingSecret.self, forKey: .secret)
        )
    }

    public var description: String { "ReaderRemotePairing(id: \(id), name: \(name))" }

    var device: ReaderRemotePairedDevice { .init(id: id, name: name, pairedAt: pairedAt) }

    /// The TLS PSK identity of this pairing. The PIN key uses `ReaderRemoteProtocol.pinKeyIdentity`.
    public var pskIdentity: String { Self.pskIdentity(for: id) }

    public static func pskIdentity(for id: String) -> String { "textview-rc/pair/\(id)" }

    /// Lowercase hex of `idByteCount` random bytes.
    public static func isValidID(_ id: String) -> Bool {
        id.utf8.count == idByteCount * 2 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A new ID from `randomBytes`, or nil when the random source failed.
    public static func makeID(randomBytes: (Int) -> Data) -> String? {
        let bytes = randomBytes(idByteCount)
        guard bytes.count == idByteCount else { return nil }
        return bytes.map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// A peer-supplied device name made safe to show: no control or format characters (escape
    /// codes, bidi overrides), trimmed, bounded.
    public static func sanitizedName(_ name: String) -> String {
        let visible = String(String.UnicodeScalarView(name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
        }))
        return String(visible.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
    }

    /// Compares every byte whatever the first difference, so timing does not reveal how much of
    /// a secret matched. Different lengths are unequal (lengths are not secret).
    public static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) { difference |= left ^ right }
        return difference == 0
    }

    /// The system's secure generator; the app passes `SecRandomCopyBytes` instead.
    public static func systemRandomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<max(0, count)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

private enum PairingStorageError: Error { case unsupportedVersion }

private struct StoredPairing: Decodable {
    let pairing: ReaderRemotePairing?

    init(from decoder: Decoder) throws {
        do { pairing = try ReaderRemotePairing(from: decoder) }
        catch PairingStorageError.unsupportedVersion { pairing = nil }
    }
}

/// What the reading device's Settings list shows: never the secret.
public struct ReaderRemotePairedDevice: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let pairedAt: Date
}

/// Sent by the reading device, inside the PIN-keyed TLS channel, when it pairs a new remote.
public struct ReaderRemotePairingGrant: Equatable, Sendable, Codable, CustomStringConvertible {
    public let hostID: String
    public let pairingID: String
    public let hostPublicKey: Data

    public init(hostID: String, pairingID: String, hostPublicKey: Data) {
        self.hostID = hostID
        self.pairingID = pairingID
        self.hostPublicKey = hostPublicKey
    }

    public var description: String { "ReaderRemotePairingGrant(host: \(hostID), pairing: \(pairingID))" }
}

/// Local output of the channel-bound key agreement. Only the public key and role-specific
/// confirmation MACs have wire fields.
public struct ReaderRemotePairingExchange: Sendable {
    public let hostPublicKey: Data
    public let secret: ReaderRemotePairingSecret
    public let clientConfirmation: Data
    public let hostConfirmation: Data

    public init(hostPublicKey: Data, secret: ReaderRemotePairingSecret, clientConfirmation: Data, hostConfirmation: Data) {
        self.hostPublicKey = hostPublicKey
        self.secret = secret
        self.clientConfirmation = clientConfirmation
        self.hostConfirmation = hostConfirmation
    }
}

/// The reading device's pairings and its stable host ID (advertised in the Bonjour TXT record,
/// so remotes find their pairing even when the service name changes).
public struct ReaderRemoteHostPairings: Equatable, Sendable, Codable {
    public static let maxPairings = 16

    public let hostID: String
    public private(set) var discardedLegacyPairings = false
    /// Oldest first.
    public private(set) var pairings: [ReaderRemotePairing]

    public init(hostID: String, pairings: [ReaderRemotePairing] = []) {
        self.hostID = hostID
        var seen = Set<String>()
        self.pairings = Array(pairings.filter { seen.insert($0.id).inserted }.prefix(Self.maxPairings))
    }

    /// A new host with no pairings, or nil when the random source failed.
    public static func make(randomBytes: (Int) -> Data) -> Self? {
        ReaderRemotePairing.makeID(randomBytes: randomBytes).map { Self(hostID: $0) }
    }

    private enum CodingKeys: String, CodingKey { case hostID, pairings }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let hostID = try values.decode(String.self, forKey: .hostID)
        guard ReaderRemotePairing.isValidID(hostID) else {
            throw DecodingError.dataCorruptedError(forKey: .hostID, in: values, debugDescription: "Not a host ID.")
        }
        let stored = try values.decode([StoredPairing].self, forKey: .pairings)
        let current = stored.compactMap(\.pairing)
        self.init(hostID: hostID, pairings: current)
        discardedLegacyPairings = current.count != stored.count
    }

    public var devices: [ReaderRemotePairedDevice] {
        pairings.map(\.device)
    }

    public func pairing(id: String) -> ReaderRemotePairing? { pairings.first { $0.id == id } }

    /// Whether `secret` is the key of pairing `id`. IDs are not secret; the key compares in constant time.
    public func verify(id: String, secret: ReaderRemotePairingSecret) -> Bool {
        guard let pairing = pairing(id: id) else { return false }
        return pairing.secret == secret
    }

    /// A new pairing with a fresh ID and 256-bit key; nil when the list is full (the user must
    /// unpair a device first) or the random source failed.
    public mutating func issue(name: String, at date: Date, randomBytes: (Int) -> Data) -> ReaderRemotePairing? {
        guard pairings.count < Self.maxPairings,
              let id = ReaderRemotePairing.makeID(randomBytes: randomBytes), pairing(id: id) == nil,
              let secret = ReaderRemotePairingSecret(bytes: randomBytes(ReaderRemotePairingSecret.byteCount))
        else { return nil }
        let pairing = ReaderRemotePairing(id: id, name: name, pairedAt: date, secret: secret)
        pairings.append(pairing)
        return pairing
    }

    mutating func insertConfirmed(_ pairing: ReaderRemotePairing) -> Bool {
        guard pairings.count < Self.maxPairings, self.pairing(id: pairing.id) == nil else { return false }
        pairings.append(pairing)
        return true
    }

    @discardableResult
    public mutating func revoke(_ id: String) -> Bool {
        guard let index = pairings.firstIndex(where: { $0.id == id }) else { return false }
        pairings.remove(at: index)
        return true
    }

    public mutating func revokeAll() {
        pairings.removeAll()
    }
}

/// A remote's pairings, by the host ID of the reading device they belong to.
public struct ReaderRemoteControllerPairings: Equatable, Sendable, Codable {
    public static let maxPairings = 32

    public private(set) var discardedLegacyPairings = false
    public private(set) var byHost: [String: ReaderRemotePairing]

    public init(byHost: [String: ReaderRemotePairing] = [:]) {
        self.byHost = byHost.filter { ReaderRemotePairing.isValidID($0.key) && ReaderRemotePairing.isValidID($0.value.id) }
    }

    private enum CodingKeys: String, CodingKey { case byHost }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try values.decode([String: StoredPairing].self, forKey: .byHost)
        let current = stored.compactMapValues(\.pairing)
        self.init(byHost: current)
        discardedLegacyPairings = current.count != stored.count
    }

    public func pairing(forHost hostID: String) -> ReaderRemotePairing? { byHost[hostID] }

    /// Stores the confirmed local key, replacing an older pairing. At the limit the oldest
    /// other pairing goes. Nil when the grant is not well formed.
    @discardableResult
    public mutating func accept(
        _ grant: ReaderRemotePairingGrant, secret: ReaderRemotePairingSecret, hostName: String, at date: Date
    ) -> ReaderRemotePairing? {
        guard ReaderRemotePairing.isValidID(grant.hostID), ReaderRemotePairing.isValidID(grant.pairingID),
              grant.hostPublicKey.count == ReaderRemoteProtocol.publicKeyLength else { return nil }
        let pairing = ReaderRemotePairing(id: grant.pairingID, name: hostName, pairedAt: date, secret: secret)
        byHost[grant.hostID] = pairing
        while byHost.count > Self.maxPairings,
              let oldest = byHost.filter({ $0.key != grant.hostID }).min(by: { $0.value.pairedAt < $1.value.pairedAt }) {
            byHost[oldest.key] = nil
        }
        return pairing
    }

    /// The host rejected pairing `pairingID`. It is dropped only while it is still the one stored
    /// for that host, so a rejection that arrives late cannot delete a newer pairing. Returns
    /// whether it was dropped.
    @discardableResult
    public mutating func discardRejected(pairingID: String, host hostID: String) -> Bool {
        guard byHost[hostID]?.id == pairingID else { return false }
        byHost[hostID] = nil
        return true
    }

    public mutating func forget(host hostID: String) {
        byHost[hostID] = nil
    }
}
