import Foundation

extension URL {
    /// Userinfo, queries and fragments can contain credentials.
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
    /// An invalid backend key can itself be an absolute URL supplied by a caller.
    var remoteDiagnosticKey: String {
        guard contains("://") || hasPrefix("//") else { return self }
        return URL(string: self)?.remoteDiagnosticString ?? "<redacted>"
    }
}

public struct RemoteHTTPRequest: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var method: String
    public var url: URL
    /// Header names are stored lowercased; use the subscript to read and write them.
    public private(set) var headerFields: [String: String]
    public var body: Data?
    /// Replayable local file body for streaming uploads that may retry on auth challenges or 307/308 redirects.
    public var bodyFileURL: URL?
    public var timeout: TimeInterval

    public var description: String { "\(method) \(url.remoteDiagnosticString)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["method": method, "url": url.remoteDiagnosticString]) }

    public init(method: String = "GET", url: URL, headerFields: [String: String] = [:], body: Data? = nil,
                bodyFileURL: URL? = nil, timeout: TimeInterval = 30) {
        self.method = method
        self.url = url
        self.headerFields = Dictionary(headerFields.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        self.body = body
        self.bodyFileURL = bodyFileURL
        self.timeout = timeout
    }

    public subscript(header name: String) -> String? {
        get { headerFields[name.lowercased()] }
        set { headerFields[name.lowercased()] = newValue }
    }
}

public struct RemoteHTTPResponse: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let statusCode: Int
    /// The URL this response came from (the request URL; transports never follow redirects).
    public let url: URL
    /// Header names are lowercased. Repeated headers are joined with ", " (RFC 9110 §5.3).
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
    /// Body chunks in order. Finishes after the last byte; throws `RemoteLibraryError.connectionFailed(.interrupted)`
    /// (or another `connectionFailed`) if the connection drops mid-body.
    ///
    /// The stream must be lossless (never a dropping buffering policy) and bounded: each chunk is at most
    /// `maxChunkBytes`, and the transport buffers at most a few chunks ahead of the consumer and stops reading from the network until the consumer catches
    /// up. When the stream terminates without finishing (`onTermination` reports `.cancelled`: the consumer
    /// task is cancelled or RemoteKit discards a body it will not read), the transport cancels the request.
    public let body: AsyncThrowingStream<Data, Error>

    /// The largest chunk a transport may yield (1 MiB). RemoteKit fails a body with a larger chunk with
    /// `RemoteLibraryError.invalidResponse` and cancels it.
    public static let maxChunkBytes = 1024 * 1024

    public init(response: RemoteHTTPResponse, body: AsyncThrowingStream<Data, Error>) {
        self.response = response
        self.body = body
    }
}

public typealias RemoteUploadProgressHandler = @Sendable (UInt64, UInt64?) -> Void

/// One HTTP exchange. RemoteKit owns authentication, redirects, size limits, and resume; a transport only
/// moves bytes. Implementations must:
/// - never follow redirects (return the 3xx response as is), so RemoteKit can strip credentials;
/// - never add credentials, cookies, or cached responses of their own;
/// - honor request `Cache-Control: no-store` and keep those URLs out of diagnostics;
/// - deliver the body losslessly with bounded buffering and backpressure (a small, fixed number of chunks,
///   each at most `RemoteHTTPStreamedResponse.maxChunkBytes`);
/// - stop the network request when the body stream is terminated early (cancelled, or released unfinished)
///   or the calling task is cancelled; RemoteKit terminates every body it stops reading (redirects,
///   challenges, error statuses, oversized or mismatched responses);
/// - throw `CancellationError` on cancellation and `RemoteLibraryError.connectionFailed` for network failures.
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
