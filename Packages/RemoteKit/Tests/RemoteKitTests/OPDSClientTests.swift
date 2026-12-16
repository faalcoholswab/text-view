import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class OPDSClientTests: XCTestCase {
    private static let root = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>도서관</title>
      <link rel="search" type="application/opensearchdescription+xml" href="/opensearch.xml"/>
      <entry><title>새 책</title><content type="text">최근 추가</content>
        <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="new"/></entry>
      <entry><title>저자별</title>
        <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=navigation" href="https://opds.example.test/authors"/></entry>
    </feed>
    """

    private static let acquisitions = """
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>새 책</title>
      <link rel="next" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/new?page=2"/>
      <entry><title>첫 번째 책</title><id>urn:book:1</id>
        <author><name>홍길동</name></author><author><name>김철수</name></author>
        <link rel="http://opds-spec.org/image/thumbnail" type="image/jpeg" href="https://cdn.example.test/t/1.jpg"/>
        <link rel="http://opds-spec.org/acquisition/open-access" type="application/pdf" href="https://cdn.example.test/1.pdf"/>
        <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/get/1.epub" length="1234"/>
        <link rel="http://opds-spec.org/acquisition/buy" type="application/epub+zip" href="/buy/1"/>
      </entry>
    </feed>
    """

    private static let jsonPage = """
    {"metadata": {"title": "새 책 2"},
     "links": [{"rel": "self", "href": "/new?page=2", "type": "application/opds+json"},
               {"rel": "search", "href": "/search{?query}", "type": "application/opds+json", "templated": true}],
     "publications": [{"metadata": {"title": "JSON 책", "author": "작가"},
       "links": [{"rel": "http://opds-spec.org/acquisition", "href": "/get/2.cbz",
                  "type": "application/vnd.comicbook+zip", "length": 99}],
       "images": [{"href": "/cover/2.jpg", "type": "image/jpeg", "width": 100, "height": 150}]}]}
    """

    private static let openSearch = """
    <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/"><ShortName>책</ShortName>
      <Url type="application/atom+xml;profile=opds-catalog;kind=acquisition" template="/search?q={searchTerms}"/>
    </OpenSearchDescription>
    """

    private func makeTransport() -> MockHTTPTransport {
        MockHTTPTransport { request, _ in
            let url = request.url
            if url.host == "opds.example.test", request[header: "authorization"] == nil {
                return .status(401, headers: ["www-authenticate": "Basic realm=\"opds\""])
            }
            let path = url.path + (url.query.map { "?" + $0 } ?? "")
            switch (url.host ?? "", path) {
            case ("opds.example.test", "/catalog"):
                return .text(200, Self.root, headers: ["content-type": "application/atom+xml;profile=opds-catalog"])
            case ("opds.example.test", "/new"):
                return .text(200, Self.acquisitions, headers: ["content-type": "application/atom+xml"])
            case ("opds.example.test", "/new?page=2"):
                return .text(200, Self.jsonPage, headers: ["content-type": "application/opds+json"])
            case ("opds.example.test", "/opensearch.xml"):
                return .text(200, Self.openSearch, headers: ["content-type": "application/opensearchdescription+xml"])
            case ("opds.example.test", _) where url.path == "/search":
                return .text(200, Self.acquisitions)
            case ("opds.example.test", "/get/1.epub"):
                return .text(200, "EPUB", headers: ["content-length": "4"])
            case ("cdn.example.test", "/t/1.jpg"):
                return .text(200, "JPG")
            case ("cdn.example.test", "/1.pdf"):
                return .text(200, "%PDF")
            default:
                return .status(404)
            }
        }
    }

    func testFactoryAuthenticatesAnOPDSFeedWithAnEncodedSlashInThePath() async throws {
        let address = "https://opds.example.test/catalog/fiction%2Ffantasy"
        let server = try makeServer(.opds, address)
        let transport = MockHTTPTransport(replies: [
            .status(401, headers: ["www-authenticate": #"Basic realm="opds""#]),
            .text(200, Self.root, headers: ["content-type": "application/atom+xml"]),
        ])
        let client = RemoteLibraryFactory.make(for: server, credential: mufasa, transport: transport)

        let listing = try await client.list(nil, on: server)
        XCTAssertEqual(listing.title, "도서관")
        XCTAssertEqual(transport.requests.map { $0.url.absoluteString }, [address, address])
        XCTAssertEqual(transport.requests.map { $0[header: "authorization"] },
                       [nil, "Basic TXVmYXNhOkNpcmNsZSBvZiBMaWZl"])

        let differentFeed = try RemoteServer(id: server.id, name: server.name, kind: .opds,
                                             endpoint: XCTUnwrap(URL(string: "https://opds.example.test/catalog/fiction/fantasy")))
        await assertThrows(.serverMismatch) { _ = try await client.list(nil, on: differentFeed) }
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testFeedDoesNotOfferItselfAsTheNextPage() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let page = RemoteItem.ID(serverID: server.id, key: "https://opds.example.test/new?page=2")
        let transport = MockHTTPTransport(replies: [.text(200, Self.acquisitions)])
        let listing = try await OPDSClient(transport: transport, credential: nil).list(page, on: server)
        XCTAssertNil(listing.nextPage)
    }

    @MainActor
    func testReturningToFirstFeedEndsPaginationWithoutDuplicatingBooks() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/new")
        let transport = MockHTTPTransport(replies: [.text(200, Self.acquisitions)])
        let first = try await OPDSClient(transport: transport, credential: nil).list(nil, on: server)
        let pages = RemoteListingPages(first)
        let next = try XCTUnwrap(first.nextPage)
        let extra = RemoteItem(id: .init(serverID: server.id, key: "/other"), name: "Other")
        let root = RemoteItem.ID(serverID: server.id, key: "https://opds.example.test/new")
        pages.append(.init(items: first.items + [extra, extra], nextPage: root), requested: next)
        XCTAssertEqual(pages.listing.items, first.items + [extra])
        XCTAssertNil(pages.listing.nextPage)
    }

    func testListsNavigationThenAcquisitionsThenNextPage() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let transport = makeTransport()
        let client = OPDSClient(transport: transport, credential: mufasa)

        let root = try await client.list(nil, on: server)
        XCTAssertEqual(root.title, "도서관")
        XCTAssertEqual(root.items.map(\.name), ["새 책", "저자별"])
        XCTAssertTrue(root.items.allSatisfy(\.isDirectory))
        XCTAssertEqual(root.items.map(\.id.key), ["https://opds.example.test/new", "https://opds.example.test/authors"])
        XCTAssertEqual(root.items.first?.detail, "최근 추가")
        XCTAssertEqual(root.search?.key, "opensearch:https://opds.example.test/opensearch.xml")
        XCTAssertNil(root.nextPage)
        let accept = try XCTUnwrap(transport.requests.first?[header: "accept"])
        XCTAssertTrue(accept.contains("application/atom+xml;profile=opds-catalog"))
        XCTAssertTrue(accept.contains("application/opds+json"))

        let page = try await client.list(root.items[0].id, on: server)
        XCTAssertEqual(page.items.map(\.id.key), ["https://opds.example.test/get/1.epub", "https://cdn.example.test/1.pdf"])
        let epub = page.items[0]
        XCTAssertEqual(epub.name, "첫 번째 책")
        XCTAssertFalse(epub.isDirectory)
        XCTAssertEqual(epub.fileExtension, "epub")
        XCTAssertEqual(epub.byteCount, 1234)
        XCTAssertEqual(epub.detail, "홍길동, 김철수")
        XCTAssertEqual(epub.thumbnailURL?.absoluteString, "https://cdn.example.test/t/1.jpg")
        XCTAssertEqual(page.items[1].fileExtension, "pdf")
        let next = try XCTUnwrap(page.nextPage)
        XCTAssertEqual(next.key, "https://opds.example.test/new?page=2")

        let second = try await client.list(next, on: server)
        XCTAssertEqual(second.title, "새 책 2")
        XCTAssertEqual(second.items.map(\.name), ["JSON 책"])
        XCTAssertEqual(second.items.first?.fileExtension, "cbz")
        XCTAssertEqual(second.items.first?.detail, "작가")
        XCTAssertEqual(second.items.first?.byteCount, 99)
        XCTAssertEqual(second.items.first?.thumbnailURL?.absoluteString, "https://opds.example.test/cover/2.jpg")
        XCTAssertEqual(second.search?.key, "template:https://opds.example.test/search{?query}")

        XCTAssertEqual(transport.requests.filter { $0[header: "authorization"] == nil }.count, 1,
                       "Only the first catalog request goes without the cached Basic authorization")
    }

    func testSearchThroughOpenSearchDescriptionAndTemplate() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let transport = makeTransport()
        let client = OPDSClient(transport: transport, credential: mufasa)

        let viaDescription = try await client.search(
            "홍길동", using: .init(serverID: server.id, key: "opensearch:https://opds.example.test/opensearch.xml"), on: server
        )
        XCTAssertEqual(viaDescription.items.first?.name, "첫 번째 책")
        let searchURL = try XCTUnwrap(transport.requests.last?.url)
        XCTAssertEqual(searchURL.path, "/search")
        XCTAssertEqual(URLComponents(url: searchURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "홍길동")

        let viaTemplate = try await client.search(
            "a b", using: .init(serverID: server.id, key: "template:https://opds.example.test/search{?query}"), on: server
        )
        XCTAssertEqual(viaTemplate.items.count, 2)
        let templated = try XCTUnwrap(transport.requests.last?.url)
        XCTAssertEqual(URLComponents(url: templated, resolvingAgainstBaseURL: false)?.queryItems?.first?.name, "query")
        XCTAssertEqual(URLComponents(url: templated, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "a b")

        await assertThrows(.invalidItem("bogus")) {
            _ = try await client.search("x", using: .init(serverID: server.id, key: "bogus"), on: server)
        }
        let other = try makeServer(.opds, "https://opds.example.test/catalog")
        await assertThrows(.serverMismatch) {
            _ = try await client.search("x", using: .init(serverID: other.id, key: "template:x"), on: server)
        }
    }

    func testFreshOpenSearchDescriptionIsReusedButEachQueryFetchesResults() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let transport = MockHTTPTransport { request, _ in
            if request.url.path == "/opensearch.xml" {
                return .text(200, Self.openSearch, headers: ["cache-control": "private, max-age=300"])
            }
            return .text(200, Self.acquisitions)
        }
        let client = OPDSClient(transport: transport, credential: nil)
        let search = RemoteItem.ID(serverID: server.id, key: "opensearch:https://opds.example.test/opensearch.xml")

        for query in ["first", "second"] {
            let result = try await client.search(query, using: search, on: server)
            XCTAssertEqual(result.items.first?.name, "첫 번째 책")
        }

        XCTAssertEqual(transport.requests.map { $0.url.path }, ["/opensearch.xml", "/search", "/search"])
        XCTAssertEqual(transport.requests.compactMap { $0.url.query }, ["q=first", "q=second"])
    }

    func testLateOpenSearchResponseDoesNotReplaceNewerCachedDescription() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let (started, firstRequest) = AsyncStream<Void>.makeStream()
        let (released, firstResponse) = AsyncStream<Void>.makeStream()
        let transport = MockHTTPTransport { request, index in
            guard request.url.path == "/opensearch.xml" else { return .text(200, Self.acquisitions) }
            if index == 0 {
                firstRequest.finish()
                for await _ in released { break }
            }
            let path = index == 0 ? "/older-search?" : "/newer-search?"
            let description = Self.openSearch.replacingOccurrences(of: "/search?", with: path)
            return .text(200, description, headers: ["cache-control": "max-age=300"])
        }
        let client = OPDSClient(transport: transport, credential: nil)
        let search = RemoteItem.ID(serverID: server.id, key: "opensearch:https://opds.example.test/opensearch.xml")

        async let older = client.search("first", using: search, on: server)
        for await _ in started { break }
        do {
            _ = try await client.search("second", using: search, on: server)
        } catch {
            firstResponse.finish()
            throw error
        }
        firstResponse.finish()
        _ = try await older
        _ = try await client.search("third", using: search, on: server)

        XCTAssertEqual(transport.requests.map { $0.url.path }, [
            "/opensearch.xml", "/opensearch.xml", "/newer-search", "/older-search", "/newer-search",
        ])
    }

    func testOpenSearchNoStoreDescriptionIsNotReused() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let transport = MockHTTPTransport { request, _ in
            if request.url.path == "/opensearch.xml" {
                return .text(200, Self.openSearch, headers: ["cache-control": "no-store, max-age=300"])
            }
            return .text(200, Self.acquisitions)
        }
        let client = OPDSClient(transport: transport, credential: nil)
        let search = RemoteItem.ID(serverID: server.id, key: "opensearch:https://opds.example.test/opensearch.xml")

        for query in ["first", "second"] {
            _ = try await client.search(query, using: search, on: server)
        }

        XCTAssertEqual(transport.requests.map { $0.url.path }, ["/opensearch.xml", "/search", "/opensearch.xml", "/search"])
    }

    func testDownloadsAndThumbnailsKeepCredentialsOnTheCatalogOrigin() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let transport = makeTransport()
        let client = OPDSClient(transport: transport, credential: mufasa)
        let page = try await client.list(.init(serverID: server.id, key: "https://opds.example.test/new"), on: server)
        let directory = try makeScratchDirectory()

        try await client.download(page.items[0].id, from: server, to: directory.appendingPathComponent("a.epub"), maxBytes: 100)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("a.epub")), Data("EPUB".utf8))
        XCTAssertNotNil(transport.requests.last?[header: "authorization"])

        try await client.download(page.items[1].id, from: server, to: directory.appendingPathComponent("b.pdf"), maxBytes: 100)
        XCTAssertEqual(transport.requests.last?.url.host, "cdn.example.test")
        XCTAssertNil(transport.requests.last?[header: "authorization"], "No credentials for another host")

        let thumbnail = try await client.thumbnail(for: page.items[0], on: server, maxBytes: 10,
                                                   allowsExternalCovers: true)
        XCTAssertEqual(thumbnail, Data("JPG".utf8))
        XCTAssertNil(transport.requests.last?[header: "authorization"])
        await assertThrows(.byteLimitExceeded(limit: 2)) {
            _ = try await client.thumbnail(for: page.items[0], on: server, maxBytes: 2, allowsExternalCovers: true)
        }

        await assertThrows(.itemNotFound("https://opds.example.test/get/missing.epub")) {
            try await client.download(.init(serverID: server.id, key: "https://opds.example.test/get/missing.epub"),
                                      from: server, to: directory.appendingPathComponent("c"), maxBytes: 100)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("c").path))
    }

    func testAutomaticThumbnailsStayOnTheConfiguredOriginUnlessOptedIn() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let external = try XCTUnwrap(URL(string: "https://cdn.example.test/cover.jpg"))
        let start = try XCTUnwrap(URL(string: "https://opds.example.test/cover/start"))
        let step = try XCTUnwrap(URL(string: "https://opds.example.test:443/cover/step"))
        let otherPort = try XCTUnwrap(URL(string: "https://opds.example.test:8443/cover.jpg"))
        let transport = MockHTTPTransport { request, _ in
            switch request.url {
            case start: return .status(302, headers: ["location": step.absoluteString])
            case step: return .status(302, headers: ["location": otherPort.absoluteString])
            default: return .text(200, "JPG")
            }
        }
        let client = OPDSClient(transport: transport, credential: nil)
        var item = RemoteItem(id: .init(serverID: server.id, key: "https://opds.example.test/book.epub"),
                              name: "Book", thumbnailURL: external)

        await assertThrows(.accessDenied) {
            _ = try await client.thumbnail(for: item, on: server, maxBytes: 10)
        }
        XCTAssertTrue(transport.requests.isEmpty)

        item.thumbnailURL = start
        await assertThrows(.redirectRejected) {
            _ = try await client.thumbnail(for: item, on: server, maxBytes: 10)
        }
        XCTAssertEqual(transport.requests.map(\.url), [start, step])

        item.thumbnailURL = try XCTUnwrap(URL(string: "https://opds.example.test/cover/local.jpg"))
        let local = try await client.thumbnail(for: item, on: server, maxBytes: 10)
        XCTAssertEqual(local, Data("JPG".utf8))

        item.thumbnailURL = start
        let optedIn = try await client.thumbnail(for: item, on: server, maxBytes: 10, allowsExternalCovers: true)
        XCTAssertEqual(optedIn, Data("JPG".utf8))
        XCTAssertEqual(transport.requests.suffix(3).map(\.url), [start, step, otherPort])
    }

    func testNotFoundErrorsRedactURLQueries() async throws {
        let base = "https://opds.example.test"
        let server = try makeServer(.opds, base + "/catalog")
        let transport = MockHTTPTransport { _, _ in .status(404) }
        let client = OPDSClient(transport: transport, credential: nil)
        let directory = RemoteItem.ID(serverID: server.id, key: "/shelf?token=example")
        let search = RemoteItem.ID(serverID: server.id, key: "template:\(base)/search?apiKey=example&q={searchTerms}")
        let item = RemoteItem(id: .init(serverID: server.id, key: "/book?token=example"), name: "Book",
                              thumbnailURL: URL(string: base + "/cover?apiKey=example"))
        let target = try makeScratchDirectory().appendingPathComponent("book")

        await assertThrows(.directoryNotFound(base + "/shelf")) {
            _ = try await client.list(directory, on: server)
        }
        await assertThrows(.directoryNotFound(base + "/search")) {
            _ = try await client.search("title", using: search, on: server)
        }
        await assertThrows(.itemNotFound(base + "/book")) {
            try await client.download(item.id, from: server, to: target, maxBytes: 100)
        }
        await assertThrows(.itemNotFound(base + "/cover")) {
            _ = try await client.thumbnail(for: item, on: server, maxBytes: 100)
        }
    }

    func testRejectsInvalidUTF8KeyInJSONFeed() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let body = Data(#"{"navigation":[],""#.utf8) + Data([0xFF]) + Data(#"":1}"#.utf8)
        let transport = MockHTTPTransport(replies: [.status(200, headers: ["content-type": "application/opds+json"], body: body)])
        let client = OPDSClient(transport: transport, credential: nil)
        await assertThrows(.invalidResponse) { _ = try await client.list(nil, on: server) }
    }

    func testRejectsWrongKindForeignIDsBadKeysAndOversizedFeeds() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let webDAV = try makeServer(.webDAV, "https://opds.example.test/catalog")
        let other = try makeServer(.opds, "https://opds.example.test/catalog")
        let untouched = MockHTTPTransport(replies: [])
        let client = OPDSClient(transport: untouched, credential: nil)
        let target = try makeScratchDirectory().appendingPathComponent("x")

        await assertThrows(.unsupportedBackend(.webDAV)) { _ = try await client.list(nil, on: webDAV) }
        await assertThrows(.serverMismatch) {
            _ = try await client.list(.init(serverID: other.id, key: "https://opds.example.test/new"), on: server)
        }
        await assertThrows(.invalidItem("ftp://opds.example.test/x")) {
            try await client.download(.init(serverID: server.id, key: "ftp://opds.example.test/x"), from: server,
                                      to: target, maxBytes: 1)
        }
        XCTAssertEqual(untouched.requests.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        let huge = MockHTTPTransport(replies: [.status(200, headers: ["content-length": "\(OPDSParser.maxFeedBytes + 1)"])])
        await assertThrows(.invalidResponse) { _ = try await OPDSClient(transport: huge, credential: nil).list(nil, on: server) }

        let missing = MockHTTPTransport(replies: [.status(404)])
        await assertThrows(.directoryNotFound("https://opds.example.test/catalog")) {
            _ = try await OPDSClient(transport: missing, credential: nil).list(nil, on: server)
        }

        XCTAssertTrue(RemoteLibraryFactory.make(for: server, credential: nil, transport: untouched) is OPDSClient)
        XCTAssertTrue(RemoteLibraryFactory.make(for: webDAV, credential: nil, transport: untouched) is WebDAVClient)
    }

    func testRedirectedFeedCannotOfferEitherItsOriginalOrFinalURLAsNext() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let cursor = RemoteItem.ID(serverID: server.id, key: "https://opds.example.test/alias")
        let finalURL = "https://opds.example.test/books/page2"
        for next in [finalURL, cursor.key] {
            let transport = MockHTTPTransport(replies: [
                .status(302, headers: ["location": finalURL]),
                .text(200, Self.feed(next: next)),
            ])
            let listing = try await OPDSClient(transport: transport, credential: nil).list(cursor, on: server)
            XCTAssertEqual(transport.requests.map(\.url.absoluteString), [cursor.key, finalURL])
            XCTAssertEqual(listing.items.map(\.name), ["Shelf"], next)
            XCTAssertNil(listing.nextPage, next)
        }
    }

    @MainActor
    func testRedirectedPageKeepsADistinctNextLinkButCannotBeRevisitedByItsFinalURL() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let cursor = RemoteItem.ID(serverID: server.id, key: "https://opds.example.test/alias")
        let finalURL = "https://opds.example.test/books/page2"
        let transport = MockHTTPTransport(replies: [
            .status(302, headers: ["location": finalURL]),
            .text(200, Self.feed(next: "page3")),
            .text(200, Self.feed(next: "page2")),
        ])
        let client = OPDSClient(transport: transport, credential: nil)
        let pages = RemoteListingPages(.init(items: [], nextPage: cursor))
        let second = try await client.list(cursor, on: server)
        pages.append(second, requested: cursor)
        let next = try XCTUnwrap(pages.listing.nextPage)
        XCTAssertEqual(next.key, "https://opds.example.test/books/page3")

        let third = try await client.list(next, on: server)
        XCTAssertEqual(third.nextPage?.key, finalURL)
        pages.append(third, requested: next)
        XCTAssertNil(pages.listing.nextPage)
    }

    func testUnsafeOrDowngradedNextLinksLeaveValidFeedItemsIntact() async throws {
        let cases: [(String, String)] = [
            ("http", "javascript:void(0)"),
            ("http", "file:///books/page2"),
            ("https", "http://opds.example.test/page2"),
        ]
        for (scheme, next) in cases {
            let server = try makeServer(.opds, "\(scheme)://opds.example.test/catalog")
            let transport = MockHTTPTransport(replies: [.text(200, Self.feed(next: next))])
            let listing = try await OPDSClient(transport: transport, credential: nil).list(nil, on: server)
            XCTAssertEqual(listing.items.map(\.id.key), ["\(scheme)://opds.example.test/shelf"], next)
            XCTAssertNil(listing.nextPage, next)
        }
    }

    func testTruncatedAtomFeedFailsWithInvalidResponseInsteadOfReturningPartialItems() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let feed = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry><title>Shelf</title><link rel="subsection" href="/shelf"/></entry>
          <entry><title>Incomplete
        """
        let transport = MockHTTPTransport(replies: [.text(200, feed)])
        let client = OPDSClient(transport: transport, credential: nil)
        await assertThrows(.invalidResponse) { _ = try await client.list(nil, on: server) }
    }

    func testAcquisitionPreservesKoreanAndSupplementaryTitleCharactersAndEncodedKoreanPath() async throws {
        let server = try makeServer(.opds, "https://opds.example.test/catalog")
        let feed = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry><title>한글 𠀀 만화</title>
            <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/%EB%A7%8C%ED%99%94.epub"/>
          </entry>
        </feed>
        """
        let transport = MockHTTPTransport(replies: [.text(200, feed)])
        let listing = try await OPDSClient(transport: transport, credential: nil).list(nil, on: server)
        XCTAssertEqual(listing.items.map(\.name), ["한글 𠀀 만화"])
        XCTAssertEqual(listing.items.map(\.id.key), ["https://opds.example.test/%EB%A7%8C%ED%99%94.epub"])
    }

    private static func feed(next: String) -> String {
        """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <link rel="next" href="\(next)"/>
          <entry><title>Shelf</title><link rel="subsection" href="/shelf"/></entry>
        </feed>
        """
    }
}

final class SMBRemoteLibraryTests: XCTestCase {
    func testPathModel() throws {
        let path = try SMBPath(url: XCTUnwrap(URL(string: "smb://NAS.local:1445/books/%EB%A7%8C%ED%99%94/vol%201")))
        XCTAssertEqual(path.host, "NAS.local")
        XCTAssertEqual(path.port, 1445)
        XCTAssertEqual(path.effectivePort, 1445)
        XCTAssertEqual(path.share, "books")
        XCTAssertEqual(path.components, ["만화", "vol 1"])
        XCTAssertEqual(path.description, "smb://NAS.local:1445/books/%EB%A7%8C%ED%99%94/vol%201")
        XCTAssertEqual(try SMBPath(url: XCTUnwrap(URL(string: "smb://nas/share"))).effectivePort, 445)
        for bad in ["smb://nas.local", "smb://nas.local/", "https://nas.local/share", "smb://nas.local/share/%FF"] {
            XCTAssertThrowsError(try SMBPath(url: XCTUnwrap(URL(string: bad))), bad)
        }
        XCTAssertThrowsError(try SMBPath(host: "nas", share: "s", components: [".."]))
    }

    func testBackslashAndNULAreNeverPathComponents() async throws {
        for components in [["a\\b"], ["..\\x"], ["a\u{0}b"]] {
            XCTAssertThrowsError(try SMBPath(host: "nas", share: "s", components: components), "\(components)")
        }
        XCTAssertThrowsError(try SMBPath(host: "nas", share: "s\\t"))
        XCTAssertThrowsError(try SMBPath(url: XCTUnwrap(URL(string: "smb://nas/s/a%5C..%5Cb"))))

        let server = try makeServer(.smb, "smb://nas.local/books/shelf")
        let transport = MockSMBTransport(directories: [
            "smb://nas.local/books/shelf": [SMBDirectoryEntry(name: "..\\..\\x.txt", isDirectory: false),
                                            SMBDirectoryEntry(name: "ok.txt", isDirectory: false)],
        ], files: [:])
        let library = SMBRemoteLibrary(transport: transport)
        let listing = try await library.list(nil, on: server)
        XCTAssertEqual(listing.items.map(\.name), ["ok.txt"])
        await assertThrows(.invalidItem("/books/shelf/a%5Cb.txt")) {
            try await library.download(.init(serverID: server.id, key: "/books/shelf/a%5Cb.txt"), from: server,
                                       to: self.makeScratchDirectory().appendingPathComponent("x"), maxBytes: 10)
        }
        XCTAssertEqual(transport.log.filter { $0.hasPrefix("read") }.count, 0)
    }

    private func makeShare() -> MockSMBTransport {
        MockSMBTransport(directories: [
            "smb://nas.local/books/shelf": [
                SMBDirectoryEntry(name: "Vol10.cbz", isDirectory: false, byteCount: 10),
                SMBDirectoryEntry(name: "vol2.cbz", isDirectory: false, byteCount: 2),
                SMBDirectoryEntry(name: "시리즈", isDirectory: true),
                SMBDirectoryEntry(name: ".DS_Store", isDirectory: false),
                SMBDirectoryEntry(name: "a/b", isDirectory: false),
                SMBDirectoryEntry(name: "..", isDirectory: true),
            ],
            "smb://nas.local/books/shelf/%EC%8B%9C%EB%A6%AC%EC%A6%88": [
                SMBDirectoryEntry(name: "1권.txt", isDirectory: false, byteCount: 3),
            ],
        ], files: [
            "smb://nas.local/books/shelf/vol2.cbz": Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0) }),
        ])
    }

    func testListsAndDownloadsThroughTransport() async throws {
        let server = try makeServer(.smb, "smb://nas.local/books/shelf")
        let transport = makeShare()
        let credential = RemoteCredential(username: "reader", password: "pw")
        let library = SMBRemoteLibrary(for: server, transport: transport, credential: credential)

        let root = try await library.list(nil, on: server)
        XCTAssertEqual(root.items.map(\.name), ["시리즈", "vol2.cbz", "Vol10.cbz"])
        XCTAssertEqual(root.items.map(\.id.key), [
            "/books/shelf/%EC%8B%9C%EB%A6%AC%EC%A6%88/", "/books/shelf/vol2.cbz", "/books/shelf/Vol10.cbz",
        ])
        XCTAssertEqual(root.items[1].fileExtension, "cbz")
        XCTAssertEqual(root.items[1].byteCount, 2)
        XCTAssertEqual(transport.credentialSeen.value, credential)

        let series = try await library.list(root.items[0].id, on: server)
        XCTAssertEqual(series.title, "시리즈")
        XCTAssertEqual(series.items.map(\.id.key), ["/books/shelf/%EC%8B%9C%EB%A6%AC%EC%A6%88/1%EA%B6%8C.txt"])

        let target = try makeScratchDirectory().appendingPathComponent("vol2.cbz")
        let progress = LockedBox<[UInt64]>([])
        try await library.download(root.items[1].id, from: server, to: target, maxBytes: 1_000_000,
                                   progress: { progress.value.append($0.receivedBytes) })
        XCTAssertEqual(try Data(contentsOf: target), transport.files["smb://nas.local/books/shelf/vol2.cbz"])
        XCTAssertEqual(progress.value, [262_144, 524_288, 600_000])
        XCTAssertEqual(transport.log.filter { $0.hasPrefix("read") }.count, 4, "Three chunks and the end-of-file read")
    }

    func testDownloadLimitsAndScoping() async throws {
        let server = try makeServer(.smb, "smb://nas.local/books/shelf")
        let other = try makeServer(.smb, "smb://nas.local/books/shelf")
        let transport = makeShare()
        let library = SMBRemoteLibrary(transport: transport)
        let target = try makeScratchDirectory().appendingPathComponent("x")

        await assertThrows(.byteLimitExceeded(limit: 300_000)) {
            try await library.download(.init(serverID: server.id, key: "/books/shelf/vol2.cbz"), from: server,
                                       to: target, maxBytes: 300_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        await assertThrows(.serverMismatch) {
            try await library.download(.init(serverID: other.id, key: "/books/shelf/vol2.cbz"), from: server,
                                       to: target, maxBytes: 1)
        }
        await assertThrows(.invalidItem("/books/other.cbz")) {
            try await library.download(.init(serverID: server.id, key: "/books/other.cbz"), from: server, to: target, maxBytes: 1)
        }
        await assertThrows(.itemIsDirectory("/books/shelf/sub/")) {
            try await library.download(.init(serverID: server.id, key: "/books/shelf/sub/"), from: server, to: target, maxBytes: 1)
        }
        await assertThrows(.itemNotFound("smb://nas.local/books/shelf/none.txt")) {
            try await library.download(.init(serverID: server.id, key: "/books/shelf/none.txt"), from: server,
                                       to: target, maxBytes: 1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        await assertThrows(.directoryNotFound("smb://nas.local/books/shelf/gone")) {
            _ = try await library.list(.init(serverID: server.id, key: "/books/shelf/gone/"), on: server)
        }
        let webDAV = try makeServer(.webDAV, "https://nas.local/books")
        await assertThrows(.unsupportedBackend(.webDAV)) { _ = try await library.list(nil, on: webDAV) }
        await assertThrows(.searchUnavailable) {
            _ = try await library.search("x", using: .init(serverID: server.id, key: "/"), on: server)
        }
    }
}
