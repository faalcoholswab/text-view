import Foundation

public struct UploadPolicy: Sendable, Hashable {
    public static let maxFileNameUTF8Bytes = 255
    public let allowedExtensions: Set<String>
    public let maxBytes: UInt64

    public init(allowedExtensions: Set<String>, maxBytes: UInt64) {
        self.allowedExtensions = Set(allowedExtensions.map { entry in
            let suffix = entry.hasPrefix(".") ? String(entry.dropFirst()) : entry
            return suffix.lowercased()
        }.filter { !$0.isEmpty })
        self.maxBytes = maxBytes
    }

    /// Checks the final parsed basename and byte count, not the payload's type
    /// or contents. The receiver generates its own storage name; the supplied
    /// basename is display-only and must never be used as a storage path.
    public func accepts(fileName: String, sizeBytes: UInt64) -> Bool {
        let name = fileName.utf8
        guard sizeBytes <= maxBytes,
              !name.isEmpty, name.count <= Self.maxFileNameUTF8Bytes,
              !name.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == 0x2F || $0 == 0x5C }),
              let dot = name.lastIndex(of: 0x2E), dot != name.startIndex else {
            return false
        }
        let suffix = String(decoding: name[name.index(after: dot)...], as: UTF8.self).lowercased()
        return allowedExtensions.contains(suffix)
    }
}

public enum TransferServerState: Sendable, Hashable {
    case stopped
    case listening(address: URL)
}

public protocol WiFiTransferServer: Sendable {
    var state: TransferServerState { get async }
    var uploadPolicy: UploadPolicy { get }
    /// Repeated start while listening is a no-op; only one start may be pending.
    func start() async throws
    /// Idempotent. Invalidates pending startup so it cannot publish `.listening`.
    /// Returns after the listener and all active uploads have been closed.
    func stop() async
}

public enum TransferServerError: Error, Equatable, Sendable {
    case notImplemented
    case startInProgress
    case startInvalidated
}

/// The public placeholder initializer never opens sockets or reports a listening address.
public actor UnimplementedWiFiTransferServer: WiFiTransferServer {
    public private(set) var state: TransferServerState = .stopped
    public nonisolated let uploadPolicy: UploadPolicy
    private let prepareAddress: @Sendable () async throws -> URL
    private var pendingGeneration: UUID?

    public init(uploadPolicy: UploadPolicy) {
        self.uploadPolicy = uploadPolicy
        self.prepareAddress = { throw TransferServerError.notImplemented }
    }

    /// Simulates address readiness without creating a listener or receiving uploads.
    init(uploadPolicy: UploadPolicy, prepareAddress: @escaping @Sendable () async throws -> URL) {
        self.uploadPolicy = uploadPolicy
        self.prepareAddress = prepareAddress
    }

    public func start() async throws {
        guard state == .stopped else { return }
        guard pendingGeneration == nil else { throw TransferServerError.startInProgress }
        let generation = UUID()
        pendingGeneration = generation
        defer {
            if pendingGeneration == generation { pendingGeneration = nil }
        }

        let prepared: Result<URL, Error>
        do {
            prepared = .success(try await prepareAddress())
        } catch {
            prepared = .failure(error)
        }
        guard pendingGeneration == generation else { throw TransferServerError.startInvalidated }
        try Task.checkCancellation()
        state = .listening(address: try prepared.get())
    }

    public func stop() async {
        pendingGeneration = nil
        state = .stopped
    }
}
