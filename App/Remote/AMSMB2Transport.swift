#if canImport(AMSMB2)
import AMSMB2
import Foundation
import RemoteKit

actor AMSMB2Transport: SMBTransport {
    static let shared = AMSMB2Transport()

    private struct Key: Hashable {
        let host: String
        let port: Int
        let share: String
        let credential: RemoteCredential?
    }

    private enum Operation { case connect, list, read, stat }

    // Actor isolation alone does not prevent re-entry while a manager's async operation is in flight.
    private let operations = RemoteWorkLimiter(limit: 1)
    private var managers: [Key: SMB2Manager] = [:]
    private var recency: [Key] = []
    private let capacity = 8

    func contentsOfDirectory(at path: SMBPath, credential: RemoteCredential?) async throws -> [SMBDirectoryEntry] {
        try await withManager(path, credential: credential, operation: .list) { manager in
            let contents = try await manager.contentsOfDirectory(atPath: path.components.joined(separator: "/"))
            return contents.compactMap { attributes in
                guard let name = attributes[.nameKey] as? String, SMBPath.isValidComponent(name) else { return nil }
                return Self.entry(name: name, attributes: attributes)
            }
        }
    }

    func attributesOfItem(at path: SMBPath, credential: RemoteCredential?) async throws -> SMBDirectoryEntry {
        try await withManager(path, credential: credential, operation: .stat) { manager in
            let attributes = try await manager.attributesOfItem(atPath: path.components.joined(separator: "/"))
            return Self.entry(name: path.components.last ?? path.share, attributes: attributes)
        }
    }

    func read(_ path: SMBPath, offset: UInt64, length: Int, credential: RemoteCredential?) async throws -> Data {
        try Task.checkCancellation()
        guard length >= 0 else { throw RemoteLibraryError.invalidItem(path.description) }
        let limit = UInt64(Int64.max)
        guard length > 0, offset < limit else { return Data() }
        let end = offset + min(limit - offset, UInt64(length))
        return try await withManager(path, credential: credential, operation: .read) { manager in
            // Explicit progress disambiguates this async, bounded Data overload from the stream overload.
            try await manager.contents(atPath: path.components.joined(separator: "/"), range: offset..<end, progress: nil)
        }
    }

    private func withManager<T: Sendable>(
        _ path: SMBPath, credential: RemoteCredential?, operation: Operation,
        _ work: @Sendable (SMB2Manager) async throws -> T
    ) async throws -> T {
        let permit = try await operations.acquire()
        defer { withExtendedLifetime(permit) {} }
        let key = Key(host: path.host.lowercased(), port: path.effectivePort, share: path.share, credential: credential)
        for attempt in 0...1 {
            try Task.checkCancellation()
            var phase = Operation.connect
            do {
                let manager = try await connectedManager(key: key)
                try Task.checkCancellation()
                phase = operation
                let result = try await work(manager)
                try Task.checkCancellation()
                return result
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                let mapped = Self.map(error, phase: phase, key: key, path: path)
                guard case .connectionFailed = mapped else { throw mapped }
                await disconnect(key)
                if attempt == 1 { throw mapped }
            }
        }
        throw RemoteLibraryError.connectionFailed(.other)
    }

    private func connectedManager(key: Key) async throws -> SMB2Manager {
        recency.removeAll { $0 == key }
        if let existing = managers[key] {
            recency.append(key)
            return existing
        }
        if managers.count >= capacity, let oldest = recency.first { await disconnect(oldest) }

        var parts = URLComponents()
        parts.scheme = "smb"
        parts.host = key.host
        // libsmb2 uses 445 when omitted. Preserve an explicitly configured nonstandard port.
        if key.port != SMBPath.defaultPort { parts.port = key.port }
        let login = key.credential.map { value -> (domain: String, credential: URLCredential) in
            let components = value.username.split(separator: "\\", maxSplits: 1).map(String.init)
            let domain = components.count == 2 ? components[0] : ""
            let user = components.count == 2 ? components[1] : value.username
            return (domain, URLCredential(user: user, password: value.password, persistence: .none))
        }
        guard let url = parts.url,
              let manager = SMB2Manager(url: url, domain: login?.domain ?? "", credential: login?.credential)
        else { throw RemoteLibraryError.connectionFailed(.cannotFindHost) }
        try await manager.connectShare(name: key.share)
        managers[key] = manager
        recency.append(key)
        return manager
    }

    private func disconnect(_ key: Key) async {
        recency.removeAll { $0 == key }
        if let manager = managers.removeValue(forKey: key) { try? await manager.disconnectShare() }
    }

    private nonisolated static func entry<T>(name: String, attributes: [URLResourceKey: T]) -> SMBDirectoryEntry {
        let directory = attributes[.isDirectoryKey] as? Bool
            ?? ((attributes[.fileResourceTypeKey] as? URLFileResourceType) == .directory)
        let size = (attributes[.fileSizeKey] as? Int64).flatMap { UInt64(exactly: $0) }
        return .init(name: name, isDirectory: directory, byteCount: directory ? nil : size,
                     modifiedAt: attributes[.contentModificationDateKey] as? Date)
    }

    private nonisolated static func map(_ error: Error, phase: Operation, key: Key, path: SMBPath) -> RemoteLibraryError {
        if let remote = error as? RemoteLibraryError { return remote }
        let nsError = error as NSError
        guard nsError.domain == NSPOSIXErrorDomain, let raw = Int32(exactly: nsError.code),
              let code = POSIXErrorCode(rawValue: raw) else { return .connectionFailed(.other) }
        switch code {
        case .EACCES, .EAUTH, .ENEEDAUTH:
            return phase == .connect ? (key.credential == nil ? .authenticationRequired : .authenticationFailed) : .accessDenied
        case .EPERM: return .accessDenied
        case .ENOENT, .ENOTDIR:
            return phase == .list || phase == .connect ? .directoryNotFound(path.description) : .itemNotFound(path.description)
        case .EISDIR: return .itemIsDirectory(path.description)
        case .ETIMEDOUT: return .connectionFailed(.timedOut)
        case .ECONNREFUSED where phase == .connect:
            return SMBConnectFailure.refused(nsError, hasCredential: key.credential != nil)
        case .EHOSTUNREACH, .EHOSTDOWN, .ECONNREFUSED: return .connectionFailed(.cannotConnect)
        case .ENETDOWN, .ENETUNREACH: return .connectionFailed(.offline)
        case .ECONNABORTED, .ECONNRESET, .ENETRESET, .ENOLINK, .EPIPE: return .connectionFailed(.interrupted)
        default: return .connectionFailed(.other)
        }
    }
}
#endif
