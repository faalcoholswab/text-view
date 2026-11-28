import Foundation
import ReaderCore
import RemoteKit
import XCTest

final class RemoteRangeReaderTests: XCTestCase {
    func testHTTPBlocksAlignAcrossBoundaryEvictLeastRecentlyUsedAndClampToEOF() async throws {
        let transport = RangeHTTPMock(size: 786_449)
        let reader = try await open(transport, cacheBlocks: 2)
        XCTAssertEqual(reader.byteCount, 786_449)
        let across = try await reader.read(at: 262_143, count: 3)
        XCTAssertEqual(across, Data([0, 1, 1]))
        _ = try await reader.read(at: 19, count: 1) // Block 0 becomes most recently used.
        _ = try await reader.read(at: 524_288, count: 1)
        _ = try await reader.read(at: 36, count: 1)
        _ = try await reader.read(at: 262_145, count: 1) // Block 1 has been evicted.
        let eof = try await reader.read(at: 786_448, count: 1)
        XCTAssertEqual(eof, Data([3]))
        let log = await transport.requests
        XCTAssertEqual(log.compactMap { $0[header: "range"] }, [
            "bytes=0-0", "bytes=0-262143", "bytes=262144-524287",
            "bytes=524288-786431", "bytes=262144-524287", "bytes=786432-786448"
        ])
        XCTAssertTrue(log.allSatisfy { $0.method == "GET" && $0[header: "accept-encoding"] == "identity" })
        XCTAssertTrue(log.dropFirst().allSatisfy { $0[header: "if-match"] == "\"initial\"" })
    }

    func testChangedETagExplicitlyInvalidatesEvenCachedBlocks() async throws {
        let transport = RangeHTTPMock(size: 600_000, changedTagAt: 262_144)
        let reader = try await open(transport)
        _ = try await reader.read(at: 0, count: 1)
        for offset: UInt64 in [262_144, 0] {
            do {
                _ = try await reader.read(at: offset, count: 1)
                XCTFail("Accepted bytes from a changed representation")
            } catch {
                XCTAssertEqual(error as? RemoteRangeError, .representationChanged)
            }
        }
        let log = await transport.requests
        XCTAssertEqual(log.count, 3)
    }

    func testRangeProbeRequiresStrongTagOrModificationDate() async throws {
        let tags: [String?] = [nil, #"W/"weak""#, "unquoted", "*", #""first", "second""#]
        for tag in tags {
            var headers = ["content-range": "bytes 0-0/1"]
            headers["etag"] = tag
            let transport = MockHTTPTransport(replies: [.text(206, "a", headers: headers)])
            do {
                _ = try await open(transport)
                XCTFail("Opened an unversioned range reader")
            } catch {
                XCTAssertEqual(error as? RemoteRangeError, .rangeNotSupported)
            }
        }
    }

    func testTimestampOnlyRangeProbeRequiresEvidenceFromDate() async throws {
        let modified = "Sun, 06 Nov 1994 08:49:37 GMT"
        let dates: [String?] = [nil, "invalid", "Mon, 06 Nov 1994 08:49:38 GMT", modified, "Sun, 06 Nov 1994 08:49:36 GMT"]
        for date in dates {
            var fields = ["content-range": "bytes 0-0/1", "last-modified": modified]
            fields["date"] = date
            let transport = MockHTTPTransport(replies: [.text(206, "a", headers: fields)])
            do {
                _ = try await open(transport)
                XCTFail("Opened a range reader with a weak modification date")
            } catch {
                XCTAssertEqual(error as? RemoteRangeError, .rangeNotSupported)
            }
        }
    }

    func testDateOneSecondAfterLastModifiedQualifiesRangeProbe() async throws {
        let fields = ["content-range": "bytes 0-0/1", "last-modified": "Sun, 06 Nov 1994 08:49:37 GMT"]
        var dated = fields
        dated["date"] = "Sun, 06 Nov 1994 08:49:38 GMT"
        let transport = MockHTTPTransport(replies: [.text(206, "a", headers: dated), .text(206, "b", headers: fields)])
        let reader = try await open(transport)
        XCTAssertEqual(reader.byteCount, 1)
        do {
            _ = try await reader.read(at: 0, count: 1)
            XCTFail("Accepted a block after the response lost its strong validator")
        } catch {
            XCTAssertEqual(error as? RemoteRangeError, .representationChanged)
        }
    }

    func testModificationDateAndSizePinRangesWithoutStrongETag() async throws {
        let firstDate = "Sun, 06 Nov 1994 08:49:37 GMT"
        let laterDate = "Sun, 06 Nov 1994 08:49:38 GMT"
        let block = RemoteRangeReader.blockSize
        let size = block + 1
        let changes: [(String?, String, Int)] = [(#"W/"weak""#, laterDate, size), (nil, firstDate, size + 1)]
        for (tag, lastDate, lastSize) in changes {
            func headers(_ range: String, _ date: String) -> [String: String] {
                var fields = ["content-range": range, "last-modified": date, "date": "Sun, 06 Nov 1994 08:49:39 GMT"]
                fields["etag"] = tag
                return fields
            }
            let transport = MockHTTPTransport(replies: [
                .text(206, "a", headers: headers("bytes 0-0/\(size)", firstDate)),
                .status(206, headers: headers("bytes 0-\(block - 1)/\(size)", firstDate),
                        body: Data(repeating: 0x61, count: block)),
                .text(206, "b", headers: headers("bytes \(block)-\(block)/\(lastSize)", lastDate)),
            ])
            let reader = try await open(transport)
            _ = try await reader.read(at: 0, count: 1)
            for offset in [UInt64(block), 0] {
                do {
                    _ = try await reader.read(at: offset, count: 1)
                    XCTFail("Returned bytes after the representation changed")
                } catch {
                    XCTAssertEqual(error as? RemoteRangeError, .representationChanged)
                }
            }
            XCTAssertEqual(transport.requests.count, 3)
            XCTAssertTrue(transport.requests.allSatisfy { $0[header: "if-match"] == nil })
        }
    }

    func testHTTP200IsRejectedWithoutConsumingFullBody() async throws {
        let transport = RangeHTTPMock(size: 524_288_000, returnsFullBody: true)
        do {
            _ = try await open(transport)
            XCTFail("Accepted a full-body response")
        } catch {
            XCTAssertEqual(error as? RemoteRangeError, .rangeNotSupported)
        }
        let consumed = await transport.fullBodyBytes
        XCTAssertEqual(consumed, 0)
    }

    func testPublicRangeRequestsDropUnrecognizedHeadersOnHTTP() async throws {
        let server = try makeServer(.webDAV, "http://192.168.1.20/books")
        let url = server.endpoint.appendingPathComponent("book.cbz")
        let request = RemoteRangeRequest(.init(url: url, headerFields: [
            "X-API-Key": "fixture-key", "Cookie": "session=fixture", "Accept": "application/zip",
        ]))
        let transport = MockHTTPTransport(replies: [
            .status(206, headers: ["content-range": "bytes 0-0/1", "etag": #""v1""#], body: Data([42])),
            .status(206, headers: ["content-range": "bytes 0-0/1", "etag": #""v1""#], body: Data([42])),
        ])
        let reader = try await RemoteRangeReader.openHTTP(request, item: .init(serverID: server.id, key: "/books/book.cbz"),
                                                          on: server, credential: nil, transport: transport)
        let data = try await reader.read(at: 0, count: 1)
        XCTAssertEqual(data, Data([42]))
        XCTAssertEqual(transport.requests.count, 2)
        for exchange in transport.requests {
            XCTAssertNil(exchange[header: "x-api-key"])
            XCTAssertNil(exchange[header: "cookie"])
            XCTAssertEqual(exchange[header: "accept"], "application/zip")
        }
    }

    func testActiveBearerRangeReaderStopsSendingWhenSavedEndpointChangesOrDisappears() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://192.168.1.20/books"))
        for deleting in [false, true] {
            let server = try RemoteServer(name: "Library", kind: .webDAV, endpoint: endpoint,
                                          allowsUnencryptedCredentials: true)
            let item = RemoteItem.ID(serverID: server.id, key: "/books/book.cbz")
            let url = endpoint.appendingPathComponent("book.cbz")
            let request = RemoteRangeRequest(.init(url: url, headerFields: ["authorization": "Bearer fixture-token"]))
            let transport = MockHTTPTransport(replies: [
                .status(206, headers: ["content-range": "bytes 0-0/1", "etag": #""v1""#], body: Data([42])),
            ])
            let reader = try await RemoteRangeReader.openHTTP(request, item: item, on: server,
                                                              credential: nil, transport: transport)
            if deleting {
                RemoteHTTPConsent.shared.recordSavedServers([], removing: [server.id])
            } else {
                let moved = try RemoteServer(id: server.id, name: server.name, kind: server.kind,
                                             endpoint: endpoint.appendingPathComponent("other"),
                                             allowsUnencryptedCredentials: true)
                RemoteHTTPConsent.shared.recordSavedServers([moved], removing: [])
            }
            await assertThrows(.plaintextCredentialsNotAllowed) { _ = try await reader.read(at: 0, count: 1) }
            XCTAssertEqual(transport.requests.map { $0[header: "authorization"] }, ["Bearer fixture-token"])
        }
    }

    func testProviderBearerStaysOnServerOrigin() async throws {
        let server = try RemoteServer(name: "Test", kind: .kavita,
                                      endpoint: XCTUnwrap(URL(string: "https://server.example/")))
        let url = try XCTUnwrap(URL(string: "https://server.example/api/archive"))
        let request = RemoteRangeRequest(.init(url: url, headerFields: ["authorization": "Bearer book-token"]))
        let transport = RangeHTTPMock(size: 600_000, redirectAt: 262_144)
        let reader = try await RemoteRangeReader.openHTTP(request, item: .init(serverID: server.id, key: "chapter/1"),
                                                          on: server, credential: nil, transport: transport)
        do {
            _ = try await reader.read(at: 262_144, count: 1)
            XCTFail("Accepted a cross-origin redirect")
        } catch {
            XCTAssertEqual(error as? RemoteLibraryError, .redirectRejected)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.url), [url, url])
        XCTAssertEqual(requests.compactMap { $0[header: "authorization"] }, ["Bearer book-token", "Bearer book-token"])
    }

    func testSMBUsesFileAttributesAndAlignedOffsetReads() async throws {
        let transport = RangeSMBMock()
        let server = try RemoteServer(name: "Test", kind: .smb, endpoint: XCTUnwrap(URL(string: "smb://nas/share/books")))
        let item = RemoteItem.ID(serverID: server.id, key: "/share/books/issue%202.cbz")
        let credential = RemoteCredential(username: "reader", password: "test")
        let reader = try await RemoteRangeReader.openSMB(item, on: server, credential: credential, transport: transport)
        XCTAssertEqual(reader.byteCount, 262_149)
        let bytes = try await reader.read(at: 262_143, count: 6)
        XCTAssertEqual(bytes, Data([0, 1, 1, 1, 1, 1]))
        let log = await transport.calls
        let stat = RangeSMBMock.Call(path: ["books", "issue 2.cbz"], credential: credential, offset: nil, length: nil)
        XCTAssertEqual(log, [
            stat, stat,
            .init(path: ["books", "issue 2.cbz"], credential: credential, offset: 0, length: 262_144),
            stat, stat,
            .init(path: ["books", "issue 2.cbz"], credential: credential, offset: 262_144, length: 5), stat
        ])
    }

    func testSMBInvalidatesCachedBlocksOnSameSizeReplacementDuringRead() async throws {
        let transport = RangeSMBMock(changeDuringReadAt: 262_144)
        let server = try makeServer(.smb, "smb://nas/share/books")
        let item = RemoteItem.ID(serverID: server.id, key: "/share/books/issue%202.cbz")
        let reader = try await RemoteRangeReader.openSMB(item, on: server, credential: nil, transport: transport)
        _ = try await reader.read(at: 0, count: 1)
        for offset: UInt64 in [262_144, 0] {
            do {
                _ = try await reader.read(at: offset, count: 1)
                XCTFail("Returned bytes after the file was replaced")
            } catch {
                XCTAssertEqual(error as? RemoteRangeError, .representationChanged)
            }
        }
    }

    private func open(_ transport: any RemoteHTTPTransport, cacheBlocks: Int = 16) async throws -> RemoteRangeReader {
        let server = try RemoteServer(name: "Test", kind: .webDAV,
                                      endpoint: XCTUnwrap(URL(string: "https://dav.example/books/")))
        return try await RemoteRangeReader.openWebDAV(.init(serverID: server.id, key: "/books/test.cbz"),
                                                       on: server, credential: nil, transport: transport,
                                                       cacheBlocks: cacheBlocks)
    }
}

private actor RangeHTTPMock: RemoteHTTPTransport {
    let size: UInt64
    let changedTagAt: UInt64?
    let returnsFullBody: Bool
    let redirectAt: UInt64?
    private(set) var requests: [RemoteHTTPRequest] = []
    private(set) var fullBodyBytes = 0

    init(size: UInt64, changedTagAt: UInt64? = nil, returnsFullBody: Bool = false, redirectAt: UInt64? = nil) {
        self.size = size
        self.changedTagAt = changedTagAt
        self.returnsFullBody = returnsFullBody
        self.redirectAt = redirectAt
    }

    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        requests.append(request)
        if returnsFullBody {
            return RemoteHTTPStreamedResponse(
                response: .init(statusCode: 200, url: request.url, headerFields: ["content-length": "\(size)"]),
                body: AsyncThrowingStream(unfolding: { try await self.nextFullBodyChunk() })
            )
        }
        let range = request[header: "range"]?.dropFirst(6).split(separator: "-") ?? []
        guard range.count == 2, let first = UInt64(range[0]), let last = UInt64(range[1]) else {
            XCTFail("Missing byte range")
            throw RemoteLibraryError.invalidResponse
        }
        if first == redirectAt {
            return RemoteHTTPStreamedResponse(
                response: .init(statusCode: 302, url: request.url, headerFields: [
                    "location": "https://other.example/api/archive"
                ]), body: AsyncThrowingStream { $0.finish() }
            )
        }
        let end = min(last, size - 1)
        let data = Data(repeating: UInt8(first / 262_144), count: Int(end - first + 1))
        return RemoteHTTPStreamedResponse(
            response: .init(statusCode: 206, url: request.url, headerFields: [
                "content-range": "bytes \(first)-\(end)/\(size)",
                "content-length": "\(data.count)",
                "etag": changedTagAt == first ? "\"changed\"" : "\"initial\""
            ]), body: AsyncThrowingStream { continuation in
                continuation.yield(data)
                continuation.finish()
            }
        )
    }

    private func nextFullBodyChunk() throws -> Data? {
        try Task.checkCancellation()
        guard UInt64(fullBodyBytes) < size else { return nil }
        fullBodyBytes += 262_144
        return Data(count: 262_144)
    }
}

private actor RangeSMBMock: SMBTransport {
    struct Call: Equatable {
        let path: [String]
        let credential: RemoteCredential?
        let offset: UInt64?
        let length: Int?
    }

    private(set) var calls: [Call] = []
    private let changeDuringReadAt: UInt64?
    private var modifiedAt = Date(timeIntervalSince1970: 1)

    init(changeDuringReadAt: UInt64? = nil) {
        self.changeDuringReadAt = changeDuringReadAt
    }

    func contentsOfDirectory(at path: SMBPath, credential: RemoteCredential?) async throws -> [SMBDirectoryEntry] {
        XCTFail("A native stat is available")
        return []
    }

    func attributesOfItem(at path: SMBPath, credential: RemoteCredential?) async throws -> SMBDirectoryEntry {
        calls.append(.init(path: path.components, credential: credential, offset: nil, length: nil))
        return SMBDirectoryEntry(name: "issue 2.cbz", isDirectory: false, byteCount: 262_149, modifiedAt: modifiedAt)
    }

    func read(_ path: SMBPath, offset: UInt64, length: Int, credential: RemoteCredential?) async throws -> Data {
        calls.append(.init(path: path.components, credential: credential, offset: offset, length: length))
        if offset == changeDuringReadAt { modifiedAt = modifiedAt.addingTimeInterval(1) }
        return Data(repeating: UInt8(offset / 262_144), count: length)
    }
}
