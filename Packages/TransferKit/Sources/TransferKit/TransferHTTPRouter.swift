import Foundation

public protocol TransferConnection: AnyObject, Sendable {
    /// Returns up to maximumLength bytes; nil when the peer closed. Throws on transport failure/cancel.
    func receive(maximumLength: Int) async throws -> Data?
    func send(_ data: Data) async throws
    /// Close the transport and unblock pending I/O. Safe to call repeatedly and concurrently.
    func cancel()
    /// Peer IP address string (no port), or nil when unknown.
    var remoteHost: String? { get }
}

extension TransferConnection {
    public var remoteHost: String? { nil }
}

public struct TransferUploadedFile: Sendable, Hashable {
    public let fileURL: URL
    public let originalFileName: String
    public let byteCount: UInt64

    public init(fileURL: URL, originalFileName: String, byteCount: UInt64) {
        self.fileURL = fileURL
        self.originalFileName = originalFileName
        self.byteCount = byteCount
    }
}

public enum TransferUploadOutcome: Sendable, Equatable {
    case accepted(message: String)
    case rejected(message: String)
}

public final class TransferHTTPRouter: Sendable {
    public enum ReadActivity: Sendable, Equatable {
        case authenticatedRead
        case downloadStarted
        case downloadCompleted
    }

    private let auth: TransferSessionAuth
    private let policy: UploadPolicy
    private let limits: TransferHTTPLimits
    private let temporaryDirectory: URL
    private let isAllowedHost: (@Sendable (String) -> Bool)?
    private let library: TransferLibraryProvider?
    private let downloadRegistry: TransferDownloadRegistry
    private let handleUpload: @Sendable (TransferUploadedFile) async -> TransferUploadOutcome

    public init(
        auth: TransferSessionAuth,
        policy: UploadPolicy,
        limits: TransferHTTPLimits = .standard,
        temporaryDirectory: URL,
        isAllowedHost: (@Sendable (String) -> Bool)? = nil,
        library: TransferLibraryProvider? = nil,
        downloadRegistry: TransferDownloadRegistry = TransferDownloadRegistry(),
        handleUpload: @escaping @Sendable (TransferUploadedFile) async -> TransferUploadOutcome
    ) {
        self.auth = auth
        self.policy = policy
        self.limits = limits
        self.temporaryDirectory = temporaryDirectory
        self.isAllowedHost = isAllowedHost
        self.library = library
        self.downloadRegistry = downloadRegistry
        self.handleUpload = handleUpload
    }

    public func serve(
        _ connection: some TransferConnection,
        onReadActivity: @escaping @Sendable (ReadActivity) async -> Void = { _ in },
        isAllowedHost hostValidator: (@Sendable (String) -> Bool)? = nil
    ) async {
        var parser = TransferHTTPRequestParser(limits: limits)
        let chunkSize = max(1, limits.receiveChunkSize)

        var parsedHead: TransferHTTPRequestHead?
        var bodyPrefix = Data()

        while parsedHead == nil {
            if Task.isCancelled { return }
            let received: Data?
            do {
                received = try await connection.receive(maximumLength: chunkSize)
            } catch {
                return
            }

            if let chunk = received {
                if chunk.isEmpty {
                    await Task.yield()
                    continue
                }
                do {
                    switch try parser.append(chunk) {
                    case .needMoreData:
                        continue
                    case .complete(let head, let prefix):
                        parsedHead = head
                        bodyPrefix = prefix
                    }
                } catch let error as TransferHTTPParseError {
                    await sendParseError(error, on: connection)
                    return
                } catch {
                    await sendErrorJSON(status: 400, message: "잘못된 요청입니다.", on: connection)
                    return
                }
            } else {
                do {
                    _ = try parser.finishAtEOF()
                } catch let error as TransferHTTPParseError {
                    await sendParseError(error, on: connection)
                } catch {
                    await sendErrorJSON(status: 400, message: "잘못된 요청입니다.", on: connection)
                }
                return
            }
        }

        guard let head = parsedHead else { return }
        if Task.isCancelled { return }

        let hostChecks = [self.isAllowedHost, hostValidator].compactMap { $0 }
        if !hostChecks.isEmpty {
            let hosts = head.headerValues(for: "host")
            guard hosts.count == 1 else {
                await sendErrorJSON(status: 403, message: "허용되지 않은 Host 요청입니다.", on: connection)
                return
            }
            let normalizedHost = hosts[0].lowercased()
            for check in hostChecks where !check(normalizedHost) {
                await sendErrorJSON(status: 403, message: "허용되지 않은 Host 요청입니다.", on: connection)
                return
            }
        }

        switch head.path {
        case "/":
            guard head.method == "GET" else {
                await sendMethodNotAllowed(allow: "GET", on: connection)
                return
            }
            await sendResponse(
                status: 200,
                contentType: "text/html; charset=utf-8",
                extraHeaders: [("Content-Security-Policy", TransferUploadHTML.contentSecurityPolicy)],
                // A no-referrer document would make browser form POSTs send Origin: null.
                referrerPolicy: "same-origin",
                body: TransferUploadHTML.pageData,
                on: connection
            )

        case "/api/auth":
            guard head.method == "POST" else {
                await sendMethodNotAllowed(allow: "POST", on: connection)
                return
            }
            await handleAuthRequest(head: head, bodyPrefix: bodyPrefix, on: connection)

        case "/api/upload":
            guard head.method == "POST" else {
                await sendMethodNotAllowed(allow: "POST", on: connection)
                return
            }
            await handleUploadRequest(head: head, bodyPrefix: bodyPrefix, on: connection)

        default:
            let handoff = head.path.hasSuffix("/handoff")
            let path = handoff ? String(head.path.dropLast("/handoff".count)) : head.path
            if let route = LibraryRoute(path: path), !handoff || route.isAttachment {
                await handleLibraryRequest(
                    route, handoff: handoff, head: head, bodyPrefix: bodyPrefix,
                    on: connection, onReadActivity: onReadActivity
                )
            } else {
                await sendErrorJSON(status: 404, message: "요청한 경로를 찾을 수 없습니다.", on: connection)
            }
        }
    }

    private enum LibraryRoute {
        case books, download(UUID), metadataBackup

        var isAttachment: Bool {
            if case .books = self { return false }
            return true
        }

        init?(path: String) {
            switch path {
            case "/api/books": self = .books
            case "/api/backup/metadata": self = .metadataBackup
            default:
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 5, parts[1] == "api", parts[2] == "books", parts[4] == "download",
                      parts[3].utf8.count == 36, let id = UUID(uuidString: String(parts[3])) else { return nil }
                self = .download(id)
            }
        }
    }

    private func handleLibraryRequest(
        _ route: LibraryRoute,
        handoff: Bool,
        head: TransferHTTPRequestHead,
        bodyPrefix: Data,
        on connection: some TransferConnection,
        onReadActivity: @escaping @Sendable (ReadActivity) async -> Void
    ) async {
        let method = handoff ? "POST" : "GET"
        guard head.method == method else {
            await sendLibraryError(
                status: 405, message: "허용되지 않는 요청 메서드입니다.", handoff: handoff,
                extraHeaders: [("Allow", method)], on: connection
            )
            return
        }
        guard Self.isAllowedOrigin(head: head, requireOrigin: handoff) else {
            await sendLibraryError(status: 403, message: "허용되지 않은 출처의 요청입니다.", handoff: handoff, on: connection)
            return
        }
        let headerTokens = head.headerValues(for: "x-transfer-token")
        let token: String?
        if handoff {
            guard head.target == head.path, headerTokens.isEmpty else {
                await sendLibraryError(status: 400, message: "잘못된 다운로드 요청입니다.", handoff: handoff, on: connection)
                return
            }
            token = await handoffToken(head: head, bodyPrefix: bodyPrefix, on: connection)
        } else {
            token = headerTokens.count == 1 ? headerTokens[0] : nil
        }
        guard let token, auth.isValid(token: token, client: connection.remoteHost) else {
            await sendLibraryError(status: 401, message: "인증 토큰이 없거나 만료되었습니다.", handoff: handoff, on: connection)
            return
        }
        guard let library else {
            await sendLibraryError(status: 404, message: "요청한 경로를 찾을 수 없습니다.", handoff: handoff, on: connection)
            return
        }
        do {
            try Task.checkCancellation()
            await onReadActivity(.authenticatedRead)
            switch route {
            case .books:
                let books = try await library.listBooks().filter { !$0.isSecretVault }
                try Task.checkCancellation()
                await sendJSON(status: 200, payload: books, on: connection)
            case .download(let id):
                let admitted = await downloadRegistry.withDownload(for: id) {
                    await withTaskCancellationHandler {
                        await self.serveBook(id, library: library, handoff: handoff, on: connection,
                                             onReadActivity: onReadActivity)
                    } onCancel: {
                        connection.cancel()
                    }
                }
                if !admitted {
                    await sendLibraryError(status: 404, message: "책 파일을 찾을 수 없습니다.", handoff: handoff, on: connection)
                }
            case .metadataBackup:
                let json = try await library.backupMetadata()
                try Task.checkCancellation()
                await onReadActivity(.downloadStarted)
                if await sendResponse(
                    status: 200, contentType: "application/json; charset=utf-8",
                    extraHeaders: [("Content-Disposition", TransferAttachment.contentDisposition(filename: "TextView-metadata.json"))],
                    body: json, on: connection
                ) {
                    await onReadActivity(.downloadCompleted)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            await sendLibraryError(status: 500, message: "요청한 데이터를 읽지 못했습니다.", handoff: handoff, on: connection)
        }
    }

    private func serveBook(
        _ id: UUID, library: TransferLibraryProvider, handoff: Bool, on connection: some TransferConnection,
        onReadActivity: @Sendable (ReadActivity) async -> Void
    ) async {
        do {
            try Task.checkCancellation()
            guard let download = try await library.openBook(id) else {
                try Task.checkCancellation()
                await sendLibraryError(status: 404, message: "책 파일을 찾을 수 없습니다.", handoff: handoff, on: connection)
                return
            }
            defer { download.close() }
            try Task.checkCancellation()
            guard download.book.id == id, !download.book.isSecretVault else {
                await sendLibraryError(status: 404, message: "책 파일을 찾을 수 없습니다.", handoff: handoff, on: connection)
                return
            }
            let size = try download.file.seekToEnd()
            try download.file.seek(toOffset: 0)
            try Task.checkCancellation()
            await onReadActivity(.downloadStarted)
            if await streamBook(download, size: size, on: connection) {
                await onReadActivity(.downloadCompleted)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                await sendLibraryError(status: 500, message: "요청한 데이터를 읽지 못했습니다.", handoff: handoff, on: connection)
            }
        }
    }

    private func sendLibraryError(
        status: Int, message: String, handoff: Bool, extraHeaders: [(String, String)] = [],
        on connection: some TransferConnection
    ) async {
        if handoff {
            await sendResponse(
                status: status, contentType: "text/html; charset=utf-8",
                extraHeaders: extraHeaders + [("Content-Security-Policy", TransferUploadHTML.handoffErrorPolicy)],
                body: TransferUploadHTML.handoffErrorPage(status: status), on: connection
            )
        } else {
            await sendErrorJSON(status: status, extraHeaders: extraHeaders, message: message, on: connection)
        }
    }

    private func handoffToken(
        head: TransferHTTPRequestHead, bodyPrefix: Data, on connection: some TransferConnection
    ) async -> String? {
        let types = head.headerValues(for: "content-type")
        guard types.count == 1, Self.parseMediaType(types[0])?.mediaType == "application/x-www-form-urlencoded",
              let length = head.contentLength, length <= UInt64(max(0, limits.maxAuthBodyBytes)) else { return nil }
        var reader = BodyReader(
            connection: connection, prefix: bodyPrefix, remaining: length, chunkSize: max(1, limits.receiveChunkSize)
        )
        var form = Data()
        do {
            while let chunk = try await reader.nextChunk() { form.append(chunk) }
        } catch {
            return nil
        }
        // The native form has one field and the issued token is hex; no escapes are needed.
        let field = "token=".utf8
        guard form.starts(with: field) else { return nil }
        let token = form.dropFirst(field.count)
        guard !token.isEmpty, token.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            return nil
        }
        return String(decoding: token, as: UTF8.self)
    }

    private func streamBook(
        _ download: TransferBookDownload, size: UInt64, on connection: some TransferConnection
    ) async -> Bool {
        do {
            try Task.checkCancellation()
            try await connection.send(responseHead(
                status: 200, contentType: "application/octet-stream", contentLength: size,
                extraHeaders: [("Content-Disposition", TransferAttachment.contentDisposition(filename: download.filename))]
            ))
            let chunkSize = UInt64(max(1, min(limits.receiveChunkSize, 64 * 1024)))
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let chunk = try download.file.read(upToCount: Int(min(remaining, chunkSize))),
                      !chunk.isEmpty else { return false }
                try Task.checkCancellation()
                try await connection.send(chunk)
                remaining -= UInt64(chunk.count)
            }
            return !Task.isCancelled
        } catch {
            // Headers may already be on the wire. Closing leaves an incomplete Content-Length
            // rather than appending a second HTTP response to the attachment.
            return false
        }
    }

    // MARK: - Auth

    private func handleAuthRequest(
        head: TransferHTTPRequestHead,
        bodyPrefix: Data,
        on connection: some TransferConnection
    ) async {
        guard Self.isAllowedOrigin(head: head) else {
            await sendErrorJSON(status: 403, message: "허용되지 않은 출처의 요청입니다.", on: connection)
            return
        }

        let contentTypeHeader = head.firstHeaderValue(for: "content-type")
        guard Self.parseMediaType(contentTypeHeader)?.mediaType == "application/json" else {
            await sendErrorJSON(status: 415, message: "application/json 형식의 요청만 허용됩니다.", on: connection)
            return
        }

        let contentLength = head.contentLength ?? 0
        let maxBody = UInt64(max(0, limits.maxAuthBodyBytes))
        guard contentLength <= maxBody else {
            await sendErrorJSON(status: 413, message: "인증 요청 본문이 너무 큽니다.", on: connection)
            return
        }

        var body = Data()
        var reader = BodyReader(
            connection: connection,
            prefix: bodyPrefix,
            remaining: contentLength,
            chunkSize: max(1, limits.receiveChunkSize)
        )

        do {
            while let chunk = try await reader.nextChunk() {
                body.append(chunk)
            }
        } catch BodyReadError.prematureEOF, BodyReadError.cancelled, BodyReadError.transport {
            return
        } catch {
            return
        }

        guard let pin = extractPIN(from: body, contentTypeHeader: contentTypeHeader) else {
            await sendErrorJSON(status: 400, message: "PIN 요청 형식이 올바르지 않습니다.", on: connection)
            return
        }

        switch auth.authenticate(pin: pin, client: connection.remoteHost) {
        case .granted(let token):
            let payload = AuthSuccessPayload(ok: true, token: token)
            await sendJSON(status: 200, payload: payload, on: connection)

        case .rejected(let remainingAttempts):
            let payload = AuthRejectedPayload(
                ok: false,
                message: "PIN이 올바르지 않습니다. (남은 횟수: \(remainingAttempts)회)",
                remainingAttempts: remainingAttempts
            )
            await sendJSON(status: 401, payload: payload, on: connection)

        case .locked(let retryAfterSeconds):
            let payload = AuthLockedPayload(
                ok: false,
                message: "인증 시도가 너무 많습니다. \(retryAfterSeconds)초 후 다시 시도해 주세요.",
                retryAfterSeconds: retryAfterSeconds
            )
            await sendJSON(
                status: 429,
                extraHeaders: [("Retry-After", "\(retryAfterSeconds)")],
                payload: payload,
                on: connection
            )

        case .exhausted:
            await sendErrorJSON(
                status: 403,
                message: "인증 실패 횟수를 초과했습니다. 앱의 Wi-Fi 전송 화면에서 '새 PIN 받기'를 눌러 주세요. 버튼이 없으면 전송을 다시 시작해 주세요.",
                on: connection
            )

        case .inactive:
            await sendErrorJSON(
                status: 503,
                message: "현재 전송 세션이 활성화되어 있지 않습니다.",
                on: connection
            )
        }
    }

    private func extractPIN(from body: Data, contentTypeHeader: String?) -> String? {
        guard Self.parseMediaType(contentTypeHeader)?.mediaType == "application/json" else {
            return nil
        }
        guard let decoded = try? JSONDecoder().decode(AuthRequestPayload.self, from: body) else {
            return nil
        }
        return decoded.pin
    }

    // MARK: - Upload

    private func handleUploadRequest(
        head: TransferHTTPRequestHead,
        bodyPrefix: Data,
        on connection: some TransferConnection
    ) async {
        guard Self.isAllowedOrigin(head: head) else {
            await sendErrorJSON(status: 403, message: "허용되지 않은 출처의 요청입니다.", on: connection)
            return
        }

        guard let token = head.firstHeaderValue(for: "x-transfer-token"),
              auth.isValid(token: token, client: connection.remoteHost) else {
            await sendErrorJSON(status: 401, message: "인증 토큰이 없거나 만료되었습니다.", on: connection)
            return
        }

        let contentLength = head.contentLength ?? 0
        let contentType = Self.parseMediaType(head.firstHeaderValue(for: "content-type"))

        if contentType?.mediaType == "multipart/form-data" {
            guard let boundary = contentType?.parameters["boundary"],
                  Self.isValidMultipartBoundary(boundary) else {
                await sendErrorJSON(status: 400, message: "멀티파트 경계 값이 올바르지 않습니다.", on: connection)
                return
            }

            let overhead = UInt64(max(0, limits.multipartOverheadBytes))
            let (maxMultipartLength, overflowed) = policy.maxBytes.addingReportingOverflow(overhead)
            if !overflowed && contentLength > maxMultipartLength {
                await sendErrorJSON(status: 413, message: "파일 크기가 허용 한도를 초과했습니다.", on: connection)
                return
            }
            if contentLength == 0 {
                await sendErrorJSON(status: 400, message: "빈 요청은 업로드할 수 없습니다.", on: connection)
                return
            }

            await handleMultipartUpload(
                boundary: boundary,
                contentLength: contentLength,
                bodyPrefix: bodyPrefix,
                on: connection
            )
        } else {
            let filenameHeaders = head.headerValues(for: "x-filename")
            guard filenameHeaders.count == 1,
                  let decodedName = Self.decodePercentEncodedUTF8(filenameHeaders[0]) else {
                await sendErrorJSON(status: 400, message: "X-Filename 헤더가 없거나 올바르지 않습니다.", on: connection)
                return
            }

            let validatedName: String
            switch validateFileName(decodedName) {
            case .success(let name):
                validatedName = name
            case .failure(let failure):
                await sendErrorJSON(status: failure.status, message: failure.message, on: connection)
                return
            }

            guard contentLength > 0 else {
                await sendErrorJSON(status: 400, message: "빈 파일은 업로드할 수 없습니다.", on: connection)
                return
            }
            guard contentLength <= policy.maxBytes else {
                await sendErrorJSON(status: 413, message: "파일 크기가 허용 한도를 초과했습니다.", on: connection)
                return
            }

            await handleRawUpload(
                fileName: validatedName,
                contentLength: contentLength,
                bodyPrefix: bodyPrefix,
                on: connection
            )
        }
    }

    private func handleRawUpload(
        fileName: String,
        contentLength: UInt64,
        bodyPrefix: Data,
        on connection: some TransferConnection
    ) async {
        let sessionDir = temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = sessionDir.appendingPathComponent(fileName, isDirectory: false)
        var fileHandle: FileHandle?
        var shouldCleanup = true

        defer {
            try? fileHandle?.close()
            fileHandle = nil
            if shouldCleanup {
                try? FileManager.default.removeItem(at: sessionDir)
            }
        }

        do {
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                await sendErrorJSON(status: 500, message: "임시 파일을 만들지 못했습니다.", on: connection)
                return
            }
            fileHandle = try FileHandle(forWritingTo: fileURL)
        } catch {
            await sendErrorJSON(status: 500, message: "임시 파일을 열지 못했습니다.", on: connection)
            return
        }

        var reader = BodyReader(
            connection: connection,
            prefix: bodyPrefix,
            remaining: contentLength,
            chunkSize: max(1, limits.receiveChunkSize)
        )
        var bytesWritten: UInt64 = 0

        do {
            while let chunk = try await reader.nextChunk() {
                if Task.isCancelled { return }
                let (nextTotal, overflow) = bytesWritten.addingReportingOverflow(UInt64(chunk.count))
                if overflow || nextTotal > policy.maxBytes {
                    await sendErrorJSON(status: 413, message: "파일 크기가 허용 한도를 초과했습니다.", on: connection)
                    return
                }
                if !chunk.isEmpty {
                    try fileHandle?.write(contentsOf: chunk)
                    bytesWritten = nextTotal
                }
            }
            try fileHandle?.close()
            fileHandle = nil
        } catch BodyReadError.prematureEOF, BodyReadError.cancelled, BodyReadError.transport {
            return
        } catch {
            await sendErrorJSON(status: 500, message: "파일을 쓰는 중 오류가 발생했습니다.", on: connection)
            return
        }

        guard bytesWritten > 0 else {
            await sendErrorJSON(status: 400, message: "빈 파일은 업로드할 수 없습니다.", on: connection)
            return
        }

        if Task.isCancelled { return }

        let uploaded = TransferUploadedFile(
            fileURL: fileURL,
            originalFileName: fileName,
            byteCount: bytesWritten
        )
        let outcome = await handleUpload(uploaded)

        try? FileManager.default.removeItem(at: sessionDir)
        shouldCleanup = false

        await sendUploadOutcome(outcome, on: connection)
    }

    private func handleMultipartUpload(
        boundary: String,
        contentLength: UInt64,
        bodyPrefix: Data,
        on connection: some TransferConnection
    ) async {
        let sessionDir = temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var fileHandle: FileHandle?
        var shouldCleanup = false

        defer {
            try? fileHandle?.close()
            fileHandle = nil
            if shouldCleanup {
                try? FileManager.default.removeItem(at: sessionDir)
            }
        }

        var reader = BodyReader(
            connection: connection,
            prefix: bodyPrefix,
            remaining: contentLength,
            chunkSize: max(1, limits.receiveChunkSize)
        )

        let dashBoundary = Array("--\(boundary)".utf8)
        let crlfDashBoundary = Array("\r\n--\(boundary)".utf8)
        var buffer: [UInt8] = []

        // Helper to read more bytes into buffer. Returns false at end of HTTP body.
        func pullMore() async throws -> Bool {
            while true {
                if Task.isCancelled { throw BodyReadError.cancelled }
                guard let chunk = try await reader.nextChunk() else {
                    return false
                }
                if !chunk.isEmpty {
                    buffer.append(contentsOf: chunk)
                    return true
                }
            }
        }

        // Drop padding as it arrives so even a long delimiter line stays bounded.
        func finishClosingDelimiter() async throws -> Bool {
            while true {
                if let first = buffer.firstIndex(where: { $0 != 0x20 && $0 != 0x09 }) {
                    guard buffer[first] == 0x0D else { return false }
                    buffer.removeFirst(first)
                    if buffer.count == 1 {
                        guard try await pullMore() else { return false }
                    }
                    guard buffer[1] == 0x0A else { return false }

                    // Discard the epilogue, but require all of Content-Length before import.
                    buffer.removeAll()
                    while try await reader.nextChunk() != nil {}
                    return true
                }
                buffer.removeAll(keepingCapacity: true)
                guard try await pullMore() else { return true }
            }
        }

        // 1. Locate first boundary
        let maxPreamble = max(1024, limits.multipartOverheadBytes)
        var confirmedPreamble = 0
        func discardPreamble(_ count: Int) -> Bool {
            guard count <= maxPreamble - confirmedPreamble else { return false }
            confirmedPreamble += count
            buffer.removeFirst(count)
            return true
        }

        do {
            var foundFirst = false
            // Only the delimiter at byte zero can omit its leading CRLF.
            while buffer.count < dashBoundary.count && dashBoundary.starts(with: buffer) {
                guard try await pullMore() else { break }
            }
            if buffer.starts(with: dashBoundary) {
                while buffer.count < dashBoundary.count + 2 {
                    guard try await pullMore() else { break }
                }
                let suffix = buffer.dropFirst(dashBoundary.count).prefix(2)
                if suffix.elementsEqual([0x0D, 0x0A]) {
                    buffer.removeFirst(dashBoundary.count + 2)
                    foundFirst = true
                } else if suffix.elementsEqual([0x2D, 0x2D]) {
                    await sendErrorJSON(status: 400, message: "업로드할 파일이 없습니다.", on: connection)
                    return
                }
            }

            while !foundFirst {
                if let idx = Self.findSubsequence(crlfDashBoundary, in: buffer) {
                    guard discardPreamble(idx) else {
                        await sendErrorJSON(status: 400, message: "멀티파트 형식이 올바르지 않습니다.", on: connection)
                        return
                    }
                    while buffer.count < crlfDashBoundary.count + 2 {
                        if !(try await pullMore()) {
                            await sendErrorJSON(status: 400, message: "멀티파트 본문이 완전하지 않습니다.", on: connection)
                            return
                        }
                    }
                    let suffix0 = buffer[crlfDashBoundary.count]
                    let suffix1 = buffer[crlfDashBoundary.count + 1]
                    if suffix0 == 0x0D && suffix1 == 0x0A {
                        buffer.removeFirst(crlfDashBoundary.count + 2)
                        foundFirst = true
                    } else if suffix0 == 0x2D && suffix1 == 0x2D {
                        await sendErrorJSON(status: 400, message: "업로드할 파일이 없습니다.", on: connection)
                        return
                    } else if !discardPreamble(crlfDashBoundary.count) {
                        await sendErrorJSON(status: 400, message: "멀티파트 형식이 올바르지 않습니다.", on: connection)
                        return
                    }
                } else {
                    // The marker has no other CR, so at most one incomplete candidate can remain.
                    let tail = buffer.suffix(crlfDashBoundary.count - 1)
                    let suffixStart = tail.lastIndex(of: 0x0D).flatMap { start in
                        crlfDashBoundary.starts(with: buffer[start...]) ? start : nil
                    } ?? buffer.count
                    guard discardPreamble(suffixStart) else {
                        await sendErrorJSON(status: 400, message: "멀티파트 시작 경계를 찾지 못했습니다.", on: connection)
                        return
                    }
                    if !(try await pullMore()) {
                        await sendErrorJSON(status: 400, message: "멀티파트 경계를 찾지 못했습니다.", on: connection)
                        return
                    }
                }
            }
        } catch BodyReadError.prematureEOF, BodyReadError.cancelled, BodyReadError.transport {
            return
        } catch {
            return
        }

        // 2. Process parts until closing delimiter
        var uploadedFileURL: URL?
        var uploadedFileName: String?
        var uploadedByteCount: UInt64 = 0
        var hasSeenFilePart = false
        var sawClosingDelimiter = false

        let maxPartHeaderBytes = max(1024, limits.maxHeaderBytes)
        let maxPartHeaderCount = max(1, limits.maxHeaderCount)
        let maxFieldBytes = UInt64(max(1024, limits.multipartOverheadBytes))

        do {
            partLoop: while !sawClosingDelimiter {
                // Parse part headers
                var partHeaders: [TransferHTTPHeader] = []
                var partHeaderBytes = 0

                headerLoop: while true {
                    if let lfIndex = buffer.firstIndex(of: 0x0A) {
                        let lineLen = lfIndex + 1
                        partHeaderBytes += lineLen
                        if partHeaderBytes > maxPartHeaderBytes {
                            await sendErrorJSON(status: 431, message: "멀티파트 헤더가 너무 큽니다.", on: connection)
                            return
                        }
                        guard lfIndex > 0, buffer[lfIndex - 1] == 0x0D else {
                            await sendErrorJSON(status: 400, message: "멀티파트 헤더 형식이 올바르지 않습니다.", on: connection)
                            return
                        }
                        let line = Array(buffer[0..<(lfIndex - 1)])
                        buffer.removeFirst(lineLen)

                        if line.isEmpty {
                            break headerLoop
                        }
                        if partHeaders.count >= maxPartHeaderCount {
                            await sendErrorJSON(status: 431, message: "멀티파트 헤더 개수가 너무 많습니다.", on: connection)
                            return
                        }
                        guard let header = Self.parseMultipartHeaderLine(line) else {
                            await sendErrorJSON(status: 400, message: "멀티파트 헤더가 올바르지 않습니다.", on: connection)
                            return
                        }
                        partHeaders.append(header)
                    } else {
                        if partHeaderBytes + buffer.count > maxPartHeaderBytes {
                            await sendErrorJSON(status: 431, message: "멀티파트 헤더가 너무 큽니다.", on: connection)
                            return
                        }
                        if !(try await pullMore()) {
                            await sendErrorJSON(status: 400, message: "멀티파트 헤더가 완전하지 않습니다.", on: connection)
                            return
                        }
                    }
                }

                guard let dispositionHeader = partHeaders.first(where: { $0.name.lowercased() == "content-disposition" }),
                      let disposition = Self.parseContentDisposition(dispositionHeader.value) else {
                    await sendErrorJSON(status: 400, message: "Content-Disposition 헤더가 올바르지 않습니다.", on: connection)
                    return
                }

                let isFilePart: Bool
                switch disposition.fileNameState {
                case .none:
                    isFilePart = false
                case .invalid:
                    await sendErrorJSON(status: 400, message: "파일 이름이 올바르지 않습니다.", on: connection)
                    return
                case .present(let rawName):
                    isFilePart = true
                    if hasSeenFilePart {
                        await sendErrorJSON(status: 400, message: "한 번에 하나의 파일만 업로드할 수 있습니다.", on: connection)
                        return
                    }
                    hasSeenFilePart = true

                    let validatedName: String
                    switch validateFileName(rawName) {
                    case .success(let name):
                        validatedName = name
                    case .failure(let failure):
                        await sendErrorJSON(status: failure.status, message: failure.message, on: connection)
                        return
                    }

                    shouldCleanup = true
                    let fileURL = sessionDir.appendingPathComponent(validatedName, isDirectory: false)
                    try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
                    guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                        await sendErrorJSON(status: 500, message: "임시 파일을 만들지 못했습니다.", on: connection)
                        return
                    }
                    fileHandle = try FileHandle(forWritingTo: fileURL)
                    uploadedFileURL = fileURL
                    uploadedFileName = validatedName
                }

                // Stream part body until `\r\n--boundary` + (`\r\n` | `--`)
                var currentPartBytes: UInt64 = 0
                let tailKeep = max(0, crlfDashBoundary.count - 1)

                func consumePartSlice(_ slice: ArraySlice<UInt8>) async throws -> Bool {
                    guard !slice.isEmpty else { return true }
                    let (nextBytes, overflow) = currentPartBytes.addingReportingOverflow(UInt64(slice.count))
                    if isFilePart {
                        if overflow || nextBytes > policy.maxBytes {
                            await sendErrorJSON(status: 413, message: "파일 크기가 허용 한도를 초과했습니다.", on: connection)
                            return false
                        }
                        try fileHandle?.write(contentsOf: Data(slice))
                        currentPartBytes = nextBytes
                    } else {
                        if overflow || nextBytes > maxFieldBytes {
                            await sendErrorJSON(status: 413, message: "폼 필드가 너무 큽니다.", on: connection)
                            return false
                        }
                        currentPartBytes = nextBytes
                    }
                    return true
                }

                bodyScanLoop: while true {
                    if let idx = Self.findSubsequence(crlfDashBoundary, in: buffer) {
                        if !(try await consumePartSlice(buffer[0..<idx])) {
                            return
                        }
                        buffer.removeFirst(idx)

                        while buffer.count < crlfDashBoundary.count + 2 {
                            if !(try await pullMore()) {
                                await sendErrorJSON(status: 400, message: "멀티파트 종료 경계가 누락되었습니다.", on: connection)
                                return
                            }
                        }

                        let suffix0 = buffer[crlfDashBoundary.count]
                        let suffix1 = buffer[crlfDashBoundary.count + 1]
                        if suffix0 == 0x0D && suffix1 == 0x0A {
                            buffer.removeFirst(crlfDashBoundary.count + 2)
                            break bodyScanLoop
                        } else if suffix0 == 0x2D && suffix1 == 0x2D {
                            buffer.removeFirst(crlfDashBoundary.count + 2)
                            sawClosingDelimiter = true
                            break bodyScanLoop
                        } else {
                            // False boundary prefix inside payload: write `\r\n--boundary` and keep scanning
                            if !(try await consumePartSlice(buffer[0..<crlfDashBoundary.count])) {
                                return
                            }
                            buffer.removeFirst(crlfDashBoundary.count)
                        }
                    } else {
                        if buffer.count > tailKeep {
                            let safeCount = buffer.count - tailKeep
                            if !(try await consumePartSlice(buffer[0..<safeCount])) {
                                return
                            }
                            buffer.removeFirst(safeCount)
                        }
                        if !(try await pullMore()) {
                            await sendErrorJSON(status: 400, message: "멀티파트 종료 경계가 누락되었습니다.", on: connection)
                            return
                        }
                    }
                }

                if isFilePart {
                    try fileHandle?.close()
                    fileHandle = nil
                    uploadedByteCount = currentPartBytes
                    if uploadedByteCount == 0 {
                        await sendErrorJSON(status: 400, message: "빈 파일은 업로드할 수 없습니다.", on: connection)
                        return
                    }
                }
            }
            guard try await finishClosingDelimiter() else {
                await sendErrorJSON(status: 400, message: "멀티파트 종료 경계 형식이 올바르지 않습니다.", on: connection)
                return
            }
        } catch BodyReadError.prematureEOF, BodyReadError.cancelled, BodyReadError.transport {
            return
        } catch {
            await sendErrorJSON(status: 500, message: "업로드 처리 중 오류가 발생했습니다.", on: connection)
            return
        }

        guard hasSeenFilePart,
              let fileURL = uploadedFileURL,
              let fileName = uploadedFileName,
              uploadedByteCount > 0 else {
            await sendErrorJSON(status: 400, message: "업로드할 파일이 없습니다.", on: connection)
            return
        }

        if Task.isCancelled { return }

        let uploaded = TransferUploadedFile(
            fileURL: fileURL,
            originalFileName: fileName,
            byteCount: uploadedByteCount
        )
        let outcome = await handleUpload(uploaded)

        try? FileManager.default.removeItem(at: sessionDir)
        shouldCleanup = false

        await sendUploadOutcome(outcome, on: connection)
    }

    // MARK: - Validation & Parsing Helpers

    private static func isAllowedOrigin(head: TransferHTTPRequestHead, requireOrigin: Bool = false) -> Bool {
        let fetchSites = head.headerValues(for: "sec-fetch-site")
        if fetchSites.contains(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "cross-site" }) {
            return false
        }

        let origins = head.headerValues(for: "origin")
        if origins.isEmpty { return !requireOrigin }
        guard origins.count == 1 else { return false }

        let hosts = head.headerValues(for: "host")
        guard hosts.count == 1,
              let expectedAuthority = normalizedHostAndPort(hosts[0]),
              let originAuthority = parseHTTPOriginAuthority(origins[0]),
              let actualAuthority = normalizedHostAndPort(originAuthority) else {
            return false
        }
        return actualAuthority == expectedAuthority
    }

    private static func parseHTTPOriginAuthority(_ origin: String) -> String? {
        guard origin.count > 7, origin.prefix(7).lowercased() == "http://" else { return nil }
        return String(origin.dropFirst(7))
    }

    private static func normalizedHostAndPort(_ value: String) -> (host: String, port: Int)? {
        guard TransferHTTPRequestParser.isValidHost(value) else { return nil }
        let lowered = value.lowercased()
        if lowered.hasPrefix("[") {
            guard let bracket = lowered.firstIndex(of: "]") else { return nil }
            let host = String(lowered[...bracket])
            let rest = lowered[lowered.index(after: bracket)...]
            if rest.isEmpty { return (host, 80) }
            guard rest.first == ":", let port = Int(rest.dropFirst()), (1...65535).contains(port) else {
                return nil
            }
            return (host, port)
        }
        if let colon = lowered.firstIndex(of: ":") {
            let host = String(lowered[..<colon])
            guard let port = Int(lowered[lowered.index(after: colon)...]), (1...65535).contains(port) else {
                return nil
            }
            return (host, port)
        }
        return (lowered, 80)
    }

    private struct FileNameValidationError: Error {
        let status: Int
        let message: String
    }

    private func validateFileName(_ rawName: String) -> Result<String, FileNameValidationError> {
        let normalized = rawName.precomposedStringWithCanonicalMapping
        let utf8 = normalized.utf8
        guard !utf8.isEmpty,
              utf8.count <= UploadPolicy.maxFileNameUTF8Bytes,
              !utf8.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == 0x2F || $0 == 0x5C }),
              let dot = utf8.lastIndex(of: 0x2E),
              dot != utf8.startIndex else {
            return .failure(FileNameValidationError(status: 400, message: "파일 이름이 올바르지 않습니다."))
        }
        guard policy.accepts(fileName: normalized, sizeBytes: 0) else {
            return .failure(FileNameValidationError(status: 415, message: "지원하지 않는 파일 형식입니다."))
        }
        return .success(normalized)
    }

    private static func isValidMultipartBoundary(_ boundary: String) -> Bool {
        let bytes = Array(boundary.utf8)
        guard !bytes.isEmpty, bytes.count <= 70 else { return false }
        if bytes.last == 0x20 { return false }
        for b in bytes {
            let valid = (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || b == 0x27 || b == 0x28 || b == 0x29
                || b == 0x2B || b == 0x5F || b == 0x2C
                || b == 0x2D || b == 0x2E || b == 0x2F
                || b == 0x3A || b == 0x3D || b == 0x3F
                || b == 0x20
            if !valid { return false }
        }
        return true
    }

    private static func findSubsequence(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let first = needle[0]
        let limit = haystack.count - needle.count
        var index = 0
        while index <= limit {
            if haystack[index] == first {
                var matched = true
                for offset in 1..<needle.count {
                    if haystack[index + offset] != needle[offset] {
                        matched = false
                        break
                    }
                }
                if matched {
                    return index
                }
            }
            index += 1
        }
        return nil
    }

    private static func parseMultipartHeaderLine(_ bytes: [UInt8]) -> TransferHTTPHeader? {
        guard let first = bytes.first, first != 0x20 && first != 0x09 else { return nil }
        guard let colon = bytes.firstIndex(of: 0x3A) else { return nil }
        let nameBytes = bytes[..<colon]
        guard !nameBytes.isEmpty else { return nil }

        var start = colon + 1
        var end = bytes.count
        while start < end && (bytes[start] == 0x20 || bytes[start] == 0x09) { start += 1 }
        while end > start && (bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09) { end -= 1 }
        let valueBytes = bytes[start..<end]
        for b in valueBytes {
            if !((b == 0x09) || (b >= 0x20 && b != 0x7F)) {
                return nil
            }
        }
        return TransferHTTPHeader(
            name: String(decoding: nameBytes, as: UTF8.self),
            value: String(decoding: valueBytes, as: UTF8.self)
        )
    }

    private struct ParsedMediaType {
        let mediaType: String
        let parameters: [String: String]
    }

    private static func parseMediaType(_ headerValue: String?) -> ParsedMediaType? {
        guard let headerValue else { return nil }
        let segments = splitSemicolonSeparated(headerValue)
        guard let first = segments.first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !first.isEmpty else {
            return nil
        }
        var params: [String: String] = [:]
        for segment in segments.dropFirst() {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            params[key] = unquoteHeaderParameter(rawValue)
        }
        return ParsedMediaType(mediaType: first, parameters: params)
    }

    private enum DispositionFileNameState {
        case none
        case invalid
        case present(String)
    }

    private struct ParsedContentDisposition {
        let fileNameState: DispositionFileNameState
    }

    private static func parseContentDisposition(_ value: String) -> ParsedContentDisposition? {
        let segments = splitSemicolonSeparated(value)
        guard let kind = segments.first?.trimmingCharacters(in: .whitespaces).lowercased(),
              kind == "form-data" else {
            return nil
        }

        var plainFilename: String?
        var extFilename: String?
        var hasInvalidExtFilename = false

        for segment in segments.dropFirst() {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)

            if key == "filename" {
                plainFilename = unquoteHeaderParameter(rawValue)
            } else if key == "filename*" {
                let unquoted = unquoteHeaderParameter(rawValue)
                if let decoded = decodeRFC5987(unquoted) {
                    extFilename = decoded
                } else {
                    hasInvalidExtFilename = true
                }
            }
        }

        if hasInvalidExtFilename {
            return ParsedContentDisposition(fileNameState: .invalid)
        }
        if let extFilename {
            return ParsedContentDisposition(fileNameState: .present(extFilename))
        }
        if let plainFilename {
            return ParsedContentDisposition(fileNameState: .present(plainFilename))
        }
        return ParsedContentDisposition(fileNameState: .none)
    }

    private static func splitSemicolonSeparated(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == ";" && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func unquoteHeaderParameter(_ value: String) -> String {
        guard value.count >= 2, value.first == "\"", value.last == "\"" else {
            return value
        }
        let inner = value.dropFirst().dropLast()
        var out = ""
        out.reserveCapacity(inner.count)
        var escaped = false
        for ch in inner {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped {
            out.append("\\")
        }
        return out
    }

    private static func decodeRFC5987(_ value: String) -> String? {
        guard let firstQuote = value.firstIndex(of: "'") else { return nil }
        let charset = value[..<firstQuote].lowercased()
        guard charset == "utf-8" || charset == "utf8" else { return nil }
        let afterFirst = value.index(after: firstQuote)
        guard let secondQuote = value[afterFirst...].firstIndex(of: "'") else { return nil }
        let encoded = String(value[value.index(after: secondQuote)...])
        return decodePercentEncodedUTF8(encoded)
    }

    private static func decodePercentEncodedUTF8(_ input: String) -> String? {
        let bytes = Array(input.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x25 {
                guard index + 2 < bytes.count,
                      let hi = hexValue(bytes[index + 1]),
                      let lo = hexValue(bytes[index + 2]) else {
                    return nil
                }
                decoded.append((hi << 4) | lo)
                index += 3
            } else {
                decoded.append(byte)
                index += 1
            }
        }
        return String(bytes: decoded, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    // MARK: - Response Helpers

    private func sendParseError(_ error: TransferHTTPParseError, on connection: some TransferConnection) async {
        switch error {
        case .truncatedHead:
            await sendErrorJSON(status: 400, message: "요청 헤더가 완전하지 않습니다.", on: connection)
        case .headersTooLarge:
            await sendErrorJSON(status: 431, message: "요청 헤더 크기가 허용 한도를 초과했습니다.", on: connection)
        case .tooManyHeaders:
            await sendErrorJSON(status: 431, message: "요청 헤더 개수가 너무 많습니다.", on: connection)
        case .malformedRequestLine:
            await sendErrorJSON(status: 400, message: "HTTP 요청 줄 형식이 올바르지 않습니다.", on: connection)
        case .unsupportedHTTPVersion:
            await sendErrorJSON(status: 505, message: "지원하지 않는 HTTP 버전입니다.", on: connection)
        case .invalidHeaderSyntax:
            await sendErrorJSON(status: 400, message: "HTTP 헤더 형식이 올바르지 않습니다.", on: connection)
        case .missingContentLength:
            await sendErrorJSON(status: 411, message: "Content-Length 헤더가 필요합니다.", on: connection)
        case .invalidContentLength:
            await sendErrorJSON(status: 400, message: "Content-Length 값이 올바르지 않습니다.", on: connection)
        case .unsupportedTransferEncoding:
            await sendErrorJSON(status: 501, message: "Transfer-Encoding은 지원하지 않습니다.", on: connection)
        }
    }

    private func sendMethodNotAllowed(allow: String, on connection: some TransferConnection) async {
        await sendErrorJSON(
            status: 405,
            extraHeaders: [("Allow", allow)],
            message: "허용되지 않는 요청 메서드입니다.",
            on: connection
        )
    }

    private func sendUploadOutcome(_ outcome: TransferUploadOutcome, on connection: some TransferConnection) async {
        switch outcome {
        case .accepted(let message):
            await sendJSON(status: 200, payload: BasicResultPayload(ok: true, message: message), on: connection)
        case .rejected(let message):
            await sendJSON(status: 422, payload: BasicResultPayload(ok: false, message: message), on: connection)
        }
    }

    private func sendErrorJSON(
        status: Int,
        extraHeaders: [(String, String)] = [],
        message: String,
        on connection: some TransferConnection
    ) async {
        await sendJSON(
            status: status,
            extraHeaders: extraHeaders,
            payload: BasicResultPayload(ok: false, message: message),
            on: connection
        )
    }

    private func sendJSON<Payload: Encodable>(
        status: Int,
        extraHeaders: [(String, String)] = [],
        payload: Payload,
        on connection: some TransferConnection
    ) async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(payload)) ?? Data("{\"ok\":false,\"message\":\"내부 오류\"}".utf8)
        await sendResponse(
            status: status,
            contentType: "application/json; charset=utf-8",
            extraHeaders: extraHeaders,
            body: body,
            on: connection
        )
    }

    @discardableResult
    private func sendResponse(
        status: Int,
        contentType: String,
        extraHeaders: [(String, String)] = [],
        referrerPolicy: String = "no-referrer",
        body: Data,
        on connection: some TransferConnection
    ) async -> Bool {
        var response = responseHead(
            status: status, contentType: contentType, contentLength: UInt64(body.count), extraHeaders: extraHeaders,
            referrerPolicy: referrerPolicy
        )
        response.append(body)
        do {
            try await connection.send(response)
            return true
        } catch {
            return false
        }
    }

    private func responseHead(
        status: Int,
        contentType: String,
        contentLength: UInt64,
        extraHeaders: [(String, String)],
        referrerPolicy: String = "no-referrer"
    ) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(contentLength)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: \(referrerPolicy)\r\n"
        for (name, value) in extraHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        return Data(head.utf8)
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 422: return "Unprocessable Content"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Error"
        }
    }
}

private enum BodyReadError: Error {
    case prematureEOF
    case cancelled
    case transport
}

private struct BodyReader<Connection: TransferConnection> {
    let connection: Connection
    var prefix: Data
    var remaining: UInt64
    let chunkSize: Int

    mutating func nextChunk() async throws -> Data? {
        if Task.isCancelled {
            throw BodyReadError.cancelled
        }
        guard remaining > 0 else {
            return nil
        }

        if !prefix.isEmpty {
            let take = Int(min(UInt64(prefix.count), min(remaining, UInt64(chunkSize))))
            let slice = prefix.prefix(take)
            prefix.removeFirst(take)
            remaining -= UInt64(take)
            return Data(slice)
        }

        while true {
            if Task.isCancelled {
                throw BodyReadError.cancelled
            }
            let maxRead = Int(min(remaining, UInt64(chunkSize)))
            let received: Data?
            do {
                received = try await connection.receive(maximumLength: maxRead)
            } catch {
                throw BodyReadError.transport
            }

            guard let data = received else {
                throw BodyReadError.prematureEOF
            }
            if data.isEmpty {
                await Task.yield()
                continue
            }

            let take = Int(min(UInt64(data.count), remaining))
            let slice = data.prefix(take)
            remaining -= UInt64(take)
            return Data(slice)
        }
    }
}

private struct AuthRequestPayload: Decodable {
    let pin: String
}

private struct AuthSuccessPayload: Encodable {
    let ok: Bool
    let token: String
}

private struct AuthRejectedPayload: Encodable {
    let ok: Bool
    let message: String
    let remainingAttempts: Int
}

private struct AuthLockedPayload: Encodable {
    let ok: Bool
    let message: String
    let retryAfterSeconds: Int
}

private struct BasicResultPayload: Encodable {
    let ok: Bool
    let message: String
}
