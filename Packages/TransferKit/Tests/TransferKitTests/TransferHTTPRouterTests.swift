import Foundation
import XCTest
@testable import TransferKit

private final class MockTransferConnection: TransferConnection, @unchecked Sendable {
    enum Step {
        case chunk(Data)
        case eof
        case error(Error)
        case waitBeforeChunk(Data, delayNanoseconds: UInt64)
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var sentStorage: [Data] = []
    private var cancelled = false
    private let beforeSend: (@Sendable (Int) async throws -> Void)?
    private(set) var receiveCalls = 0
    let remoteHost: String?

    init(
        chunks: [Data], closeAtEnd: Bool = true, remoteHost: String? = nil,
        beforeSend: (@Sendable (Int) async throws -> Void)? = nil
    ) {
        var list = chunks.map { Step.chunk($0) }
        if closeAtEnd {
            list.append(.eof)
        }
        self.steps = list
        self.remoteHost = remoteHost
        self.beforeSend = beforeSend
    }

    init(steps: [Step]) {
        self.steps = steps
        self.remoteHost = nil
        self.beforeSend = nil
    }

    static func split(_ data: Data, chunkSize: Int, closeAtEnd: Bool = true) -> MockTransferConnection {
        var chunks: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + max(1, chunkSize))
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return MockTransferConnection(chunks: chunks, closeAtEnd: closeAtEnd)
    }

    private func popNextStep() -> Step {
        lock.lock()
        defer { lock.unlock() }
        receiveCalls += 1
        if steps.isEmpty {
            return .eof
        }
        return steps.removeFirst()
    }

    private func prependStep(_ step: Step) {
        lock.lock()
        defer { lock.unlock() }
        steps.insert(step, at: 0)
    }

    private func appendSent(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        sentStorage.append(data)
    }

    func receive(maximumLength: Int) async throws -> Data? {
        let nextStep = popNextStep()

        switch nextStep {
        case .chunk(let data):
            if data.count <= maximumLength {
                return data
            }
            let head = data.prefix(maximumLength)
            let tail = data.dropFirst(maximumLength)
            prependStep(.chunk(Data(tail)))
            return Data(head)

        case .eof:
            return nil

        case .error(let err):
            throw err

        case .waitBeforeChunk(let data, let delay):
            try await Task.sleep(nanoseconds: delay)
            return data
        }
    }

    func send(_ data: Data) async throws {
        if let beforeSend { try await beforeSend(sentChunks.count) }
        appendSent(data)
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var sentData: Data {
        sentChunks.reduce(into: Data()) { $0.append($1) }
    }

    var sentChunks: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return sentStorage
    }
}

private struct ParsedHTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    var bodyString: String {
        String(decoding: body, as: UTF8.self)
    }

    func jsonObject() throws -> [String: Any] {
        let raw = try JSONSerialization.jsonObject(with: body)
        return try XCTUnwrap(raw as? [String: Any])
    }
}

private func parseResponse(_ data: Data) throws -> ParsedHTTPResponse {
    let separator = Data("\r\n\r\n".utf8)
    let range = try XCTUnwrap(data.range(of: separator))
    let headString = String(decoding: data[..<range.lowerBound], as: UTF8.self)
    let body = Data(data[range.upperBound...])
    let lines = headString.components(separatedBy: "\r\n")
    let statusParts = lines[0].split(separator: " ", maxSplits: 2)
    let status = try XCTUnwrap(Int(statusParts[1]))

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        if let colon = line.firstIndex(of: ":") {
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = val
        }
    }
    return ParsedHTTPResponse(status: status, headers: headers, body: body)
}

private final class UploadSpy: @unchecked Sendable {
    struct Capture: Sendable {
        let fileURL: URL
        let originalFileName: String
        let byteCount: UInt64
        let fileBytes: Data
    }

    private let lock = NSLock()
    private(set) var captures: [Capture] = []
    var outcome: TransferUploadOutcome = .accepted(message: "가져오기 완료")

    func record(_ file: TransferUploadedFile) -> TransferUploadOutcome {
        let data = (try? Data(contentsOf: file.fileURL)) ?? Data()
        lock.lock()
        captures.append(
            Capture(
                fileURL: file.fileURL,
                originalFileName: file.originalFileName,
                byteCount: file.byteCount,
                fileBytes: data
            )
        )
        let currentOutcome = outcome
        lock.unlock()
        return currentOutcome
    }
}

final class TransferHTTPRouterTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("transferkit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func assertNoTempArtifacts(under tempRoot: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertTrue(contents.isEmpty, "Expected empty temp directory, found: \(contents)", file: file, line: line)
    }

    private func assertCommonSecurityHeaders(
        _ response: ParsedHTTPResponse, referrerPolicy: String = "no-referrer",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(response.headers["connection"], "close", file: file, line: line)
        XCTAssertEqual(response.headers["cache-control"], "no-store", file: file, line: line)
        XCTAssertEqual(response.headers["x-content-type-options"], "nosniff", file: file, line: line)
        XCTAssertEqual(response.headers["referrer-policy"], referrerPolicy, file: file, line: line)
    }

    func testGetRootServesKoreanHTMLWithStrictCSPAndNoExternalRefs() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let policy = UploadPolicy(allowedExtensions: ["txt", "epub"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { _ in
            .accepted(message: "ok")
        }

        let conn = MockTransferConnection(chunks: [Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)])
        await router.serve(conn)

        let resp = try parseResponse(conn.sentData)
        XCTAssertEqual(resp.status, 200)
        XCTAssertEqual(resp.headers["content-type"], "text/html; charset=utf-8")
        let csp = try XCTUnwrap(resp.headers["content-security-policy"])
        let directives = csp.components(separatedBy: "; ")
        for directive in ["default-src 'none'", "style-src 'unsafe-inline'", "connect-src 'self'",
                          "img-src data:", "frame-ancestors 'none'", "base-uri 'none'"] {
            XCTAssertTrue(directives.contains(directive), directive)
        }
        XCTAssertEqual(directives.filter { $0.hasPrefix("form-action ") }, ["form-action 'self'"])
        XCTAssertEqual(directives.filter { $0.hasPrefix("frame-src ") }, ["frame-src 'self'"])
        assertCommonSecurityHeaders(resp, referrerPolicy: "same-origin")

        let html = resp.bodyString
        let scriptStart = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let scriptEnd = try XCTUnwrap(html[scriptStart...].range(of: "</script>")).lowerBound
        let digest = testSHA256(Data(html[scriptStart..<scriptEnd].utf8)).base64EncodedString()
        XCTAssertEqual(directives.filter { $0.hasPrefix("script-src ") }, ["script-src 'sha256-\(digest)'"])
        XCTAssertNil(html.range(of: #"<[^>]*\s+on[a-z]+\s*="#, options: [.regularExpression, .caseInsensitive]))
        XCTAssertFalse(html.contains("http://"))
        XCTAssertFalse(html.contains("https://"))
        XCTAssertFalse(html.contains("//"))
        XCTAssertFalse(html.contains("localStorage"))
        XCTAssertTrue(html.contains("/api/auth"))
        XCTAssertTrue(html.contains("/api/upload"))
        XCTAssertTrue(html.contains("XMLHttpRequest"))
    }

    func testReadRoutesRejectMissingAndWrongPeerTokensBeforeCallingProvider() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let bookID = UUID()
        let provider = TransferLibraryProvider(
            listBooks: { XCTFail("Unauthenticated request reached list provider"); return [] },
            openBook: { _ in XCTFail("Unauthenticated request reached file provider"); return nil },
            backupMetadata: { XCTFail("Unauthenticated request reached backup provider"); return Data() }
        )
        let router = try readRouter(auth, provider: provider)
        for path in ["/api/books", "/api/books/\(bookID)/download", "/api/backup/metadata"] {
            for withToken in [false, true] {
                let (response, _) = try await read(path, router: router, token: withToken ? token : nil,
                                                    host: "192.0.2.2")
                XCTAssertEqual(response.status, 401, path)
                assertCommonSecurityHeaders(response)
            }
        }
    }

    func testValidTokenDoesNotBypassHostOrOriginChecksForLibrary() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { XCTFail("Disallowed browser origin reached provider"); return [] },
            openBook: { _ in nil },
            backupMetadata: { Data() }
        ))
        for headers in ["Origin: http://other.local\r\n", "Sec-Fetch-Site: cross-site\r\n"] {
            let (response, _) = try await read("/api/books", router: router, token: token, extraHeaders: headers)
            XCTAssertEqual(response.status, 403)
        }
        let (badHost, _) = try await read("/api/books", router: router, token: token, authority: "other.local")
        XCTAssertEqual(badHost.status, 403)
    }

    func testLibraryExcludesVaultFromListAndRejectsGuessedVaultID() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let publicBook = TransferLibraryBook(id: UUID(), title: "Public", byteCount: 6, isSecretVault: false)
        let vaultBook = TransferLibraryBook(id: UUID(), title: "Private", byteCount: 11, isSecretVault: true)
        let file = try makeTempRoot().appendingPathComponent("book.txt")
        try Data("private data".utf8).write(to: file)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [vaultBook, publicBook] },
            openBook: { id in
                guard id == vaultBook.id else { return nil }
                return TransferBookDownload(book: vaultBook, filename: "Private.txt", file: try FileHandle(forReadingFrom: file))
            },
            backupMetadata: { Data() }
        ))

        let (list, _) = try await read("/api/books", router: router, token: token)
        XCTAssertEqual(list.status, 200)
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?["id"] as? String, publicBook.id.uuidString)
        XCTAssertEqual(items.first?["title"] as? String, publicBook.title)

        let (guessed, _) = try await read("/api/books/\(vaultBook.id)/download", router: router, token: token)
        let (unknown, _) = try await read("/api/books/\(UUID())/download", router: router, token: token)
        XCTAssertEqual(guessed.status, 404)
        XCTAssertEqual(guessed.body, unknown.body)
        XCTAssertNil(guessed.headers["content-disposition"])
    }

    func testDownloadStreamsInBoundedWritesWithSafeUTF8AttachmentName() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let book = TransferLibraryBook(id: UUID(), title: "Title", byteCount: 1, isSecretVault: false)
        let body = Data((0..<(2 * 64 * 1024 + 37)).map { UInt8(truncatingIfNeeded: $0) })
        let file = try makeTempRoot().appendingPathComponent("book.txt")
        try body.write(to: file)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [book] },
            openBook: { id in
                XCTAssertEqual(id, book.id)
                return TransferBookDownload(book: book, filename: "제목\"\r\nX-Test: bad.txt",
                                            file: try FileHandle(forReadingFrom: file))
            },
            backupMetadata: { Data() }
        ))
        let (response, chunks) = try await read("/api/books/\(book.id)/download", router: router, token: token)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["content-type"], "application/octet-stream")
        XCTAssertEqual(response.headers["content-length"], String(body.count))
        XCTAssertEqual(response.body, body)
        assertCommonSecurityHeaders(response)
        XCTAssertNil(response.headers["x-test"])
        XCTAssertEqual(
            response.headers["content-disposition"],
            "attachment; filename=\"_________X-Test_ bad.txt\"; filename*=UTF-8''%EC%A0%9C%EB%AA%A9%22__X-Test%3A%20bad.txt"
        )
        XCTAssertTrue(try XCTUnwrap(chunks.first).suffix(4).elementsEqual(Data("\r\n\r\n".utf8)))
        XCTAssertGreaterThan(chunks.count, 2)
        XCTAssertTrue(chunks.dropFirst().allSatisfy { !$0.isEmpty && $0.count <= 64 * 1024 })
    }

    func testMalformedBookIDNeverReachesFileProvider() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [] },
            openBook: { _ in XCTFail("Non-ID input reached file provider"); return nil },
            backupMetadata: { Data() }
        ))
        for path in ["/api/books/not-an-id/download", "/api/books/%2E%2E/download",
                     "/api/books/../book.txt/download", "/api/books/a%2Fb/download"] {
            let (response, _) = try await read(path, router: router, token: token)
            XCTAssertEqual(response.status, 404)
        }
    }

    func testRevocationCancelsAndDrainsMidStreamBeforeReturning() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let registry = TransferDownloadRegistry()
        let body = Data(repeating: 0x41, count: 3 * 64 * 1024)
        let book = TransferLibraryBook(id: UUID(), title: "Book", byteCount: UInt64(body.count), isSecretVault: false)
        let file = try makeTempRoot().appendingPathComponent("book.txt")
        try body.write(to: file)
        let descriptor = try FileHandle(forReadingFrom: file)
        let provider = TransferLibraryProvider(
            listBooks: { [book] },
            openBook: { _ in TransferBookDownload(book: book, filename: "book.txt", file: descriptor) },
            backupMetadata: { Data() }
        )
        let router = try readRouter(auth, provider: provider, downloadRegistry: registry)
        let stalled = expectation(description: "second body write is pending")
        let drained = expectation(description: "revocation drains the pending write")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let request = "GET /api/books/\(book.id)/download HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\n\r\n"
        let conn = MockTransferConnection(chunks: [Data(request.utf8)], remoteHost: "192.0.2.1") { index in
            if index == 2 {
                stalled.fulfill()
                for await _ in gate.stream {}
                try Task.checkCancellation()
            }
        }
        let download = Task { await router.serve(conn) }
        await fulfillment(of: [stalled], timeout: 5)
        let revoking = Task<TransferDownloadRegistry.Revocation, Never> {
            let block = await registry.revokeDownloads(for: [book.id])
            XCTAssertTrue(conn.isCancelled, "The transport must be closed before the vault move can start.")
            let descriptorClosed: Bool
            do {
                _ = try descriptor.offset()
                descriptorClosed = false
            } catch {
                descriptorClosed = true
            }
            XCTAssertTrue(descriptorClosed, "The file must be closed before the vault move can start.")
            let writes = conn.sentChunks
            XCTAssertEqual(writes.count, 2, "Only the response head and the first body chunk may be sent.")
            XCTAssertEqual(writes.last, Data(body.prefix(64 * 1024)))
            drained.fulfill()
            return block
        }
        await fulfillment(of: [drained], timeout: 5)
        gate.continuation.finish()
        let block = await revoking.value
        await download.value
        await registry.liftRevocation(block)
    }

    func testRevokedBookReturnsNotFoundWithoutOpeningUntilAllRevocationsLift() async throws {
        actor Opens {
            private(set) var count = 0
            func record() { count += 1 }
        }
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let registry = TransferDownloadRegistry()
        let opens = Opens()
        let book = TransferLibraryBook(id: UUID(), title: "Book", byteCount: 1, isSecretVault: false)
        let file = try makeTempRoot().appendingPathComponent("book.txt")
        let body = Data("a".utf8)
        try body.write(to: file)
        let provider = TransferLibraryProvider(
            listBooks: { [book] },
            openBook: { id in
                guard id == book.id else { return nil }
                await opens.record()
                return TransferBookDownload(book: book, filename: "book.txt", file: try FileHandle(forReadingFrom: file))
            },
            backupMetadata: { Data() }
        )
        let router = try readRouter(auth, provider: provider, downloadRegistry: registry)
        let path = "/api/books/\(book.id)/download"
        let (missing, _) = try await read("/api/books/\(UUID())/download", router: router, token: token)
        let first = await registry.revokeDownloads(for: [book.id])
        let second = await registry.revokeDownloads(for: [book.id])
        let (blocked, _) = try await read(path, router: router, token: token)
        XCTAssertEqual(blocked.status, 404)
        XCTAssertEqual(blocked.body, missing.body)
        await registry.liftRevocation(first)
        let (stillBlocked, _) = try await read(path, router: router, token: token)
        XCTAssertEqual(stillBlocked.status, 404)
        let attemptsWhileBlocked = await opens.count
        XCTAssertEqual(attemptsWhileBlocked, 0)

        await registry.liftRevocation(second)
        let (reopened, _) = try await read(path, router: router, token: token)
        XCTAssertEqual(reopened.status, 200)
        XCTAssertEqual(reopened.body, body)
    }

    func testNativeAttachmentHandoffRequiresSameOriginAndBodyToken() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let book = TransferLibraryBook(id: UUID(), title: "Book", byteCount: 1, isSecretVault: false)
        let vault = TransferLibraryBook(id: UUID(), title: "Vault", byteCount: 1, isSecretVault: true)
        let file = try makeTempRoot().appendingPathComponent("book.epub")
        let bytes = Data(repeating: 1, count: 64 * 1024 + 5)
        try bytes.write(to: file)
        let backup = Data(#"{"books":[]}"#.utf8)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [book, vault] },
            openBook: { id in
                guard let result = [book, vault].first(where: { $0.id == id }) else { return nil }
                return TransferBookDownload(book: result, filename: "book.epub", file: try FileHandle(forReadingFrom: file))
            },
            backupMetadata: { backup }
        ))
        let url = "/api/books/\(book.id)/download/handoff"
        let sameOrigin = "Origin: http://localhost\r\n"
        func post(
            _ path: String, origin: String = "Origin: http://localhost\r\n",
            body: String, host: String = "localhost", peer: String = "192.0.2.1"
        ) async throws -> (ParsedHTTPResponse, [Data]) {
            let head = "POST \(path) HTTP/1.1\r\nHost: \(host)\r\n\(origin)"
                + "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
            let conn = MockTransferConnection(chunks: [Data(head.utf8), Data(body.utf8)], remoteHost: peer)
            await router.serve(conn)
            return (try parseResponse(conn.sentData), conn.sentChunks)
        }

        let form = "token=\(token)"
        let (download, writes) = try await post(url, body: form)
        XCTAssertEqual(download.status, 200)
        XCTAssertTrue(try XCTUnwrap(download.headers["content-disposition"]).hasPrefix("attachment;"))
        XCTAssertEqual(download.body, bytes)
        XCTAssertGreaterThan(writes.count, 2)
        let (metadata, _) = try await post("/api/backup/metadata/handoff", body: form)
        XCTAssertEqual(metadata.status, 200)
        XCTAssertEqual(metadata.body, backup)
        for origin in ["", "Origin: null\r\n", "Origin: http://localhost:81\r\n",
                       sameOrigin + "Sec-Fetch-Site: cross-site\r\n"] {
            let (denied, _) = try await post(url, origin: origin, body: form)
            XCTAssertEqual(denied.status, 403)
        }
        let (badHost, _) = try await post(url, origin: "Origin: http://other.local\r\n", body: form, host: "other.local")
        XCTAssertEqual(badHost.status, 403)
        let (wrongPeer, _) = try await post(url, body: form, peer: "192.0.2.2")
        XCTAssertEqual(wrongPeer.status, 401)
        let (missing, _) = try await post(url, body: "token=")
        XCTAssertEqual(missing.status, 401)
        let (query, _) = try await post(url + "?token=example", body: form)
        XCTAssertEqual(query.status, 400)
        let (secret, _) = try await post("/api/books/\(vault.id)/download/handoff", body: form)
        XCTAssertEqual(secret.status, 404)
        XCTAssertNil(secret.headers["content-disposition"])
    }

    func testHandoffErrorsProvideInPageRecoveryWhileGetStillReturnsJSON() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [] }, openBook: { _ in nil }, backupMetadata: { Data() }
        ))
        let path = "/api/books/\(UUID())/download"
        let form = "token=\(token)"
        let post = "POST \(path)/handoff HTTP/1.1\r\nHost: localhost\r\nOrigin: http://localhost\r\n"
            + "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: \(form.utf8.count)\r\n\r\n\(form)"

        let root = MockTransferConnection(chunks: [Data("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)])
        await router.serve(root)
        let page = try parseResponse(root.sentData).bodyString
        let frame = try XCTUnwrap(page.range(of: #"<iframe[^>]+name="([^"]+)"[^>]*>"#, options: .regularExpression))
        let name = try XCTUnwrap(page[frame].components(separatedBy: "name=\"").last?.split(separator: "\"").first)
        XCTAssertNotNil(page.range(of: #"<form[^>]+method="post"[^>]+target="\#(name)"[^>]*>"#, options: .regularExpression))

        for (status, recovery) in [(404, "최신 서재 목록"), (401, "새 PIN")] {
            if status == 401 { auth.endSession() }
            let conn = MockTransferConnection(chunks: [Data(post.utf8)], remoteHost: "192.0.2.1")
            await router.serve(conn)
            let response = try parseResponse(conn.sentData)
            XCTAssertEqual(response.status, status)
            XCTAssertEqual(response.headers["content-type"], "text/html; charset=utf-8")
            XCTAssertNil(response.headers["content-disposition"])
            let csp = try XCTUnwrap(response.headers["content-security-policy"]).components(separatedBy: "; ")
            XCTAssertTrue(csp.contains("frame-ancestors 'self'"))
            XCTAssertTrue(csp.contains("default-src 'none'"))
            XCTAssertTrue(response.bodyString.contains("data-transfer-error=\"\(status)\""))
            XCTAssertTrue(response.bodyString.contains(recovery))
            XCTAssertTrue(response.bodyString.contains("href=\"/\""))
            XCTAssertFalse(response.bodyString.contains(token))

            let (api, _) = try await read(path, router: router, token: token)
            XCTAssertEqual(api.status, status)
            XCTAssertEqual(api.headers["content-type"], "application/json; charset=utf-8")
        }
    }

    func testReadActivityNotifiesAfterAuthenticationAndAfterAttachmentWrite() async throws {
        actor ActivityLog {
            var events: [TransferHTTPRouter.ReadActivity] = []
            func add(_ event: TransferHTTPRouter.ReadActivity) { events.append(event) }
        }
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let backup = Data(#"{"books":[]}"#.utf8)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [] }, openBook: { _ in nil }, backupMetadata: { backup }
        ))
        let log = ActivityLog()
        let unauthenticated = MockTransferConnection(chunks: [
            Data("GET /api/books HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
        ], remoteHost: "192.0.2.1")
        await router.serve(unauthenticated, onReadActivity: { await log.add($0) })
        let rejected = await log.events
        XCTAssertTrue(rejected.isEmpty)

        let tokenHeaders = "Host: localhost\r\nX-Transfer-Token: \(token)\r\n\r\n"
        let list = MockTransferConnection(chunks: [
            Data("GET /api/books HTTP/1.1\r\n\(tokenHeaders)".utf8)
        ], remoteHost: "192.0.2.1")
        await router.serve(list, onReadActivity: { await log.add($0) })
        let listing = await log.events
        XCTAssertEqual(listing, [.authenticatedRead])

        let download = MockTransferConnection(chunks: [
            Data("GET /api/backup/metadata HTTP/1.1\r\n\(tokenHeaders)".utf8)
        ], remoteHost: "192.0.2.1")
        await router.serve(download, onReadActivity: { event in
            if event == .downloadStarted { XCTAssertTrue(download.sentData.isEmpty) }
            if event == .downloadCompleted { XCTAssertTrue(download.sentData.suffix(backup.count).elementsEqual(backup)) }
            await log.add(event)
        })
        let activity = await log.events
        XCTAssertEqual(activity, [.authenticatedRead, .authenticatedRead, .downloadStarted, .downloadCompleted])
    }

    func testAttachmentTruncatesWholeGraphemesAndPreservesExtension() {
        let longASCII = String(repeating: "a", count: 180) + ".epub"
        let graphemeBoundary = String(repeating: "a", count: 174) + "e\u{301} filename.epub"
        for (filename, asciiCount) in [(longASCII, 175), (graphemeBoundary, 174)] {
            let expected = String(repeating: "a", count: asciiCount) + ".epub"
            XCTAssertEqual(
                TransferAttachment.contentDisposition(filename: filename),
                "attachment; filename=\"\(expected)\"; filename*=UTF-8''\(expected)"
            )
        }
    }

    func testAttachmentFindsExtensionAfterMalayalamPrependScalar() {
        let shortStem = String(repeating: "a", count: 172)
        XCTAssertEqual(
            TransferAttachment.contentDisposition(filename: shortStem + "\u{0D4E}.epub"),
            "attachment; filename=\"\(shortStem)___.epub\"; filename*=UTF-8''\(shortStem)%E0%B5%8E.epub"
        )
        let longStem = String(repeating: "a", count: 174)
        XCTAssertEqual(
            TransferAttachment.contentDisposition(filename: longStem + "\u{0D4E}.epub"),
            "attachment; filename=\"\(longStem).epub\"; filename*=UTF-8''\(longStem).epub"
        )
    }

    func testValidTokenDownloadsMetadataAsJSONAttachment() async throws {
        let auth = TransferSessionAuth()
        let token = try readToken(auth)
        let backup = Data(#"{"version":1,"books":[]}"#.utf8)
        let router = try readRouter(auth, provider: TransferLibraryProvider(
            listBooks: { [] },
            openBook: { _ in nil },
            backupMetadata: { backup }
        ))
        let (response, _) = try await read("/api/backup/metadata", router: router, token: token)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertTrue(try XCTUnwrap(response.headers["content-disposition"]).hasPrefix("attachment;"))
        XCTAssertEqual(response.body, backup)
        assertCommonSecurityHeaders(response)
    }

    private func readToken(_ auth: TransferSessionAuth) throws -> String {
        let pin = auth.startSession()
        let token: String?
        if case .granted(let granted) = auth.authenticate(pin: pin, client: "192.0.2.1") { token = granted }
        else { token = nil }
        return try XCTUnwrap(token)
    }

    private func readRouter(
        _ auth: TransferSessionAuth, provider: TransferLibraryProvider,
        downloadRegistry: TransferDownloadRegistry = TransferDownloadRegistry()
    ) throws -> TransferHTTPRouter {
        TransferHTTPRouter(
            auth: auth, policy: UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024),
            temporaryDirectory: try makeTempRoot(), isAllowedHost: { $0 == "localhost" }, library: provider,
            downloadRegistry: downloadRegistry
        ) { _ in .accepted(message: "ok") }
    }

    private func read(
        _ path: String,
        router: TransferHTTPRouter,
        token: String?,
        extraHeaders: String = "",
        authority: String = "localhost",
        host: String = "192.0.2.1"
    ) async throws -> (ParsedHTTPResponse, [Data]) {
        let tokenHeader = token.map { "X-Transfer-Token: \($0)\r\n" } ?? ""
        let request = "GET \(path) HTTP/1.1\r\nHost: \(authority)\r\n\(tokenHeader)\(extraHeaders)\r\n"
        let connection = MockTransferConnection(chunks: [Data(request.utf8)], remoteHost: host)
        await router.serve(connection)
        return (try parseResponse(connection.sentData), connection.sentChunks)
    }

    func testRoutingMethodsUnknownPathsAndParseErrors() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { _ in
            .accepted(message: "ok")
        }

        let cases: [(String, Int)] = [
            ("GET /unknown HTTP/1.1\r\nHost: localhost\r\n\r\n", 404),
            ("GET /favicon.ico HTTP/1.1\r\nHost: localhost\r\n\r\n", 404),
            ("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n", 405),
            ("GET /api/auth HTTP/1.1\r\nHost: localhost\r\n\r\n", 405),
            ("GET /api/upload HTTP/1.1\r\nHost: localhost\r\n\r\n", 405),
            ("PUT /api/upload HTTP/1.1\r\nHost: localhost\r\n\r\n", 405),
            ("GET / HTTP/2.0\r\n\r\n", 505),
            ("POST /api/auth HTTP/1.1\r\nHost: localhost\r\n\r\n", 411),
            ("POST /api/upload HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n", 501),
            ("GET / HTTP/1.1\r\nHost: localhost\r\n", 400),
            ("GET / HTTP/1.1\r\n\r\n", 400),
            ("GET /#fragment HTTP/1.1\r\nHost: localhost\r\n\r\n", 400),
        ]

        for (raw, expectedStatus) in cases {
            let conn = MockTransferConnection(chunks: [Data(raw.utf8)])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, expectedStatus, "Request: \(raw)")
            assertCommonSecurityHeaders(resp)
        }
    }

    func testAuthEndpointJSONFormLockoutAndOversizedBody() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { _ in
            .accepted(message: "ok")
        }

        do {
            let body = #"{"pin":"123456"}"#
            let req = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            let conn = MockTransferConnection(chunks: [Data(req.utf8)])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 503)
        }

        let pin1 = auth.startSession()
        do {
            let body = #"{"pin":"\#(pin1)"}"#
            let req = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            let conn = MockTransferConnection.split(Data(req.utf8), chunkSize: 3)
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 200)
            let json = try resp.jsonObject()
            let token = try XCTUnwrap(json["token"] as? String)
            XCTAssertTrue(auth.isValid(token: token))
        }

        let pin2 = try XCTUnwrap(auth.pin)
        do {
            let body = "pin=\(pin2)"
            let req = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            let conn = MockTransferConnection(chunks: [Data(req.utf8)])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 415)
            XCTAssertEqual(auth.pin, pin2)
        }

        do {
            let head = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 5000\r\n\r\n"
            let conn = MockTransferConnection(chunks: [Data(head.utf8)], closeAtEnd: false)
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 413)
            XCTAssertEqual(conn.receiveCalls, 1)
        }

        let wrong = auth.pin == "000000" ? "999999" : "000000"
        for attempt in 1...5 {
            let body = #"{"pin":"\#(wrong)"}"#
            let req = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            let conn = MockTransferConnection(chunks: [Data(req.utf8)])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            if attempt < 5 {
                XCTAssertEqual(resp.status, 401)
            } else {
                XCTAssertEqual(resp.status, 429)
                XCTAssertEqual(resp.headers["retry-after"], "30")
            }
        }
    }

    func testUnauthorizedUploadRejectedBeforeReadingBodyWithNoTempFiles() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        _ = auth.startSession()
        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { file in
            spy.record(file)
        }

        let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: forged-token\r\nX-Filename: book.txt\r\nContent-Length: 500\r\n\r\n"
        let conn = MockTransferConnection(chunks: [Data(head.utf8)], closeAtEnd: false)
        await router.serve(conn)

        let resp = try parseResponse(conn.sentData)
        XCTAssertEqual(resp.status, 401)
        XCTAssertEqual(conn.receiveCalls, 1)
        XCTAssertTrue(spy.captures.isEmpty)
        try assertNoTempArtifacts(under: tempRoot)
    }

    func testUploadTokenIsBoundToPeerThatAuthenticatedThroughRouter() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { spy.record($0) }
        let clientA = "192.0.2.10"
        let clientB = "192.0.2.11"
        let body = #"{"pin":"\#(auth.startSession())"}"#
        let authRequest = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let authConnection = MockTransferConnection(chunks: [Data(authRequest.utf8)], remoteHost: clientA)
        await router.serve(authConnection)
        let authResponse = try parseResponse(authConnection.sentData)
        XCTAssertEqual(authResponse.status, 200)
        let token = try XCTUnwrap(authResponse.jsonObject()["token"] as? String)

        let uploadHead = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\n"
            + "X-Forwarded-For: \(clientA)\r\nX-Filename: book.txt\r\nContent-Length: 5\r\n\r\n"
        for peer in [clientB, nil] {
            let replay = MockTransferConnection(
                chunks: [Data(uploadHead.utf8), Data("hello".utf8)],
                remoteHost: peer
            )
            await router.serve(replay)
            XCTAssertEqual(try parseResponse(replay.sentData).status, 401)
            XCTAssertEqual(replay.receiveCalls, 1)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }

        let upload = MockTransferConnection(chunks: [Data((uploadHead + "hello").utf8)], remoteHost: clientA)
        await router.serve(upload)
        XCTAssertEqual(try parseResponse(upload.sentData).status, 200)
        XCTAssertEqual(spy.captures.map(\.fileBytes), [Data("hello".utf8)])
        try assertNoTempArtifacts(under: tempRoot)
    }

    func testRawUploadSuccessAndCleanupWithNFCKoreanFilename() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        guard case .granted(let token) = auth.authenticate(pin: pin) else {
            return XCTFail("Expected token")
        }

        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 4096)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { file in
            spy.record(file)
        }

        let nfdName = "한글 책.txt"
        let encodedName = try XCTUnwrap(nfdName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        let payload = Data("첫 번째 줄\n두 번째 줄\n".utf8)

        let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nX-Filename: \(encodedName)\r\nContent-Length: \(payload.count)\r\n\r\n"
        var full = Data(head.utf8)
        full.append(payload)

        let conn = MockTransferConnection.split(full, chunkSize: 7)
        await router.serve(conn)

        let resp = try parseResponse(conn.sentData)
        XCTAssertEqual(resp.status, 200)
        let json = try resp.jsonObject()
        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual(json["message"] as? String, "가져오기 완료")

        XCTAssertEqual(spy.captures.count, 1)
        let capture = spy.captures[0]
        XCTAssertEqual(capture.originalFileName, nfdName.precomposedStringWithCanonicalMapping)
        XCTAssertEqual(capture.fileURL.lastPathComponent, nfdName.precomposedStringWithCanonicalMapping)
        XCTAssertEqual(capture.fileURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL, tempRoot.standardizedFileURL)
        XCTAssertEqual(capture.byteCount, UInt64(payload.count))
        XCTAssertEqual(capture.fileBytes, payload)

        try assertNoTempArtifacts(under: tempRoot)
    }

    func testRawUploadRejectedOutcomeReturns422AndDisallowedExtensionRejected415() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        guard case .granted(let token) = auth.authenticate(pin: pin) else {
            return XCTFail("Expected token")
        }

        let spy = UploadSpy()
        spy.outcome = .rejected(message: "손상된 파일입니다.")
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 100)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { file in
            spy.record(file)
        }

        do {
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nX-Filename: malware.exe\r\nContent-Length: 10\r\n\r\n"
            let conn = MockTransferConnection(chunks: [Data(head.utf8)], closeAtEnd: false)
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 415)
            XCTAssertTrue(spy.captures.isEmpty)
        }

        do {
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nX-Filename: big.txt\r\nContent-Length: 101\r\n\r\n"
            let conn = MockTransferConnection(chunks: [Data(head.utf8)], closeAtEnd: false)
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 413)
            XCTAssertTrue(spy.captures.isEmpty)
        }

        do {
            let body = Data("hello".utf8)
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nX-Filename: book.txt\r\nContent-Length: \(body.count)\r\n\r\n"
            var full = Data(head.utf8)
            full.append(body)
            let conn = MockTransferConnection(chunks: [full])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 422)
            let json = try resp.jsonObject()
            XCTAssertEqual(json["ok"] as? Bool, false)
            XCTAssertEqual(json["message"] as? String, "손상된 파일입니다.")
            try assertNoTempArtifacts(under: tempRoot)
        }
    }

    func testMultipartUploadWithSplitBoundaryAndInternalFalseBoundary() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        guard case .granted(let token) = auth.authenticate(pin: pin) else {
            return XCTFail("Expected token")
        }

        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["epub"], maxBytes: 4096)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { file in
            spy.record(file)
        }

        let boundary = "----TestBoundary42"
        let filePayload = Data("PK\u{03}\u{04}epub-data\r\n--\(boundary)FAKE-more-bytes".utf8)

        var multipartBody = Data()
        multipartBody.append(Data("--\(boundary)\r\n".utf8))
        multipartBody.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"fallback.epub\"; filename*=UTF-8''%EC%86%8C%EC%84%A4.epub\r\n".utf8))
        multipartBody.append(Data("Content-Type: application/epub+zip\r\n\r\n".utf8))
        multipartBody.append(filePayload)
        multipartBody.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=\"\(boundary)\"\r\nContent-Length: \(multipartBody.count)\r\n\r\n"
        var full = Data(head.utf8)
        full.append(multipartBody)

        let conn = MockTransferConnection.split(full, chunkSize: 1)
        await router.serve(conn)

        let resp = try parseResponse(conn.sentData)
        XCTAssertEqual(resp.status, 200)
        XCTAssertEqual(spy.captures.count, 1)
        XCTAssertEqual(spy.captures[0].originalFileName, "소설.epub")
        XCTAssertEqual(spy.captures[0].fileBytes, filePayload)
        XCTAssertEqual(spy.captures[0].byteCount, UInt64(filePayload.count))
        try assertNoTempArtifacts(under: tempRoot)
    }

    func testMultipartLimitExceededAndMalformedCasesLeaveNoTempFiles() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        guard case .granted(let token) = auth.authenticate(pin: pin) else {
            return XCTFail("Expected token")
        }

        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 10)
        let limits = TransferHTTPLimits(multipartOverheadBytes: 512)
        let router = TransferHTTPRouter(auth: auth, policy: policy, limits: limits, temporaryDirectory: tempRoot) { file in
            spy.record(file)
        }

        do {
            let boundary = "B1"
            var body = Data()
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\n".utf8))
            body.append(Data("12345678901".utf8))
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))

            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=\(boundary)\r\nContent-Length: \(body.count)\r\n\r\n"
            var full = Data(head.utf8)
            full.append(body)

            let conn = MockTransferConnection.split(full, chunkSize: 5)
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 413)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }

        do {
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=B1\r\nContent-Length: 523\r\n\r\n"
            let conn = MockTransferConnection(chunks: [Data(head.utf8)], closeAtEnd: false)
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 413)
            XCTAssertEqual(conn.receiveCalls, 1)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }

        do {
            let boundary = "B2"
            var body = Data()
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"f1\"; filename=\"a.txt\"\r\n\r\nhello\r\n".utf8))
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"f2\"; filename=\"b.txt\"\r\n\r\nworld\r\n".utf8))
            body.append(Data("--\(boundary)--\r\n".utf8))

            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=\(boundary)\r\nContent-Length: \(body.count)\r\n\r\n"
            var full = Data(head.utf8)
            full.append(body)

            let conn = MockTransferConnection(chunks: [full])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 400)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }

        do {
            let boundary = "B3"
            let body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhi\r\n--\(boundary)--\r\n".utf8)
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=\(boundary)\r\nContent-Length: \(body.count)\r\n\r\n"
            var full = Data(head.utf8)
            full.append(body)

            let conn = MockTransferConnection(chunks: [full])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 400)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }

        do {
            let boundary = "B4"
            let body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nhello".utf8)
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=\(boundary)\r\nContent-Length: \(body.count)\r\n\r\n"
            var full = Data(head.utf8)
            full.append(body)

            let conn = MockTransferConnection(chunks: [full])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 400)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }
    }

    private func serveMultipart(
        _ body: String,
        missingBytes: Int = 0,
        chunkSize: Int = 1,
        overhead: Int = 1024
    ) async throws -> (status: Int?, files: [UploadSpy.Capture]) {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        guard case .granted(let token) = auth.authenticate(pin: auth.startSession()) else {
            XCTFail("No upload token was issued")
            return (nil, [])
        }
        let spy = UploadSpy()
        let router = TransferHTTPRouter(
            auth: auth,
            policy: UploadPolicy(allowedExtensions: ["txt"], maxBytes: 4096),
            limits: TransferHTTPLimits(multipartOverheadBytes: overhead),
            temporaryDirectory: tempRoot
        ) { spy.record($0) }
        let request = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\n"
            + "Content-Type: multipart/form-data; boundary=test-boundary\r\n"
            + "Content-Length: \(body.utf8.count + missingBytes)\r\n\r\n" + body
        let connection = MockTransferConnection.split(Data(request.utf8), chunkSize: chunkSize)
        await router.serve(connection)
        try assertNoTempArtifacts(under: tempRoot)
        let status = connection.sentData.isEmpty ? nil : try parseResponse(connection.sentData).status
        return (status, spy.captures)
    }

    private let multipartFile = "--test-boundary\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nhello"
        + "\r\n--test-boundary--"

    func testMultipartDisconnectAfterClosingDelimiterDoesNotImport() async throws {
        let result = try await serveMultipart(multipartFile + "\r\npartial epilogue", missingBytes: 3)
        XCTAssertNil(result.status)
        XCTAssertTrue(result.files.isEmpty)
    }

    func testMultipartRejectsGarbageOnClosingDelimiterLine() async throws {
        for invalidSuffix in ["garbage", " \tgarbage\r\n", "\n", "\r"] {
            let result = try await serveMultipart(multipartFile + invalidSuffix)
            XCTAssertEqual(result.status, 400, "Suffix: \(invalidSuffix.debugDescription)")
            XCTAssertTrue(result.files.isEmpty)
        }
    }

    func testMultipartAcceptsClosingPaddingAndConsumesEpilogue() async throws {
        for suffix in ["", " \t", " \t\r\nmultichunk epilogue"] {
            let result = try await serveMultipart(multipartFile + suffix)
            XCTAssertEqual(result.status, 200)
            XCTAssertEqual(result.files.map(\.fileBytes), [Data("hello".utf8)])
        }
    }

    func testMultipartPreambleLimitIsSplitIndependent() async throws {
        let initial = "--test-boundaryNO\r\n--test-boundaryNO"
        let preamble = initial + String(repeating: "p", count: 1024 - initial.utf8.count)
        for chunkSize in [1, 9, 4096] {
            let accepted = try await serveMultipart(preamble + "\r\n" + multipartFile, chunkSize: chunkSize)
            XCTAssertEqual(accepted.status, 200, "Chunk size: \(chunkSize)")
            XCTAssertEqual(accepted.files.map(\.fileBytes), [Data("hello".utf8)])

            let rejected = try await serveMultipart(preamble + "p\r\n" + multipartFile, chunkSize: chunkSize)
            XCTAssertEqual(rejected.status, 400, "Chunk size: \(chunkSize)")
            XCTAssertTrue(rejected.files.isEmpty)
        }
    }

    func testConnectionClosedMidBodyAndTaskCancellationCleanup() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        guard case .granted(let token) = auth.authenticate(pin: pin) else {
            return XCTFail("Expected token")
        }

        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 4096)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { file in
            spy.record(file)
        }

        do {
            let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nX-Filename: partial.txt\r\nContent-Length: 100\r\n\r\nhello"
            let conn = MockTransferConnection(chunks: [Data(head.utf8)], closeAtEnd: true)
            await router.serve(conn)
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }

        do {
            let head = Data("POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\nX-Filename: cancel.txt\r\nContent-Length: 100\r\n\r\nhello".utf8)
            let conn = MockTransferConnection(steps: [
                .chunk(head),
                .waitBeforeChunk(Data("world".utf8), delayNanoseconds: 500_000_000),
            ])
            let task = Task {
                await router.serve(conn)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
            task.cancel()
            await task.value
            XCTAssertTrue(spy.captures.isEmpty)
            try assertNoTempArtifacts(under: tempRoot)
        }
    }

    func testSpoofedHostIsRejectedWith403() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(
            auth: auth,
            policy: policy,
            temporaryDirectory: tempRoot,
            isAllowedHost: { $0 == "192.168.1.10:54321" }
        ) { _ in
            .accepted(message: "ok")
        }

        let rejectedRequests = [
            "GET / HTTP/1.1\r\nHost: evil.example:54321\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: 192.168.1.10:9999\r\n\r\n",
            "GET / HTTP/1.0\r\n\r\n",
            "POST /api/auth HTTP/1.1\r\nHost: evil.example\r\nContent-Type: application/json\r\nContent-Length: 16\r\n\r\n{\"pin\":\"\(pin)\"}",
        ]
        for raw in rejectedRequests {
            let conn = MockTransferConnection(chunks: [Data(raw.utf8)])
            await router.serve(conn)
            let resp = try parseResponse(conn.sentData)
            XCTAssertEqual(resp.status, 403, "Request: \(raw)")
        }
        XCTAssertEqual(auth.pin, pin)

        let allowed = MockTransferConnection(chunks: [Data("GET / HTTP/1.1\r\nHost: 192.168.1.10:54321\r\n\r\n".utf8)])
        await router.serve(allowed)
        XCTAssertEqual(try parseResponse(allowed.sentData).status, 200)

        let perServeRouter = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { _ in
            .accepted(message: "ok")
        }
        let spoofedPerServe = MockTransferConnection(chunks: [Data("GET / HTTP/1.1\r\nHost: attacker.local:54321\r\n\r\n".utf8)])
        await perServeRouter.serve(spoofedPerServe, isAllowedHost: { $0 == "192.168.1.10:54321" })
        XCTAssertEqual(try parseResponse(spoofedPerServe.sentData).status, 403)
    }

    func testPostRejectsCrossSiteFetchAndMismatchedOrigin() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        guard case .granted(let token) = auth.authenticate(pin: pin) else {
            return XCTFail("Expected token")
        }
        let nextPIN = try XCTUnwrap(auth.pin)
        let spy = UploadSpy()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { spy.record($0) }

        let authBody = #"{"pin":"\#(nextPIN)"}"#
        let blockedAuthRequests = [
            "POST /api/auth HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nSec-Fetch-Site: cross-site\r\nContent-Type: application/json\r\nContent-Length: \(authBody.utf8.count)\r\n\r\n\(authBody)",
            "POST /api/auth HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nOrigin: http://evil.example\r\nContent-Type: application/json\r\nContent-Length: \(authBody.utf8.count)\r\n\r\n\(authBody)",
            "POST /api/auth HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nOrigin: null\r\nContent-Type: application/json\r\nContent-Length: \(authBody.utf8.count)\r\n\r\n\(authBody)",
            "POST /api/auth HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nOrigin: https://192.168.1.10:54321\r\nContent-Type: application/json\r\nContent-Length: \(authBody.utf8.count)\r\n\r\n\(authBody)",
            "POST /api/auth HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nOrigin: http://192.168.1.10:9999\r\nContent-Type: application/json\r\nContent-Length: \(authBody.utf8.count)\r\n\r\n\(authBody)",
        ]
        for raw in blockedAuthRequests {
            let conn = MockTransferConnection(chunks: [Data(raw.utf8)])
            await router.serve(conn)
            XCTAssertEqual(try parseResponse(conn.sentData).status, 403, "Request: \(raw)")
        }
        XCTAssertEqual(auth.pin, nextPIN)

        let blockedUploadRequests = [
            "POST /api/upload HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nSec-Fetch-Site: cross-site\r\nX-Transfer-Token: \(token)\r\nX-Filename: a.txt\r\nContent-Length: 5\r\n\r\nhello",
            "POST /api/upload HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nOrigin: http://evil.example\r\nX-Transfer-Token: \(token)\r\nX-Filename: a.txt\r\nContent-Length: 5\r\n\r\nhello",
        ]
        for raw in blockedUploadRequests {
            let conn = MockTransferConnection(chunks: [Data(raw.utf8)])
            await router.serve(conn)
            XCTAssertEqual(try parseResponse(conn.sentData).status, 403, "Request: \(raw)")
        }
        XCTAssertTrue(spy.captures.isEmpty)
        try assertNoTempArtifacts(under: tempRoot)

        let allowedAuth = "POST /api/auth HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nSec-Fetch-Site: same-origin\r\nOrigin: http://192.168.1.10:54321\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(authBody.utf8.count)\r\n\r\n\(authBody)"
        let allowedAuthConn = MockTransferConnection(chunks: [Data(allowedAuth.utf8)])
        await router.serve(allowedAuthConn)
        XCTAssertEqual(try parseResponse(allowedAuthConn.sentData).status, 200)

        let allowedUpload = "POST /api/upload HTTP/1.1\r\nHost: 192.168.1.10:54321\r\nSec-Fetch-Site: same-origin\r\nOrigin: http://192.168.1.10:54321\r\nX-Transfer-Token: \(token)\r\nX-Filename: a.txt\r\nContent-Length: 5\r\n\r\nhello"
        let allowedUploadConn = MockTransferConnection(chunks: [Data(allowedUpload.utf8)])
        await router.serve(allowedUploadConn)
        XCTAssertEqual(try parseResponse(allowedUploadConn.sentData).status, 200)
        XCTAssertEqual(spy.captures.map(\.fileBytes), [Data("hello".utf8)])
        try assertNoTempArtifacts(under: tempRoot)
    }

    func testAuthRejectsNonJSONContentTypes() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth()
        let pin = auth.startSession()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { _ in
            .accepted(message: "ok")
        }

        let formBody = "pin=\(pin)"
        let jsonBody = #"{"pin":"\#(pin)"}"#
        let rejectedCases = [
            "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(formBody.utf8.count)\r\n\r\n\(formBody)",
            "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: \(jsonBody.utf8.count)\r\n\r\n\(jsonBody)",
            "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(jsonBody.utf8.count)\r\n\r\n\(jsonBody)",
            "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 5000\r\n\r\n",
        ]
        for raw in rejectedCases {
            let conn = MockTransferConnection(chunks: [Data(raw.utf8)])
            await router.serve(conn)
            XCTAssertEqual(try parseResponse(conn.sentData).status, 415, "Request: \(raw)")
            XCTAssertEqual(conn.receiveCalls, 1)
        }
        XCTAssertEqual(auth.pin, pin)
    }

    func testAuthRejectsMalformedJSONAndInvalidKeysWithoutConsumingAnAttempt() async throws {
        let tempRoot = try makeTempRoot()
        let auth = TransferSessionAuth(limits: .init(maxFailuresPerSession: 1))
        let pin = auth.startSession()
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 1024)
        let router = TransferHTTPRouter(auth: auth, policy: policy, temporaryDirectory: tempRoot) { _ in
            .accepted(message: "ok")
        }

        func post(_ body: Data) async throws -> ParsedHTTPResponse {
            let head = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\n\r\n"
            let conn = MockTransferConnection(chunks: [Data(head.utf8), body])
            await router.serve(conn)
            return try parseResponse(conn.sentData)
        }

        let invalidKey = Data(#"{"pin"#.utf8) + Data([0xFF]) + Data(#"":"1","pin":"1"}"#.utf8)
        let keys = [#"\q"#, #"\uZZZZ"#, #"\uD800"#, #"\uDC00"#, "\u{1}"]
        let invalidKeys = keys.map { Data(#"{"\#($0)":"1","pin":"1"}"#.utf8) }
        for body in [Data("{".utf8), Data(#"{"pin":123456}"#.utf8), invalidKey] + invalidKeys {
            let response = try await post(body)
            XCTAssertEqual(response.status, 400)
            XCTAssertEqual(try response.jsonObject()["message"] as? String, "PIN 요청 형식이 올바르지 않습니다.")
            XCTAssertEqual(auth.pin, pin)
        }

        let response = try await post(Data(#"{"pin":"\#(pin)"}"#.utf8))
        XCTAssertEqual(response.status, 200)
    }
}
