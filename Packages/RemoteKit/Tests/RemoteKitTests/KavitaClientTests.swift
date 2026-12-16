import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class KavitaClientTests: XCTestCase {
    func testFactoryRejectsChangedServerBeforeLoginAndAfterTokenIsCached() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test/reader")
        let transport = MockHTTPTransport(replies: [.text(200, #"{"token":"fixture.jwt"}"#), .text(200, "[]")])
        let client = RemoteLibraryFactory.make(for: server, credential: .init(username: "reader", password: "secret"),
                                               transport: transport)
        let other = try makeServer(.kavita, server.endpoint.absoluteString)
        await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: other) }
        for url in ["https://other.example.test/reader", "http://kavita.example.test/reader",
                    "https://kavita.example.test:9443/reader", "https://kavita.example.test/other"] {
            let changed = try RemoteServer(id: server.id, name: server.name, kind: .kavita,
                                           endpoint: XCTUnwrap(URL(string: url)))
            await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: changed) }
        }
        XCTAssertTrue(transport.requests.isEmpty)

        let equivalent = try RemoteServer(id: server.id, name: server.name, kind: .kavita,
                                          endpoint: XCTUnwrap(URL(string: "https://KAVITA.example.test:443/reader/")))
        _ = try await client.list(nil, on: equivalent)
        await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: other) }
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testPluginLoginKeepsWireURLAndHeadersOutOfDiagnostics() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test")
        let transport = MockHTTPTransport { request, _ in
            let response = RemoteHTTPResponse(statusCode: 400, url: request.url,
                                              headerFields: ["location": request.url.absoluteString])
            XCTAssertEqual(request[header: "cache-control"], "no-store")
            XCTAssertEqual(String(describing: request), "POST https://kavita.example.test/api/Plugin/authenticate")
            XCTAssertEqual(String(reflecting: request), request.description)
            XCTAssertEqual(String(describing: response), "400 https://kavita.example.test/api/Plugin/authenticate")
            XCTAssertEqual(String(reflecting: response), response.description)
            var diagnostic = ""
            dump(request, to: &diagnostic)
            dump(response, to: &diagnostic)
            XCTAssertFalse(diagnostic.contains("secret"))
            throw RemoteLibraryError.invalidItem(request.url.absoluteString)
        }
        let client = KavitaClient(for: server, transport: transport, credential: .init(kavitaAPIKey: "secret+key"))
        await assertThrows(.invalidResponse) { _ = try await client.list(nil, on: server) }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testProgressSnapshotDecodesCompletedChapterAndFractionalTimestamp() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"token":"fixture.jwt"}"#),
            .text(200, #"{"libraryId":5,"seriesId":17,"volumeId":23,"pages":10}"#),
            .text(200, #"{"libraryId":5,"seriesId":17,"volumeId":23,"chapterId":31,"pageNum":10,"lastModifiedUtc":"1970-01-01T00:01:40.125Z"}"#),
        ])
        let client = KavitaClient(for: server, transport: transport, credential: .init(kavitaAPIKey: "fixture"))
        let item = RemoteItem.ID(serverID: server.id, key: "chapter/31")
        let context = try await client.progressContext(for: item, on: server)
        let state = try await client.readProgressState(for: item, on: server, context: context)
        XCTAssertEqual(state.pageCount, 10)
        XCTAssertEqual(state.position, .init(pageIndex: 9, completed: true, updatedAt: Date(timeIntervalSince1970: 100.125),
                                            serverVersion: "1970-01-01T00:01:40.125Z"))
    }

    func testMalformedPaginationKeyFallsBackToSeriesCount() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"token":"fixture.jwt"}"#),
            .text(200, #"[{"id":17,"name":"Series"}]"#, headers: ["pagination": #"{"\q":1,"totalPages":2}"#]),
        ])
        let client = KavitaClient(for: server, transport: transport, credential: .init(kavitaAPIKey: "fixture"))
        let page = try await client.list(.init(serverID: server.id, key: "library/5"), on: server)
        XCTAssertEqual(page.items.map(\.name), ["Series"])
        XCTAssertNil(page.nextPage)
    }

    func testPluginAuthBrowseAndRoundTripProgress() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test/reader")
        let volumes = #"[{"id":23,"name":"Volume 1","chapters":[{"id":31,"titleName":"Chapter 1","format":1,"files":[{"bytes":4,"format":1,"extension":".cbz"}]}]}]"#
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"token":"fixture.jwt.value"}"#),
            .text(200, #"[{"id":5,"name":"Comics"}]"#),
            .text(200, #"[{"id":17,"name":"Series","libraryId":5}]"#,
                  headers: ["pagination": #"{"currentPage":1,"itemsPerPage":100,"totalItems":1,"totalPages":1}"#]),
            .text(200, volumes), .text(200, volumes), .text(200, "jpeg"), .text(200, "file"),
            .text(200, #"{"libraryId":5,"seriesId":17,"volumeId":23,"chapterId":31,"pageNum":8}"#),
            .status(200),
        ])
        let client = try XCTUnwrap(RemoteLibraryFactory.make(for: server, credential: .init(kavitaAPIKey: "abc+def&ghi"),
                                                            transport: transport) as? KavitaClient)
        let libraries = try await client.list(nil, on: server)
        let series = try await client.list(try XCTUnwrap(libraries.items.first?.id), on: server)
        XCTAssertEqual(series.items.first?.name, "Series")
        XCTAssertNil(series.nextPage)
        let volumeListing = try await client.list(try XCTUnwrap(series.items.first?.id), on: server)
        let chapters = try await client.list(try XCTUnwrap(volumeListing.items.first?.id), on: server)
        let chapter = try XCTUnwrap(chapters.items.first)
        XCTAssertEqual(chapter.name, "Chapter 1.cbz")
        XCTAssertEqual(chapter.byteCount, 4)
        let cover = try await client.thumbnail(for: chapter, on: server, maxBytes: 4)
        XCTAssertEqual(cover, Data("jpeg".utf8))
        let prepared = try await client.downloadRequest(for: chapter.id, on: server)
        XCTAssertEqual(prepared.url.query, "chapterId=31")
        XCTAssertNil(prepared[header: "authorization"])
        let target = try makeScratchDirectory().appendingPathComponent("chapter")
        try await client.download(chapter.id, from: server, to: target, maxBytes: 4)
        XCTAssertEqual(try Data(contentsOf: target), Data("file".utf8))
        let progress = try await client.readProgress(for: chapter.id, on: server)
        XCTAssertEqual(progress?.pageNum, 8)
        var changed = try XCTUnwrap(progress)
        changed.pageNum = 9
        try await client.updateReadProgress(changed, for: chapter.id, on: server)

        let requests = transport.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET", "POST", "GET", "GET", "GET", "GET", "GET", "POST"])
        XCTAssertEqual(requests.map { $0.url.path }, [
            "/reader/api/Plugin/authenticate", "/reader/api/Library/libraries", "/reader/api/Series/v2",
            "/reader/api/Series/volumes", "/reader/api/Series/volumes", "/reader/api/Image/chapter-cover",
            "/reader/api/Download/chapter", "/reader/api/Reader/get-progress", "/reader/api/Reader/progress",
        ])
        XCTAssertTrue(requests[0].url.absoluteString.contains("apiKey=abc%2Bdef%26ghi"))
        XCTAssertNil(requests[0][header: "authorization"])
        XCTAssertTrue(requests.dropFirst().allSatisfy { $0[header: "authorization"] == "Bearer fixture.jwt.value" })
        let filter = try JSONSerialization.jsonObject(with: XCTUnwrap(requests[2].body)) as? [String: Any]
        let statements = filter?["statements"] as? [[String: Any]]
        XCTAssertEqual(statements?.first?["field"] as? Int, 19)
        XCTAssertEqual(statements?.first?["value"] as? String, "5")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(requests[8].body)) as? [String: Int]
        XCTAssertEqual(body, ["libraryId": 5, "seriesId": 17, "volumeId": 23, "chapterId": 31, "pageNum": 9])
    }

    func testPasswordLoginRefreshesExpiredBearerAndPreservesRange() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"token":"old.jwt"}"#), .status(401),
            .text(200, #"{"token":"new.jwt"}"#), .text(206, "a"),
        ])
        let client = KavitaClient(for: server, transport: transport, credential: .init(username: "reader", password: "example"))
        let item = RemoteItem.ID(serverID: server.id, key: "chapter/31")
        var request = try await client.downloadRequest(for: item, on: server)
        request[header: "range"] = "bytes=0-0"
        let result = try await client.sendDownloadRequest(request, for: item, on: server)
        XCTAssertEqual(result.response.statusCode, 206)
        let requests = transport.requests
        XCTAssertEqual(requests[0].url.path, "/api/Account/login")
        XCTAssertNil(requests[0].url.query)
        let login = try JSONSerialization.jsonObject(with: XCTUnwrap(requests[0].body)) as? [String: String]
        XCTAssertEqual(login, ["username": "reader", "password": "example"])
        XCTAssertEqual(requests.map { $0[header: "authorization"] }, [nil, "Bearer old.jwt", nil, "Bearer new.jwt"])
        XCTAssertEqual(requests[3][header: "range"], "bytes=0-0")
    }

    func testFirstProgressWriteGetsChapterContext() async throws {
        let server = try makeServer(.kavita, "https://kavita.example.test")
        let transport = MockHTTPTransport(replies: [
            .text(200, #"{"token":"fixture.jwt"}"#),
            .text(200, #"{"libraryId":5,"seriesId":17,"volumeId":23}"#),
            .status(200),
        ])
        let client = KavitaClient(for: server, transport: transport, credential: .init(kavitaAPIKey: "fixture"))
        let item = RemoteItem.ID(serverID: server.id, key: "chapter/31")
        try await client.updateReadProgress(page: 3, bookScrollID: "marker", for: item, on: server)
        let requests = transport.requests
        XCTAssertEqual(requests[1].url.path, "/api/Reader/chapter-info")
        XCTAssertEqual(requests[2].url.path, "/api/Reader/progress")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(requests[2].body)) as? [String: Any]
        XCTAssertEqual(body?["seriesId"] as? Int, 17)
        XCTAssertEqual(body?["volumeId"] as? Int, 23)
        XCTAssertEqual(body?["libraryId"] as? Int, 5)
        XCTAssertEqual(body?["chapterId"] as? Int, 31)
        XCTAssertEqual(body?["pageNum"] as? Int, 3)
        XCTAssertEqual(body?["bookScrollId"] as? String, "marker")
    }
}
