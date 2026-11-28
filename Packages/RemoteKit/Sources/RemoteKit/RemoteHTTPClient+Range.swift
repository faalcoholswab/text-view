import Foundation
import ReaderCore

extension RemoteHTTPClient {
    struct RangeVersion: Sendable {
        let url: URL
        let byteCount: UInt64
        let validator: Validator

        enum Validator: Sendable {
            case strongTag(String)
            case lastModified(String, weakTag: String?)

            init?(_ response: RemoteHTTPResponse) {
                if let tag = RemoteHTTPClient.strongETag(response) {
                    self = .strongTag(tag)
                } else if let date = Self.strongLastModified(response) {
                    self = .lastModified(date, weakTag: RemoteHTTPClient.entityTag(response[header: "etag"]))
                } else {
                    return nil
                }
            }

            func matches(_ response: RemoteHTTPResponse) -> Bool {
                switch self {
                case let .strongTag(tag):
                    return RemoteHTTPClient.strongETag(response)?.utf8.elementsEqual(tag.utf8) == true
                case let .lastModified(date, weakTag):
                    if let weakTag {
                        let current = RemoteHTTPClient.entityTag(response[header: "etag"])
                        guard current?.utf8.elementsEqual(weakTag.utf8) == true else { return false }
                    }
                    return Self.strongLastModified(response) == date
                }
            }

            private static func strongLastModified(_ response: RemoteHTTPResponse) -> String? {
                guard let modified = response[header: "last-modified"]?.trimmingCharacters(in: .whitespaces),
                      let date = response[header: "date"]?.trimmingCharacters(in: .whitespaces) else { return nil }
                let parser = HTTPDateParser()
                guard let modifiedAt = parser.strictDate(from: modified), let sentAt = parser.strictDate(from: date),
                      sentAt.timeIntervalSince(modifiedAt) >= 1 else { return nil }
                return modified
            }
        }

        init(_ response: RemoteHTTPResponse, byteCount: UInt64) throws {
            guard let validator = Validator(response) else { throw RemoteRangeError.rangeNotSupported }
            self.url = response.url
            self.byteCount = byteCount
            self.validator = validator
        }
    }

    func sendRange(_ input: RemoteHTTPRequest, using request: RemoteRangeRequest,
                   on server: RemoteServer) async throws -> RemoteHTTPStreamedResponse {
        let origin = Self.requestOrigin(input.url)
        let authorization = request.request[header: "authorization"]
        let bearerToken = authorization.flatMap { value -> String? in
            guard value.lowercased().hasPrefix("bearer ") else { return nil }
            let token = value.dropFirst(7)
            guard !token.isEmpty, !token.contains(where: \.isWhitespace) else { return nil }
            return String(token)
        }
        return try await send(input, on: server, bearerToken: bearerToken, allowsRedirect: { url in
            Self.requestOrigin(url) == origin && request.allowsRedirect(url)
        })
    }

    static func fetchRange(
        _ request: RemoteHTTPRequest, item: RemoteItem.ID,
        from start: UInt64, through end: UInt64, version: RangeVersion? = nil,
        send: (RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse
    ) async throws -> (RangeVersion, Data) {
        // Send the original scoped URL on every read. The backend owns redirects, and we
        // compare the final response URL against the original representation after each send.
        var input = RemoteHTTPRequest(url: request.url, timeout: request.timeout)
        input[header: "accept"] = request[header: "accept"]
        input[header: "range"] = "bytes=\(start)-\(end)"
        input[header: "accept-encoding"] = "identity"
        if let version, case let .strongTag(tag) = version.validator { input[header: "if-match"] = tag }
        let streamed = try await send(input)
        let response = streamed.response
        do {
            if let version {
                if [200, 404, 410, 412, 416].contains(response.statusCode) { throw RemoteRangeError.representationChanged }
                if response.statusCode == 206, response.url != version.url || !version.validator.matches(response) {
                    throw RemoteRangeError.representationChanged
                }
            }
            if response.statusCode == 200 { throw RemoteRangeError.rangeNotSupported }
            if response.statusCode == 416, let header = response[header: "content-range"],
               header.lowercased().hasPrefix("bytes */"), Self.decimal(String(header.dropFirst(8))) == 0 {
                let empty = try RangeVersion(response, byteCount: 0)
                await streamed.cancelBody()
                return (empty, Data())
            }
            try Self.check(response, accept: [206], notFound: .itemNotFound(item.key.remoteDiagnosticKey))
            guard let range = RemoteContentRange(response[header: "content-range"]), let size = range.complete else {
                throw RemoteLibraryError.invalidResponse
            }
            if let version, size != version.byteCount { throw RemoteRangeError.representationChanged }
            let snapshot = try version ?? RangeVersion(response, byteCount: size)
            let encoding = response[header: "content-encoding"]?.trimmingCharacters(in: .whitespaces).lowercased()
            guard range.first == start, range.last == min(end, size - 1),
                  encoding == nil || encoding == "identity",
                  let count = Int(exactly: range.last - range.first + 1),
                  try Self.contentLength(response).map({ $0 == UInt64(count) }) ?? true else {
                throw RemoteLibraryError.invalidResponse
            }
            var bytes = Data()
            bytes.reserveCapacity(count)
            for try await chunk in streamed.body {
                try Task.checkCancellation()
                try Self.checkChunk(chunk)
                guard chunk.count <= count - bytes.count else { throw RemoteLibraryError.invalidResponse }
                bytes.append(chunk)
            }
            try Task.checkCancellation()
            guard bytes.count == count else { throw RemoteLibraryError.invalidResponse }
            return (snapshot, bytes)
        } catch {
            await streamed.cancelBody()
            if error is RemoteRangeError { throw error }
            throw Self.normalize(error)
        }
    }
}
