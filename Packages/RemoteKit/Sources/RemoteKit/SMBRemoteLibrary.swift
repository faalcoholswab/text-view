import Foundation
import ReaderCore

public struct SMBPath: Sendable, Hashable, CustomStringConvertible {
    public static let defaultPort = 445

    public let host: String
    public let port: Int?
    public let share: String
    public let components: [String]

    public init(host: String, port: Int? = nil, share: String, components: [String] = []) throws {
        guard !host.isEmpty, Self.isValidComponent(share), components.allSatisfy(Self.isValidComponent) else {
            throw RemoteLibraryError.invalidItem(share.remoteDiagnosticKey)
        }
        self.host = host
        self.port = port
        self.share = share
        self.components = components
    }

    public init(url: URL) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme?.lowercased() == "smb",
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              let host = parts.host, !host.isEmpty,
              let segments = RemotePath.segments(percentEncodedPath: parts.percentEncodedPath),
              let share = segments.first
        else { throw RemoteLibraryError.invalidItem(url.remoteDiagnosticString) }
        try self.init(host: host, port: parts.port, share: share, components: Array(segments.dropFirst()))
    }

    public static func isValidComponent(_ name: String) -> Bool {
        RemotePath.isSafeName(name) && !name.contains("\\")
    }

    public var effectivePort: Int { port ?? Self.defaultPort }

    public var description: String {
        let portText = port.map { ":\($0)" } ?? ""
        return "smb://\(host)\(portText)" + RemotePath.key([share] + components, isDirectory: false)
    }
}

public struct SMBDirectoryEntry: Sendable, Hashable {
    public var name: String
    public var isDirectory: Bool
    public var byteCount: UInt64?
    public var modifiedAt: Date?

    public init(name: String, isDirectory: Bool, byteCount: UInt64? = nil, modifiedAt: Date? = nil) {
        self.name = name
        self.isDirectory = isDirectory
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
    }
}

public enum SMBConnectFailure {
    // AMSMB2 4.0.3 keeps the libsmb2 login diagnostic in NSLocalizedDescriptionKey; errno also covers TCP refusal.
    public static func refused(_ error: NSError, hasCredential: Bool) -> RemoteLibraryError {
        let diagnostic = error.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
        if diagnostic.lowercased().contains("session setup failed with (0xc000006d) status_logon_failure") {
            return hasCredential ? .authenticationFailed : .authenticationRequired
        }
        return .connectionFailed(.cannotConnect)
    }
}

// Throw CancellationError on cancellation; distinguish login, permission, connection, and path failures with RemoteLibraryError.
public protocol SMBTransport: Sendable {
    func contentsOfDirectory(at path: SMBPath, credential: RemoteCredential?) async throws -> [SMBDirectoryEntry]

    // Return short data only at EOF and empty data at or beyond EOF.
    func read(_ path: SMBPath, offset: UInt64, length: Int, credential: RemoteCredential?) async throws -> Data

    func attributesOfItem(at path: SMBPath, credential: RemoteCredential?) async throws -> SMBDirectoryEntry
}

extension SMBTransport {
    public func attributesOfItem(at path: SMBPath, credential: RemoteCredential?) async throws -> SMBDirectoryEntry {
        guard let name = path.components.last else { throw RemoteLibraryError.itemIsDirectory(path.description) }
        let parent = try SMBPath(host: path.host, port: path.port, share: path.share,
                                 components: Array(path.components.dropLast()))
        guard let entry = try await contentsOfDirectory(at: parent, credential: credential)
            .first(where: { $0.name == name }) else {
            throw RemoteLibraryError.itemNotFound(path.description)
        }
        return entry
    }
}

public struct SMBRemoteLibrary: RemoteLibrary {
    static let readChunkSize = 256 * 1024

    private let transport: (any SMBTransport)?
    private let credential: RemoteCredential?
    private let binding: RemoteEndpointBinding

    public init(transport: (any SMBTransport)? = nil, credential: RemoteCredential? = nil) {
        self.init(for: nil, transport: transport, credential: credential)
    }

    public init(for server: RemoteServer?, transport: (any SMBTransport)? = nil, credential: RemoteCredential? = nil) {
        self.transport = transport
        self.credential = credential
        binding = RemoteEndpointBinding(server)
    }

    public func list(_ directory: RemoteItem.ID?, on server: RemoteServer) async throws -> RemoteListing {
        let (transport, root) = try prepare(server)
        var segments = root.segments
        if let directory {
            try directory.requireServer(server)
            segments = try resolve(directory.key, root: segments)
            guard directory.key.hasSuffix("/") else { throw RemoteLibraryError.invalidItem(directory.key) }
        }
        let path = try SMBPath(host: root.path.host, port: root.path.port, share: segments[0],
                               components: Array(segments.dropFirst()))
        try Task.checkCancellation()
        let entries = try await transport.contentsOfDirectory(at: path, credential: credential)
        try Task.checkCancellation()
        var seen = Set<String>()
        var items: [RemoteItem] = []
        for entry in entries where SMBPath.isValidComponent(entry.name) && !entry.name.hasPrefix(".") {
            let key = RemotePath.key(segments + [entry.name], isDirectory: entry.isDirectory)
            guard seen.insert(key).inserted else { continue }
            items.append(RemoteItem(
                id: .init(serverID: server.id, key: key), name: entry.name, isDirectory: entry.isDirectory,
                byteCount: entry.isDirectory ? nil : entry.byteCount, modifiedAt: entry.modifiedAt,
                fileExtension: entry.isDirectory ? nil : RemotePath.fileExtension(of: entry.name)
            ))
        }
        return RemoteListing(title: segments.count > root.segments.count ? segments.last : nil, items: RemotePath.sorted(items))
    }

    public func search(_ query: String, using search: RemoteItem.ID, on server: RemoteServer) async throws -> RemoteListing {
        _ = try prepare(server)
        try search.requireServer(server)
        throw RemoteLibraryError.searchUnavailable
    }

    public func download(_ item: RemoteItem.ID, from server: RemoteServer, to temporaryFileURL: URL,
                         maxBytes: UInt64, progress: RemoteDownloadProgressHandler?) async throws {
        let (transport, root) = try prepare(server)
        try item.requireServer(server)
        let segments = try resolve(item.key, root: root.segments)
        if item.key.hasSuffix("/") || segments.count < 2 { throw RemoteLibraryError.itemIsDirectory(item.key) }
        let path = try SMBPath(host: root.path.host, port: root.path.port, share: segments[0],
                               components: Array(segments.dropFirst()))
        let credential = credential
        try await RemoteFileSink.write(to: temporaryFileURL, maxBytes: maxBytes) { sink in
            while true {
                try Task.checkCancellation()
                let chunk = try await transport.read(path, offset: sink.written, length: Self.readChunkSize,
                                                     credential: credential)
                guard chunk.count <= Self.readChunkSize else { throw RemoteLibraryError.invalidResponse }
                if chunk.isEmpty { return }
                try sink.append(chunk)
                progress?(RemoteDownloadProgress(receivedBytes: sink.written, expectedBytes: nil))
            }
        }
    }

    private func prepare(_ server: RemoteServer) throws -> (any SMBTransport, (path: SMBPath, segments: [String])) {
        guard let transport else { throw RemoteLibraryError.unsupportedBackend(.smb) }
        guard server.kind == .smb else { throw RemoteLibraryError.unsupportedBackend(server.kind) }
        try binding.require(server, credential: credential)
        let root = try SMBPath(url: server.endpoint)
        return (transport, (root, [root.share] + root.components))
    }

    private func resolve(_ key: String, root: [String]) throws -> [String] {
        guard key.hasPrefix("/"), let segments = RemotePath.segments(percentEncodedPath: key), !segments.isEmpty,
              segments.allSatisfy(SMBPath.isValidComponent),
              RemotePath.key(segments, isDirectory: key.hasSuffix("/")) == key, RemotePath.hasPrefix(segments, root)
        else { throw RemoteLibraryError.invalidItem(key.remoteDiagnosticKey) }
        return segments
    }
}

public enum RemoteLibraryFactory {
    public static func make(for server: RemoteServer, credential: RemoteCredential?,
                            transport: any RemoteHTTPTransport,
                            smbTransport: (any SMBTransport)? = nil) -> any RemoteLibrary {
        let configured = RemoteHTTPClient.ConfiguredTransport(underlying: transport, binding: RemoteEndpointBinding(server))
        switch server.kind {
        case .webDAV: return WebDAVClient(transport: configured, credential: credential)
        case .opds: return OPDSClient(transport: configured, credential: credential)
        case .smb: return SMBRemoteLibrary(for: server, transport: smbTransport, credential: credential)
        case .komga: return KomgaClient(transport: configured, credential: credential)
        case .kavita: return KavitaClient(for: server, transport: transport, credential: credential)
        }
    }
}
