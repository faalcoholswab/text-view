import CommonCrypto
import CryptoKit
import Foundation
import Security

struct PrivacyLockCredential: Codable, Sendable {
    let salt: Data
    let hash: Data
    let iterations: Int

    private static let newIterations = 600_000

    var isValid: Bool {
        salt.count >= 16 && hash.count == SHA256.byteCount && (1...5_000_000).contains(iterations)
    }

    static func make(pin: String) throws -> Self {
        var salt = Data(count: 32)
        let result = salt.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let address = bytes.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, address)
        }
        guard result == errSecSuccess,
              let hash = stretch(pin, salt: salt, iterations: newIterations) else {
            throw PrivacyLockError.storage
        }
        return Self(salt: salt, hash: hash, iterations: newIterations)
    }

    func matches(_ pin: String) -> Bool {
        guard hash.count == SHA256.byteCount,
              let candidate = Self.stretch(pin, salt: salt, iterations: iterations),
              candidate.count == SHA256.byteCount else {
            return false
        }
        return candidate.withUnsafeBytes { (candidate: UnsafeRawBufferPointer) in
            hash.withUnsafeBytes { (stored: UnsafeRawBufferPointer) in
                var difference: UInt8 = 0
                for index in 0..<SHA256.byteCount {
                    difference |= candidate[index] ^ stored[index]
                }
                return difference == 0
            }
        }
    }

    // PBKDF2-HMAC-SHA256, one output block (32 bytes).
    private static func stretch(_ pin: String, salt: Data, iterations: Int) -> Data? {
        guard iterations >= 1, iterations <= Int(UInt32.max) else { return nil }
        let passwordBytes = Array(pin.utf8)
        var derived = Data(count: SHA256.byteCount)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedBuffer in
            guard let derivedBase = derivedBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return Int32(kCCParamError)
            }
            return salt.withUnsafeBytes { saltBuffer in
                var emptySalt: UInt8 = 0
                let saltBase = saltBuffer.bindMemory(to: UInt8.self).baseAddress
                return passwordBytes.withUnsafeBytes { passwordBuffer in
                    var emptyPassword: CChar = 0
                    let passwordBase = passwordBuffer.bindMemory(to: CChar.self).baseAddress
                    return withUnsafePointer(to: &emptySalt) { emptySaltPtr in
                        withUnsafePointer(to: &emptyPassword) { emptyPasswordPtr in
                            CCKeyDerivationPBKDF(
                                CCPBKDFAlgorithm(kCCPBKDF2),
                                passwordBase ?? emptyPasswordPtr,
                                passwordBytes.count,
                                saltBase ?? emptySaltPtr,
                                salt.count,
                                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                UInt32(iterations),
                                derivedBase,
                                SHA256.byteCount
                            )
                        }
                    }
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }
}

struct PrivacyLockRecord: Codable, Sendable {
    var credential: PrivacyLockCredential
    var attempts = PrivacyLockAttempts()
    var biometricDomain: Data?
}

enum PrivacyLockKeychain {
    static func readRearmingCooldown() throws -> PrivacyLockRecord? {
        guard var record = try read() else { return nil }
        if record.attempts.rearmIfNeeded(at: PrivacyLockClock.now) { try save(record) }
        return record
    }

    static func read() throws -> PrivacyLockRecord? {
        var match = query
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let record = try? JSONDecoder().decode(PrivacyLockRecord.self, from: data),
              record.credential.isValid, record.attempts.isValid else { throw PrivacyLockError.storage }
        return record
    }

    static func save(_ record: PrivacyLockRecord) throws {
        let query = Self.query
        // A single update commits the credential, attempt counter, and enrollment together.
        let changes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(record),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(changes) { _, value in value }
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw PrivacyLockError.storage }
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.local.textview.app-lock",
            kSecAttrAccount as String: "privacy-lock",
            kSecAttrSynchronizable as String: false,
        ]
    }
}
