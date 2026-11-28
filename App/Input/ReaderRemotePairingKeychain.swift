import Foundation
import ReaderCore
import Security

enum ReaderRemotePairingKeychain {
    enum Account: String { case host, controller }
    enum StorageError: Error { case unavailable }

    static func randomBytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let address = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
        }
        return status == errSecSuccess ? data : Data()
    }

    static func loadHost() throws -> ReaderRemoteHostPairings {
        if let stored = try load(ReaderRemoteHostPairings.self, account: .host) {
            if stored.discardedLegacyPairings { try save(stored, account: .host) }
            return stored
        }
        guard let host = ReaderRemoteHostPairings.make(randomBytes: randomBytes) else {
            throw StorageError.unavailable
        }
        try save(host, account: .host)
        return host
    }

    static func loadController() throws -> ReaderRemoteControllerPairings {
        let stored = try load(ReaderRemoteControllerPairings.self, account: .controller) ?? .init()
        if stored.discardedLegacyPairings { try save(stored, account: .controller) }
        return stored
    }

    static func save<Value: Encodable>(_ value: Value, account: Account) throws {
        let query = query(for: account)
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(value),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        // Update the existing pairing and its protection together without deleting the item.
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        var result = status
        if status == errSecItemNotFound {
            result = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            if result == errSecDuplicateItem {
                result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            }
        }
        guard result == errSecSuccess else { throw StorageError.unavailable }
    }

    private static func load<Value: Decodable>(_ type: Value.Type, account: Account) throws -> Value? {
        var query = query(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let value = try? JSONDecoder().decode(type, from: data) else { throw StorageError.unavailable }
        return value
    }

    private static func query(for account: Account) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.local.textview.reader-remote-pairings",
            kSecAttrAccount as String: account.rawValue,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
