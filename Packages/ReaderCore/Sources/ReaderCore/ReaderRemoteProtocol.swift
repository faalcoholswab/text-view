import Foundation

/// The device-to-device remote over Bonjour (`_textview-rc._tcp`). The transport is TLS-PSK:
/// a new remote connects with a key derived from the host's 4-digit PIN, but only while the
/// host's pairing window is open, and agrees on its own 256-bit key using ephemeral X25519;
/// from then on it connects with that key. Neither the PIN nor the pairing key is sent to set up
/// a connection. Inside the channel, every message is one frame: a 4-byte big-endian payload
/// length followed by that many bytes of JSON. The first frame is a hello (`pairV2` or `resume`)
/// that tells the host which key the peer holds; nothing else is handled before it.
public enum ReaderRemoteProtocol {
    public static let serviceType = "_textview-rc._tcp"
    /// The Bonjour TXT key carrying the host ID.
    public static let hostIDTXTKey = "host"
    public static let pairingVersion = 2
    public static let versionTXTKey = "version"
    public static let publicKeyLength = 32
    /// The TLS PSK identity of the PIN-derived key.
    public static let pinKeyIdentity = "textview-rc/2"
    public static let maxPayloadLength = 4096
    public static let headerLength = 4
    public static let maxReceiveBytes = 8 * 1024
    static let maxFramesPerReceive = 64
    public static let pinLength = 4
    public static let maxConnections = 8
    public static let failuresPerPINRotation = 5
    /// Handshakes (TLS and hello) run one at a time, so parallel connections cannot multiply guesses.
    public static let maxPendingHandshakes = 1
}

/// What a remote controller sends once TLS has completed.
public enum ReaderRemoteClientMessage: Equatable, Sendable, Codable {
    /// A v1 hello can be decoded to return an explicit version error.
    case pair(name: String, proof: ReaderRemotePairingSecret)
    case pairV2(name: String, publicKey: Data, proof: ReaderRemotePairingSecret)
    case confirmPairing(proof: Data)
    /// First frame of a connection made with a pairing key: HMAC of the TLS exporter with that key.
    case resume(pairingID: String, proof: ReaderRemotePairingSecret)
    case command(ReaderRemoteCommand)
    case requestStatus

    private enum CodingKeys: String, CodingKey { case type, command, name, pairing, proof, publicKey }
    private enum Kind: String, Codable { case pair, pairV2, confirmPairing, resume, command, status }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .type) {
        case .pair:
            self = .pair(
                name: try values.decode(String.self, forKey: .name),
                proof: try values.decode(ReaderRemotePairingSecret.self, forKey: .proof)
            )
        case .pairV2:
            self = .pairV2(
                name: try values.decode(String.self, forKey: .name),
                publicKey: try values.decode(Data.self, forKey: .publicKey),
                proof: try values.decode(ReaderRemotePairingSecret.self, forKey: .proof)
            )
        case .confirmPairing: self = .confirmPairing(proof: try values.decode(Data.self, forKey: .proof))
        case .resume:
            self = .resume(
                pairingID: try values.decode(String.self, forKey: .pairing),
                proof: try values.decode(ReaderRemotePairingSecret.self, forKey: .proof)
            )
        case .command: self = .command(try values.decode(ReaderRemoteCommand.self, forKey: .command))
        case .status: self = .requestStatus
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .pair(name, proof):
            try values.encode(Kind.pair, forKey: .type)
            try values.encode(name, forKey: .name)
            try values.encode(proof, forKey: .proof)
        case let .pairV2(name, publicKey, proof):
            try values.encode(Kind.pairV2, forKey: .type)
            try values.encode(name, forKey: .name)
            try values.encode(publicKey, forKey: .publicKey)
            try values.encode(proof, forKey: .proof)
        case let .confirmPairing(proof):
            try values.encode(Kind.confirmPairing, forKey: .type)
            try values.encode(proof, forKey: .proof)
        case let .resume(pairingID, proof):
            try values.encode(Kind.resume, forKey: .type)
            try values.encode(pairingID, forKey: .pairing)
            try values.encode(proof, forKey: .proof)
        case let .command(command):
            try values.encode(Kind.command, forKey: .type)
            try values.encode(command, forKey: .command)
        case .requestStatus:
            try values.encode(Kind.status, forKey: .type)
        }
    }
}

/// Sent before the host closes a connection.
public enum ReaderRemoteErrorCode: String, Codable, Sendable {
    case unsupportedPairingVersion
    case malformedMessage
    case frameTooLarge
    /// A pairing was asked for while the host's pairing window was closed or its list was full.
    case pairingUnavailable
    /// The host no longer has this pairing (or the key did not match); the remote must pair again.
    case pairingRejected
}

/// What the reading device answers. Status always goes through `ReaderRemoteStatus`, so a
/// secret vault book never reveals its title or position.
public enum ReaderRemoteHostMessage: Equatable, Sendable, Codable {
    /// The host half of the ephemeral key exchange.
    case paired(ReaderRemotePairingGrant)
    case pairingConfirmed(proof: Data)
    case ack(command: ReaderRemoteCommand, outcome: ReaderCommandOutcome, status: ReaderRemoteStatus)
    /// Also the answer to `resume`.
    case status(ReaderRemoteStatus)
    case error(ReaderRemoteErrorCode)

    private enum CodingKeys: String, CodingKey { case type, command, outcome, status, code, grant, proof }
    private enum Kind: String, Codable { case paired, pairingConfirmed, ack, status, error }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .type) {
        case .paired: self = .paired(try values.decode(ReaderRemotePairingGrant.self, forKey: .grant))
        case .pairingConfirmed: self = .pairingConfirmed(proof: try values.decode(Data.self, forKey: .proof))
        case .ack:
            self = .ack(
                command: try values.decode(ReaderRemoteCommand.self, forKey: .command),
                outcome: try values.decode(ReaderCommandOutcome.self, forKey: .outcome),
                status: try values.decode(ReaderRemoteStatus.self, forKey: .status)
            )
        case .status: self = .status(try values.decode(ReaderRemoteStatus.self, forKey: .status))
        case .error: self = .error(try values.decode(ReaderRemoteErrorCode.self, forKey: .code))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .paired(grant):
            try values.encode(Kind.paired, forKey: .type)
            try values.encode(grant, forKey: .grant)
        case let .pairingConfirmed(proof):
            try values.encode(Kind.pairingConfirmed, forKey: .type)
            try values.encode(proof, forKey: .proof)
        case let .ack(command, outcome, status):
            try values.encode(Kind.ack, forKey: .type)
            try values.encode(command, forKey: .command)
            try values.encode(outcome, forKey: .outcome)
            try values.encode(status, forKey: .status)
        case let .status(status):
            try values.encode(Kind.status, forKey: .type)
            try values.encode(status, forKey: .status)
        case let .error(code):
            try values.encode(Kind.error, forKey: .type)
            try values.encode(code, forKey: .code)
        }
    }
}

public enum ReaderRemoteFrameError: Error, Equatable, Sendable {
    /// The header announced an empty payload.
    case empty
    /// The header announced more than `ReaderRemoteProtocol.maxPayloadLength` bytes.
    case tooLarge(Int)
    /// The payload is not a message of the expected kind.
    case malformed
}

public enum ReaderRemoteFraming {
    /// One frame: the big-endian length header and the JSON payload.
    public static func frame<Message: Encodable>(_ message: Message) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        guard payload.count <= ReaderRemoteProtocol.maxPayloadLength else {
            throw ReaderRemoteFrameError.tooLarge(payload.count)
        }
        let length = UInt32(payload.count)
        var data = Data([UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        data.append(payload)
        return data
    }

    public static func decode<Message: Decodable>(_ type: Message.Type, from payload: Data) throws -> Message {
        do {
            return try JSONDecoder().decode(type, from: payload)
        } catch {
            throw ReaderRemoteFrameError.malformed
        }
    }
}

/// Splits a byte stream into frame payloads. The buffer never holds more than one header and
/// one bounded payload; after an error the stream is unusable and the connection should close.
public struct ReaderRemoteFrameDecoder: Sendable {
    public let maxPayloadLength: Int
    private var buffer = Data()
    private var failure: ReaderRemoteFrameError?

    public init(maxPayloadLength: Int = ReaderRemoteProtocol.maxPayloadLength) {
        self.maxPayloadLength = maxPayloadLength
    }

    public var bufferedByteCount: Int { buffer.count }

    /// The payloads completed by `data`, in order.
    public mutating func append(_ data: Data) throws -> [Data] {
        var cursor = data.startIndex
        var payloads: [Data] = []
        while let payload = try nextPayload(in: data, cursor: &cursor) {
            payloads.append(payload)
        }
        return payloads
    }

    mutating func nextPayload(in data: Data, cursor: inout Data.Index) throws -> Data? {
        if let failure { throw failure }
        let headerLength = ReaderRemoteProtocol.headerLength
        fillBuffer(to: headerLength, from: data, cursor: &cursor)
        guard buffer.count >= headerLength else { return nil }
        let length = buffer.prefix(headerLength).reduce(0) { $0 << 8 | Int($1) }
        guard length > 0 else { throw fail(.empty) }
        guard length <= maxPayloadLength else { throw fail(.tooLarge(length)) }
        let frameLength = headerLength + length
        fillBuffer(to: frameLength, from: data, cursor: &cursor)
        guard buffer.count == frameLength else { return nil }
        let payload = Data(buffer.dropFirst(headerLength))
        buffer = Data()
        return payload
    }

    private mutating func fillBuffer(to size: Int, from data: Data, cursor: inout Data.Index) {
        let count = min(size - buffer.count, data.endIndex - cursor)
        guard count > 0 else { return }
        let end = cursor + count
        buffer.append(data[cursor..<end])
        cursor = end
    }

    private mutating func fail(_ error: ReaderRemoteFrameError) -> ReaderRemoteFrameError {
        failure = error
        buffer = Data()
        return error
    }
}
