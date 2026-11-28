import ArchiveKit
import Foundation
import ReaderCore
import WebKit

enum EPUBUserFontURL {
    static let host = "__user_font__"

    static func url(for record: UserFontRecord, face: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = EPUBContentServer.scheme
        parts.host = host
        parts.path = "/\(record.fileName)"
        // A collection's CSS URL fragment selects the face by its PostScript name.
        if record.format == .trueTypeCollection { parts.fragment = face }
        return parts.url
    }

    static func fileName(in url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == EPUBContentServer.scheme, parts.percentEncodedHost == host,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil
        else { return nil }
        let path = parts.percentEncodedPath
        guard path.first == "/" else { return nil }
        let name = path.dropFirst()
        // Only a literal UUID.extension token. Never decode path characters or resolve a path.
        let components = name.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2, let id = UUID(uuidString: String(components[0])),
              id.uuidString.lowercased() == components[0],
              UserFontFormat(rawValue: String(components[1])) != nil else { return nil }
        return String(name)
    }

    static func mimeType(for format: UserFontFormat) -> String {
        switch format {
        case .trueType: return "font/ttf"
        case .openType: return "font/otf"
        case .trueTypeCollection: return "font/collection"
        }
    }
}

/// Serves `tv-epub:` requests from the open book off the main actor. Every task is answered on the
/// main actor and only while it is still registered: `stop` unregisters it, so a stopped task is
/// never called again.
@MainActor
final class EPUBSchemeHandler: NSObject, WKURLSchemeHandler {
    private nonisolated static let fontReads = EPUBByteBudget(capacity: UInt64(UserFontMetadata.maximumSizeBytes))
    private var server: EPUBContentServer?
    private var running: [ObjectIdentifier: Running] = [:]
    private var lastDocumentFailure: (url: URL, error: Error)?

    private struct Running {
        let id: UUID
        let task: WKURLSchemeTask
        let work: Task<Void, Never>
    }

    init(server: EPUBContentServer) {
        self.server = server
    }

    func documentFailure(for url: URL) -> Error? {
        guard let lastDocumentFailure, lastDocumentFailure.url == url else { return nil }
        return lastDocumentFailure.error
    }

    func clearDocumentFailure() {
        lastDocumentFailure = nil
    }

    func close() {
        server = nil
        for entry in running.values { entry.work.cancel() }
        running.removeAll()
        lastDocumentFailure = nil
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let server, let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let key = ObjectIdentifier(urlSchemeTask)
        let id = UUID()
        let isDocument = urlSchemeTask.request.mainDocumentURL == url
        let userFont: RegisteredUserFontFile?
        if url.host?.lowercased() == EPUBUserFontURL.host {
            guard !isDocument, urlSchemeTask.request.httpMethod == "GET",
                  let fileName = EPUBUserFontURL.fileName(in: url),
                  let file = UserFontManager.shared.registeredFile(named: fileName),
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.fragment.map({ file.record.format == .trueTypeCollection && file.record.postScriptNames.contains($0) }) ?? true
            else {
                urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            userFont = file
        } else {
            userFont = nil
        }
        let work = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<EPUBServedResource, Error>
            do {
                if let userFont {
                    let reservation = try await Self.fontReads.reserve(UInt64(userFont.record.sizeBytes))
                    let bytes = try userFont.read()
                    result = .success(EPUBServedResource(
                        data: bytes, mimeType: EPUBUserFontURL.mimeType(for: userFont.record.format),
                        charset: nil, reservation: reservation
                    ))
                } else {
                    result = .success(try await server.serve(url))
                }
            } catch {
                result = .failure(error)
            }
            await self?.finish(key, id: id, url: url, isDocument: isDocument, userFont: userFont, result: result)
            // Delivered, failed or stopped: WebKit has taken its copy of the bytes, if any.
            if case let .success(served) = result { served.reservation?.release() }
        }
        running[key] = Running(id: id, task: urlSchemeTask, work: work)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        running.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.work.cancel()
    }

    private func finish(
        _ key: ObjectIdentifier, id: UUID, url: URL, isDocument: Bool, userFont: RegisteredUserFontFile?,
        result: Result<EPUBServedResource, Error>
    ) {
        // A stopped task was unregistered; a reused identifier belongs to a newer task with another id.
        guard let entry = running[key], entry.id == id else { return }
        running[key] = nil
        let task = entry.task
        switch result {
        case let .success(served):
            var headers = [
                "Content-Type": served.contentType,
                "Content-Length": String(served.data.count),
                "Content-Security-Policy": EPUBContentServer.contentSecurityPolicy,
                "X-Content-Type-Options": "nosniff",
                "Cache-Control": "no-store",
            ]
            if let userFont {
                guard UserFontManager.shared.registeredFile(named: userFont.record.fileName) != nil else {
                    task.didFailWithError(URLError(.resourceUnavailable))
                    return
                }
                // The sandboxed chapter and font have different hosts (WebKit may serialize the
                // chapter's origin as "null"). Only this allowlisted font response needs CORS.
                headers["Access-Control-Allow-Origin"] = "*"
            }
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
                task.didFailWithError(URLError(.cannotParseResponse))
                return
            }
            task.didReceive(response)
            task.didReceive(served.data)
            task.didFinish()
        case let .failure(error):
            if isDocument { lastDocumentFailure = (url, error) }
            task.didFailWithError(error)
        }
    }
}
