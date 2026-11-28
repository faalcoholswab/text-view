import CryptoKit
import Foundation
import Network
import ReaderCore
import Security

/// A recording permits offline PIN guesses. Enrollment exchanges ephemeral public keys and proofs.
/// Paired traffic still uses static TLS 1.2 PSK and can be decrypted after a pairing key compromise.
/// DHE/ECDHE-PSK support with Network.framework's external PSK API is unverified.
enum ReaderRemoteTLS {
    private static let pskCipherSuite: UInt16 = 0x00A8
    private static let exporterLabel = "EXPORTER-TextView-Remote-Pairing-v2"
    private static let wrongKeyStatuses: Set<OSStatus> = [
        errSSLBadRecordMac, errSSLDecryptionFail, errSSLPeerBadRecordMac,
        errSSLPeerDecryptionFail, errSSLPeerDecryptError,
    ]

    static func credentialRejected(_ error: NWError) -> Bool {
        guard case let .tls(status) = error else { return false }
        return wrongKeyStatuses.contains(status)
    }

    static func pairingRejected(_ error: NWError) -> Bool {
        if case .tls(errSSLUnknownPSKIdentity) = error { return true }
        return credentialRejected(error)
    }

    static func clientParameters(pin: String) -> NWParameters? {
        guard let key = pinKey(pin) else { return nil }
        return parameters { add(key, identity: ReaderRemoteProtocol.pinKeyIdentity, to: $0) }
    }

    static func clientParameters(pairing: ReaderRemotePairing) -> NWParameters? {
        parameters { add(pairing.secret.bytes, identity: pairing.pskIdentity, to: $0) }
    }

    static func hostParameters(keys: ReaderRemoteHostSession.AcceptedKeys) -> NWParameters? {
        guard !keys.isEmpty else { return nil }
        // The selection block selects a client identity, not a server key. Register the server
        // key table up front so TLS matches the exact identity; unknown identities get no key.
        return parameters { options in
            for pairing in keys.pairings {
                add(pairing.secret.bytes, identity: pairing.pskIdentity, to: options)
            }
            if let pin = keys.pin, let key = pinKey(pin) {
                add(key, identity: ReaderRemoteProtocol.pinKeyIdentity, to: options)
            }
        }
    }

    static func pinSecret(_ pin: String) -> ReaderRemotePairingSecret? {
        pinKey(pin).flatMap(ReaderRemotePairingSecret.init(bytes:))
    }

    static func channelBinding(for connection: NWConnection) -> Data? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              let bytes = exporterLabel.withCString({
                  sec_protocol_metadata_create_secret(
                      tls.securityProtocolMetadata, exporterLabel.utf8.count, $0, ReaderRemotePairingSecret.byteCount
                  )
              }) else { return nil }
        let data = Data(bytes as DispatchData)
        return data.count == ReaderRemotePairingSecret.byteCount ? data : nil
    }

    static func usesPSK(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return false }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata).rawValue == pskCipherSuite
    }

    /// Binds the app's pairing identity to this TLS connection without sending the key again.
    static func proof(key: ReaderRemotePairingSecret, channelBinding: Data) -> ReaderRemotePairingSecret? {
        let mac = HMAC<SHA256>.authenticationCode(for: channelBinding, using: SymmetricKey(data: key.bytes))
        return ReaderRemotePairingSecret(bytes: Data(mac))
    }

    enum PairingRole { case host, client }

    static func pairingExchange(
        role: PairingRole, privateKey: Curve25519.KeyAgreement.PrivateKey, peerPublicKey: Data,
        hostID: String, pairingID: String, channelBinding: Data
    ) -> ReaderRemotePairingExchange? {
        guard ReaderRemotePairing.isValidID(hostID), ReaderRemotePairing.isValidID(pairingID),
              channelBinding.count == ReaderRemotePairingSecret.byteCount,
              peerPublicKey.count == ReaderRemoteProtocol.publicKeyLength,
              let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: peer),
              shared.withUnsafeBytes({ $0.reduce(UInt8(0), |) != 0 }) else { return nil }
        let local = privateKey.publicKey.rawRepresentation
        let clientKey = role == .client ? local : peerPublicKey
        let hostKey = role == .host ? local : peerPublicKey
        // Both IDs are fixed-length ASCII hex. Public keys are 32 bytes each, client first.
        var info = Data("TextView-Remote-Pairing-v2".utf8)
        info.append(contentsOf: hostID.utf8)
        info.append(contentsOf: ReaderRemotePairing.pskIdentity(for: pairingID).utf8)
        info.append(clientKey)
        info.append(hostKey)
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: channelBinding, sharedInfo: info, outputByteCount: ReaderRemotePairingSecret.byteCount
        )
        guard let secret = ReaderRemotePairingSecret(bytes: key.withUnsafeBytes({ Data($0) })) else { return nil }
        func confirmation(_ label: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: key))
        }
        return ReaderRemotePairingExchange(
            hostPublicKey: hostKey, secret: secret,
            clientConfirmation: confirmation("TextView-Remote-Pairing-v2/client"),
            hostConfirmation: confirmation("TextView-Remote-Pairing-v2/host")
        )
    }

    private static func parameters(register: (sec_protocol_options_t) -> Void) -> NWParameters? {
        let suite: tls_ciphersuite_t? = tls_ciphersuite_t(rawValue: pskCipherSuite)
        guard let suite else { return nil }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        register(options)
        sec_protocol_options_append_tls_ciphersuite(options, suite)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.includePeerToPeer = false
        return parameters
    }

    private static func pinKey(_ pin: String) -> Data? {
        guard pin.utf8.count == ReaderRemoteProtocol.pinLength,
              pin.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let identity = Data(ReaderRemoteProtocol.pinKeyIdentity.utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: identity, using: SymmetricKey(data: Data(pin.utf8))))
    }

    private static func add(_ key: Data, identity: String, to options: sec_protocol_options_t) {
        let psk = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, psk as __DispatchData, identity as __DispatchData)
    }
}
