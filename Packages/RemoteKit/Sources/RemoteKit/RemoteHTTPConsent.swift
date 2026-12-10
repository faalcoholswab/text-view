import Foundation
import ReaderCore

public final class RemoteHTTPConsent: @unchecked Sendable {
    public static let shared = RemoteHTTPConsent()

    private enum Entry {
        case saved(RemoteEndpointBinding, credentialID: UUID?, allowsCredentials: Bool)
        case deleted
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    private init() {}

    // Publish settings before returning; keep deletion markers so active sessions cannot reuse stale HTTP consent.
    public func recordSavedServers(_ servers: [RemoteServer], removing removedIDs: Set<UUID>) {
        lock.lock()
        defer { lock.unlock() }
        for id in removedIDs { entries[id] = .deleted }
        for server in servers {
            entries[server.id] = .saved(RemoteEndpointBinding(server),
                                        credentialID: server.credentialID,
                                        allowsCredentials: server.allowsUnencryptedCredentials)
        }
    }

    func allowsCredentials(for server: RemoteServer) -> Bool {
        guard server.allowsUnencryptedCredentials else { return false }
        lock.lock()
        defer { lock.unlock() }
        switch entries[server.id] {
        case nil: return true
        case let .saved(endpoint, credentialID, allowsCredentials):
            return allowsCredentials && credentialID == server.credentialID
                && (try? endpoint.require(server, credential: nil)) != nil
        case .deleted: return false
        }
    }
}
