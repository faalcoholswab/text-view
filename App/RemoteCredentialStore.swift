import Foundation
import RemoteKit
import Security

enum RemoteCredentialStore {
    enum StoreError: LocalizedError {
        case keychain(OSStatus), invalidItem

        var errorDescription: String? {
            switch self {
            case .keychain(errSecInteractionNotAllowed):
                return String(localized: "기기가 잠겨 로그인 정보에 접근할 수 없어요. 잠금을 풀고 다시 시도해 주세요.")
            case .keychain:
                return String(localized: "이 기기의 보안 저장소에서 로그인 정보를 처리하지 못했어요.")
            case .invalidItem:
                return String(localized: "저장된 로그인 정보를 읽을 수 없어요. 서버 설정에서 다시 입력해 주세요.")
            }
        }
    }

    private struct Value: Codable {
        let username: String
        let password: String
    }

    private static let service = "com.local.textview.remote-server"

    // SecItem calls are synchronous; the server store invokes these methods off the main actor.
    static func save(_ credential: RemoteCredential, for id: UUID) throws {
        let query = query(account: id.uuidString)
        let value = try JSONEncoder().encode(Value(username: credential.username, password: credential.password))
        let changes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        guard status == errSecItemNotFound else { return try check(status) }

        let item = query.merging(changes) { _, value in value }
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary, changes as CFDictionary))
        } else {
            try check(added)
        }
    }

    static func read(_ id: UUID) throws -> RemoteCredential? {
        var match = query(account: id.uuidString)
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let value = try? JSONDecoder().decode(Value.self, from: data) else {
            throw StoreError.invalidItem
        }
        return RemoteCredential(username: value.username, password: value.password)
    }

    static func delete(_ id: UUID) throws {
        try delete(account: id.uuidString)
    }

    static func removeUnreferenced(keeping ids: Set<UUID>) throws {
        var match = query()
        match[kSecReturnAttributes as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &result)
        if status == errSecItemNotFound { return }
        try check(status)
        guard let items = result as? [[String: Any]] else { throw StoreError.invalidItem }
        let accounts = Set(ids.map(\.uuidString))
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String else { throw StoreError.invalidItem }
            if !accounts.contains(account) { try delete(account: account) }
        }
    }

    private static func delete(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
    }

    private static func query(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }
}
