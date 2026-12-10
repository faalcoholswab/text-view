import Foundation

extension URL {
    var remoteDiagnosticString: String {
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: true),
              let host = parts.host, !host.isEmpty else { return "<redacted>" }
        parts.password = nil
        parts.user = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? "<redacted>"
    }
}

extension String {
    var remoteDiagnosticKey: String {
        guard contains("://") || hasPrefix("//") else { return self }
        return URL(string: self)?.remoteDiagnosticString ?? "<redacted>"
    }
}

public struct RemoteHTTPRequest: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var method: String
    public var url: URL
    public private(set) var headerFields: [String: String]
    public var body: Data?
    // The local upload body must be replayable for authentication and 307/308 redirects.
    public var bodyFileURL: URL?
    public var timeout: TimeInterval

    public var description: String { "\(method) \(url.remoteDiagnosticString)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["method": method, "url": url.remoteDiagnosticString]) }

    public init(method: String = "GET", url: URL, headerFields: [String: String] = [:], body: Data? = nil,
                bodyFileURL: URL? = nil, timeout: TimeInterval = 30) {
        self.method = method
        self.url = url
        self.headerFields = Dictionary(headerFields.map { (Self.headerKey($0.key), $0.value) }, uniquingKeysWith: { $1 })
        self.body = body
        self.bodyFileURL = bodyFileURL
        self.timeout = timeout
    }

    public subscript(header name: String) -> String? {
        get { headerFields[Self.headerKey(name)] }
        set { headerFields[Self.headerKey(name)] = newValue }
    }

    private static func headerKey(_ name: String) -> String {
        guard name.utf8.allSatisfy({ $0 < 0x80 }) else { return name }
        return name.lowercased()
    }
}

public struct RemoteHTTPResponse: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let statusCode: Int
    public let url: URL
    public let headerFields: [String: String]

    public var description: String { "\(statusCode) \(url.remoteDiagnosticString)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["statusCode": statusCode, "url": url.remoteDiagnosticString]) }

    public init(statusCode: Int, url: URL, headerFields: [String: String]) {
        self.statusCode = statusCode
        self.url = url
        var fields: [String: String] = [:]
        for (name, value) in headerFields {
            let key = name.lowercased()
            if let existing = fields[key] { fields[key] = existing + ", " + value } else { fields[key] = value }
        }
        self.headerFields = fields
    }

    public subscript(header name: String) -> String? { headerFields[name.lowercased()] }
}

public struct RemoteHTTPStreamedResponse: Sendable {
    public let response: RemoteHTTPResponse
    // Finish only after the last byte; a mid-body drop throws RemoteLibraryError.connectionFailed.
    // Yield losslessly in chunks no larger than maxChunkBytes; pause reads when the bounded buffer fills.
    public let body: AsyncThrowingStream<Data, Error>

    public static let maxChunkBytes = 1024 * 1024

    public init(response: RemoteHTTPResponse, body: AsyncThrowingStream<Data, Error>) {
        self.response = response
        self.body = body
    }
}

public typealias RemoteUploadProgressHandler = @Sendable (UInt64, UInt64?) -> Void

// Return redirects to RemoteKit; never add credentials, cookies, or cached responses.
// Honor Cache-Control: no-store and keep those URLs out of diagnostics.
// Stop the request on task cancellation or early stream termination, including release without finishing.
// Throw CancellationError for cancellation and RemoteLibraryError.connectionFailed for network failure.
public protocol RemoteHTTPTransport: Sendable {
    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse
    func send(_ request: RemoteHTTPRequest, uploadProgress: RemoteUploadProgressHandler?) async throws -> RemoteHTTPStreamedResponse
}

extension RemoteHTTPTransport {
    public func send(
        _ request: RemoteHTTPRequest, uploadProgress: RemoteUploadProgressHandler?
    ) async throws -> RemoteHTTPStreamedResponse {
        try await send(request)
    }
}
