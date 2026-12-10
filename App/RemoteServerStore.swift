import Foundation
import Observation
import OSLog
import ReaderCore
import RemoteKit
import UIKit

@MainActor
@Observable
final class RemoteServerStore {
    private static let logger = Logger(subsystem: "com.local.textview", category: "remote-settings")

    private(set) var servers: [RemoteServer] = []
    private(set) var loadError: String?
    var webDAVServers: [RemoteServer] { servers.filter { $0.kind == .webDAV } }

    @ObservationIgnored private let operations = RemoteWorkLimiter(limit: 1)
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var needsOrphanCleanup = true
    @ObservationIgnored private var activationObserver: ActivationObserver?
    @ObservationIgnored private var clients: [RemoteServer: CachedClient] = [:]

    private struct CachedClient {
        let credential: RemoteCredential?
        let library: any RemoteLibrary
    }

    init() {
        activationObserver = ActivationObserver { [weak self] in
            Task { @MainActor in await self?.loadIfNeeded() }
        }
        Task { [weak self] in await self?.loadIfNeeded() }
    }

    private final class ActivationObserver {
        private let token: NSObjectProtocol

        @MainActor
        init(_ onActivation: @escaping @Sendable () -> Void) {
            token = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
            ) { _ in onActivation() }
        }

        deinit { NotificationCenter.default.removeObserver(token) }
    }

    func loadIfNeeded() async {
        do {
            let permit = try await operations.acquire()
            defer { withExtendedLifetime(permit) {} }
            try await load()
        } catch {
        }
    }

    @discardableResult
    func save(
        id: UUID?, name: String, kind: RemoteServer.Kind, endpoint: URL, credential: RemoteCredential?,
        allowsUnencryptedCredentials: Bool
    ) async throws -> RemoteServer {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw StoreError.emptyName }
        // Replacing with a new credential ID keeps the old credential usable if the JSON write fails.
        let updated = try RemoteServer(
            id: id ?? UUID(), name: name, kind: kind, endpoint: endpoint,
            credentialID: credential == nil ? nil : UUID(),
            allowsUnencryptedCredentials: allowsUnencryptedCredentials
        )
        let permit = try await operations.acquire()
        defer { withExtendedLifetime(permit) {} }
        try await load()
        guard RemoteLibraryCapabilities.supports(kind) || servers.contains(where: { $0.id == id && $0.kind == kind }) else {
            throw RemoteLibraryError.unsupportedBackend(kind)
        }
        var next = servers
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }) else { throw RemoteLibraryError.unknownServer(id) }
            next[index] = updated
        } else {
            next.append(updated)
        }
        let newItem = updated.credentialID.flatMap { id in credential.map { (id, $0) } }
        try await persist(next, newItem: newItem)
        return updated
    }

    func delete(_ server: RemoteServer) async throws {
        let permit = try await operations.acquire()
        defer { withExtendedLifetime(permit) {} }
        try await load()
        let next = servers.filter { $0.id != server.id }
        guard next.count != servers.count else { return }
        try await persist(next, newItem: nil)
    }

    func credential(for server: RemoteServer) async throws -> RemoteCredential? {
        let permit = try await operations.acquire()
        defer { withExtendedLifetime(permit) {} }
        try Task.checkCancellation()
        guard let id = server.credentialID else { return nil }
        let value = try await Task.detached(priority: .utility) { try RemoteCredentialStore.read(id) }.value
        try Task.checkCancellation()
        return value
    }

    func makeLibrary(for server: RemoteServer) async throws -> any RemoteLibrary {
        let credential = try await credential(for: server)
        try Task.checkCancellation()
        if let cached = clients[server], cached.credential == credential { return cached.library }
        let library = try makeLibrary(for: server, credential: credential)
        if clients.count >= 8, clients[server] == nil, let oldest = clients.keys.first { clients[oldest] = nil }
        clients[server] = CachedClient(credential: credential, library: library)
        return library
    }

    func makeLibrary(for server: RemoteServer, credential: RemoteCredential?) throws -> any RemoteLibrary {
        guard RemoteLibraryCapabilities.supports(server.kind) else {
            throw RemoteLibraryError.unsupportedBackend(server.kind)
        }
        return RemoteLibraryFactory.make(for: server, credential: credential, transport: URLSessionRemoteTransport.shared,
                                         smbTransport: RemoteLibraryCapabilities.smbTransport)
    }

    // Reuse the client across progress syncs so Kavita retains its bearer token.
    nonisolated static func progressServer(for origin: RemoteOriginStore.Origin)
        throws -> (RemoteServer, RemoteCredential?) {
        guard let server = try readFile().first(where: { origin.matches($0) }) else {
            throw RemoteLibraryError.unknownServer(origin.item.serverID)
        }
        let credential: RemoteCredential?
        if let credentialID = server.credentialID {
            guard let stored = try RemoteCredentialStore.read(credentialID) else {
                throw RemoteLibraryError.authenticationFailed
            }
            credential = stored
        } else {
            credential = nil
        }
        return (server, credential)
    }

    private func load() async throws {
        try Task.checkCancellation()
        if !didLoad {
            do {
                servers = try await Task.detached(priority: .utility) { try Self.readFile() }.value
                didLoad = true
                loadError = nil
            } catch {
                loadError = RemoteErrorText.message(for: error)
                throw error
            }
        }
        try Task.checkCancellation()
        if needsOrphanCleanup {
            let retained = Set(servers.compactMap(\.credentialID))
            do {
                try await Task.detached(priority: .utility) {
                    try RemoteCredentialStore.removeUnreferenced(keeping: retained)
                }.value
                needsOrphanCleanup = false
            } catch {
                Self.logger.notice("Remote credential cleanup deferred.")
            }
        }
    }

    private func persist(_ next: [RemoteServer], newItem: (UUID, RemoteCredential)?) async throws {
        try Task.checkCancellation()
        let obsolete = Set(servers.compactMap(\.credentialID)).subtracting(next.compactMap(\.credentialID))
        let removed = Set(servers.map(\.id)).subtracting(next.map(\.id))
        let cleanupPending: Bool
        do {
            // Once started, finish the transaction even if the editor task is cancelled.
            cleanupPending = try await Task.detached(priority: .utility) {
                if let (id, credential) = newItem { try RemoteCredentialStore.save(credential, for: id) }
                do {
                    try Self.writeFile(next)
                } catch {
                    if let (id, _) = newItem { try? RemoteCredentialStore.delete(id) }
                    throw error
                }
                RemoteHTTPConsent.shared.recordSavedServers(next, removing: removed)
                var cleanupPending = false
                for id in obsolete {
                    do { try RemoteCredentialStore.delete(id) }
                    catch { cleanupPending = true }
                }
                return cleanupPending
            }.value
        } catch {
            needsOrphanCleanup = true
            throw error
        }
        servers = next
        let configured = Set(next)
        clients = clients.filter { configured.contains($0.key) }
        if cleanupPending {
            needsOrphanCleanup = true
            Self.logger.notice("Remote credential cleanup deferred.")
        }
    }

    enum StoreError: LocalizedError {
        case emptyName, unsupportedVersion, unreadable, couldNotSave

        var errorDescription: String? {
            switch self {
            case .emptyName: return String(localized: "서버 이름을 입력해 주세요.")
            case .unsupportedVersion: return String(localized: "이 앱에서 지원하지 않는 서버 설정 버전이에요. 앱을 업데이트해 주세요.")
            case .unreadable: return String(localized: "서버 설정을 읽을 수 없어요. 기존 설정은 변경하지 않았어요.")
            case .couldNotSave: return String(localized: "서버 설정을 저장하지 못했어요. 기기의 여유 공간을 확인해 주세요.")
            }
        }
    }

    private struct SettingsFile: Codable {
        let version: Int
        let servers: [RemoteServer]
    }

    private nonisolated static func fileURL(createDirectory: Bool) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: createDirectory)
            .appendingPathComponent("remote-servers.json")
    }

    private nonisolated static func readFile() throws -> [RemoteServer] {
        struct Header: Decodable { let version: Int }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL(createDirectory: false))
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return []
        } catch {
            throw StoreError.unreadable
        }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { throw StoreError.unreadable }
        guard header.version == 1 else { throw StoreError.unsupportedVersion }
        guard let contents = try? decoder.decode(SettingsFile.self, from: data),
              Set(contents.servers.map(\.id)).count == contents.servers.count else { throw StoreError.unreadable }
        return contents.servers
    }

    private nonisolated static func writeFile(_ servers: [RemoteServer]) throws {
        do {
            let data = try JSONEncoder().encode(SettingsFile(version: 1, servers: servers))
            try data.write(to: fileURL(createDirectory: true),
                           options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw StoreError.couldNotSave
        }
    }
}
