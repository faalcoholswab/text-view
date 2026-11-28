import Foundation
import ReaderCore

/// Live restrictions on HTTP consent for saved servers. An unregistered server uses its own
/// snapshot; a registered server must also match the current saved endpoint and consent.
public final class RemoteHTTPConsent: @unchecked Sendable {
    public static let shared = RemoteHTTPConsent()

    private enum Entry {
        case saved(RemoteEndpointBinding, allowsCredentials: Bool)
        case deleted
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    private init() {}

    /// Publish a successful settings write before returning it to callers. Keep deletion markers
    /// so an active session cannot fall back to the consent on a deleted server's snapshot.
    public func recordSavedServers(_ servers: [RemoteServer], removing removedIDs: Set<UUID>) {
        lock.lock()
        defer { lock.unlock() }
        for id in removedIDs { entries[id] = .deleted }
        for server in servers {
            entries[server.id] = .saved(RemoteEndpointBinding(server),
                                        allowsCredentials: server.allowsUnencryptedCredentials)
        }
    }

    func allowsCredentials(for server: RemoteServer) -> Bool {
        guard server.allowsUnencryptedCredentials else { return false }
        lock.lock()
        defer { lock.unlock() }
        switch entries[server.id] {
        case nil: return true
        case let .saved(endpoint, allowsCredentials):
            return allowsCredentials && (try? endpoint.require(server, credential: nil)) != nil
        case .deleted: return false
        }
    }
}
