import Foundation
import XCTest
@testable import RemoteKit

final class OPDSParserTests: XCTestCase {
    private let baseURL = URL(string: "https://catalog.example/opds/index")!

    func testAtomNavigationUsesNamespaceAndCatalogRelations() throws {
        let feed = try parse("""
        <a:feed xmlns:a="http://www.w3.org/2005/Atom" xmlns:other="https://example.com/other">
          <other:title>다른 이름 공간</other:title><a:title> 우리 도서관 </a:title>
          <a:link rel="next" href="?page=2"/>
          <a:entry><a:title>장르</a:title><a:summary> 장르별
              목록 </a:summary><a:link rel="subsection" href="genres"/></a:entry>
          <a:entry><a:title>새 책</a:title><a:link rel="http://opds-spec.org/sort/new" href="/new"/></a:entry>
          <a:entry><a:title>추천</a:title><a:link rel="http://opds-spec.org/featured" href="//books.example/featured"/></a:entry>
          <a:entry><a:title> </a:title><a:link type="application/atom+xml;profile=opds-catalog" href="../all"/></a:entry>
          <a:entry><a:title>무시</a:title><a:link type='application/atom+xml; TYPE = "entry"' href="entry.xml"/></a:entry>
          <other:entry><a:link rel="navigation" href="/wrong"/></other:entry>
        </a:feed>
        """, contentType: "application/atom+xml;profile=opds-catalog")
        XCTAssertEqual(feed, OPDSFeed(kind: .navigation, title: "우리 도서관", navigation: [
            OPDSNavigationEntry(title: "장르", url: url("https://catalog.example/opds/genres"), summary: "장르별 목록"),
            OPDSNavigationEntry(title: "새 책", url: url("https://catalog.example/new")),
            OPDSNavigationEntry(title: "추천", url: url("https://books.example/featured")),
            OPDSNavigationEntry(title: "제목 없음", url: url("https://catalog.example/all")),
        ], nextURL: url("https://catalog.example/opds/index?page=2")))
    }

    func testAtomPublicationPrefersDirectFormatsAndDeduplicatesByResolvedURL() throws {
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/2010/catalog">
          <entry>
            <id>tag:catalog.example,2026:moon</id><title>달빛 서점</title>
            <author><name>김하늘</name></author><author><name> 박소희 </name></author>
            <link rel="http://opds-spec.org/acquisition" href="moon.html" type="text/html"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.md" type="text/markdown"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.txt" type="text/plain"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.zip" type="application/zip"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.cbz" type="application/vnd.comicbook+zip"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.pdf" type="application/pdf" length="-2"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.bin" type="application/pdf"/>
            <link rel="http://opds-spec.org/acquisition/open-access" href="./moon.bin" type="Application/EPUB+ZIP; version=3" length="4096"/>
            <link rel="http://opds-spec.org/acquisition/sample" href="moon-sample.epub" type="application/epub+zip"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.cbr" type="application/vnd.comicbook-rar"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.mobi" type="application/x-mobipocket-ebook"/>
            <link rel="http://opds-spec.org/acquisition" href="moon.acsm" type="application/vnd.adobe.adept+xml">
              <opds:indirectAcquisition type="application/epub+zip"/>
            </link>
            <link rel="http://opds-spec.org/acquisition/buy" href="/pay" type="application/epub+zip"/>
            <link rel="http://opds-spec.org/acquisition/borrow" href="/loan" type="application/pdf"/>
            <link rel="http://opds-spec.org/acquisition/subscribe" href="/subscription" type="application/pdf"/>
          </entry>
        </feed>
        """)
        XCTAssertEqual(feed.kind, .acquisition)
        XCTAssertTrue(feed.navigation.isEmpty)
        let publication = try XCTUnwrap(feed.publications.first)
        XCTAssertEqual(publication.identifier, "tag:catalog.example,2026:moon")
        XCTAssertEqual(publication.title, "달빛 서점")
        XCTAssertEqual(publication.authors, ["김하늘", "박소희"])
        XCTAssertEqual(publication.acquisitions.map(\.fileExtension), ["epub", "epub", "pdf", "cbz", "zip", "txt", "md", "html"])
        XCTAssertEqual(publication.acquisitions[0], OPDSAcquisition(url: url("https://catalog.example/opds/moon.bin"),
                                                                   mediaType: "application/epub+zip",
                                                                   fileExtension: "epub", byteCount: 4096))
        XCTAssertEqual(publication.acquisitions.first { $0.fileExtension == "pdf" }?.url,
                       url("https://catalog.example/opds/moon.pdf"))
        XCTAssertNil(publication.acquisitions.first { $0.fileExtension == "pdf" }?.byteCount)
    }

    func testAtomThumbnailFallbackAndDublinCoreIdentifier() throws {
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:dcterms="http://purl.org/dc/terms/">
          <entry><title>바다</title><dcterms:identifier>urn:isbn:1234567890</dcterms:identifier>
            <link rel="http://opds-spec.org/acquisition" href="read.txt" type="text/plain"/>
            <link rel="http://opds-spec.org/image" href="full.jpg"/>
            <link rel="http://opds-spec.org/image/thumbnail" href=" 작은.jpg "/>
          </entry>
          <entry><title>들판</title>
            <link rel="http://opds-spec.org/acquisition" href="field.pdf" type="application/pdf"/>
            <link rel="http://opds-spec.org/image/thumbnail" href="data:image/png,abc"/>
            <link rel="http://opds-spec.org/image" href="../fallback.png"/>
          </entry>
        </feed>
        """)
        XCTAssertEqual(feed.publications.first?.identifier, "urn:isbn:1234567890")
        XCTAssertEqual(feed.publications.compactMap(\.thumbnailURL), [
            url("https://catalog.example/opds/%EC%9E%91%EC%9D%80.jpg"), url("https://catalog.example/fallback.png"),
        ])
    }

    func testAtomInheritsXMLBaseForAllLinksAndIgnoresUnsafeOverrides() throws {
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom" xml:base="../shelf/">
          <link rel="next" href="javascript:ignored"/>
          <link rel="next" xml:base="pages/" href="two"/>
          <link rel="search" xml:base="tooling/" type="application/atom+xml" href="find?q={searchTerms}"/>
          <entry xml:base="subjects/">
            <title>지도</title>
            <link rel="subsection" xml:base="https://reader@other.example/private/" href="map"/>
          </entry>
          <entry xml:base="file:///ignored/">
            <title>여행기</title>
            <link rel="http://opds-spec.org/acquisition" xml:base="downloads/" href="book.epub" type="application/epub+zip"/>
            <link rel="http://opds-spec.org/image/thumbnail" xml:base="//images.example/covers/" href="small.jpg"/>
          </entry>
        </feed>
        """)
        XCTAssertEqual(feed.nextURL, url("https://catalog.example/shelf/pages/two"))
        XCTAssertEqual(feed.search, .template("https://catalog.example/shelf/tooling/find?q={searchTerms}"))
        XCTAssertEqual(feed.navigation.map(\.url), [url("https://catalog.example/shelf/subjects/map")])
        XCTAssertEqual(feed.publications.first?.acquisitions.map(\.url), [url("https://catalog.example/shelf/downloads/book.epub")])
        XCTAssertEqual(feed.publications.first?.thumbnailURL, url("https://images.example/covers/small.jpg"))
    }

    func testResolvedURLRejectsLinksOverTheByteLimit() {
        let prefix = "https://catalog.example/"
        let longBase = url(prefix + String(repeating: "a", count: 8_192 - prefix.utf8.count - 2) + "/")
        XCTAssertEqual(OPDSParser.resolvedURL("a", baseURL: longBase)?.absoluteString.utf8.count, 8_192)
        XCTAssertNil(OPDSParser.resolvedURL("ab", baseURL: longBase))
    }

    func testAtomSummaryNormalizesHTMLAndCapsTextContentFallback() throws {
        let longText = String(repeating: "한", count: 510)
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry><title>소개</title><link rel="subsection" href="/intro"/>
            <summary type="html"><![CDATA[  <p>바다의 <b>노</b>래</p><p title="1 > 0"> 둘째 문장 </p>  ]]></summary>
            <content>선택하지 않음</content>
          </entry>
          <entry><title>긴 소개</title><link rel="subsection" href="/long"/>
            <summary type="html">&lt;p&gt; &lt;/p&gt;</summary><content type="text">  \(longText)</content>
          </entry>
        </feed>
        """)
        XCTAssertEqual(feed.navigation.compactMap(\.summary), ["바다의 노래 둘째 문장", String(repeating: "한", count: 500)])
    }

    func testAtomOpenSearchDescriptionLinkResolvesAgainstThisPage() throws {
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom">
          <link rel="search" type="application/opensearchdescription+xml; charset=utf-8" href="../search.xml"/>
        </feed>
        """)
        XCTAssertEqual(feed.search, .openSearchDescription(url("https://catalog.example/search.xml")))
    }

    func testAtomSearchTemplateRetainsBracesAfterResolution() throws {
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom">
          <link rel="search" type="application/atom+xml" href="search?term={searchTerms}&amp;page={startPage?}"/>
        </feed>
        """)
        XCTAssertEqual(feed.search, .template("https://catalog.example/opds/search?term={searchTerms}&page={startPage?}"))
    }

    func testOpenSearchPrefersAtomOrOPDSAndFallsBackToAnySafeSearchTermsTemplate() throws {
        let description = """
        <os:OpenSearchDescription xmlns:os="http://a9.com/-/spec/opensearch/1.1/" xmlns:other="https://example.com/other">
          <other:Url type="application/atom+xml" template="/wrong?q={searchTerms}"/>
          <os:Url type="text/html" template="/web?q={searchTerms}"/>
          <os:Url type="application/atom+xml" template="file:///fictional?q={searchTerms}"/>
          <os:Url type="application/opds+json; charset=UTF-8" template="find?q={searchTerms}"/>
        </os:OpenSearchDescription>
        """
        XCTAssertEqual(try OPDSParser.parseOpenSearchDescription(Data(description.utf8), baseURL: baseURL),
                       "https://catalog.example/opds/find?q={searchTerms}")
        let fallback = """
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <Url type="application/atom+xml" template="/missing-variable"/>
          <Url type="text/html" template="../web?q={searchTerms}"/>
        </OpenSearchDescription>
        """
        XCTAssertEqual(try OPDSParser.parseOpenSearchDescription(Data(fallback.utf8), baseURL: baseURL),
                       "https://catalog.example/web?q={searchTerms}")
    }

    func testOpenSearchAcceptsOptionalSearchTerms() throws {
        let description = """
        <os:OpenSearchDescription xmlns:os="http://a9.com/-/spec/opensearch/1.1/">
          <os:Url type="application/atom+xml" template="/find?q={searchTerms?}"/>
        </os:OpenSearchDescription>
        """
        let template = try OPDSParser.parseOpenSearchDescription(Data(description.utf8), baseURL: baseURL)
        XCTAssertEqual(template, "https://catalog.example/find?q={searchTerms?}")
        let expanded = try OPDSParser.searchURL(template: template, query: "책 &", baseURL: baseURL)
        XCTAssertEqual(expanded.absoluteString, "https://catalog.example/find?q=%EC%B1%85%20%26")

        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom">
          <link rel="search" type="application/atom+xml" href="/find?q={searchTerms?}"/>
        </feed>
        """)
        XCTAssertEqual(feed.search, .template(template))
    }

    func testOpenSearchSkipsVendorPrefixedSearchTermsBeforeUsableTemplate() throws {
        let description = """
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/" xmlns:v="urn:vendor">
          <Url type="application/atom+xml" template="/vendor?q={v:searchTerms}"/>
          <Url type="application/atom+xml" template="/find?q={searchTerms}"/>
        </OpenSearchDescription>
        """
        XCTAssertEqual(try OPDSParser.parseOpenSearchDescription(Data(description.utf8), baseURL: baseURL),
                       "https://catalog.example/find?q={searchTerms}")
    }

    func testOpenSearchTemplateExpandsKoreanAndOmitsUnavailableParameters() throws {
        let result = try OPDSParser.searchURL(template: "../find?page={startPage?}&q={searchTerms}&count={count?}#results",
                                              query: "한 글+/?#&=%~_", baseURL: baseURL)
        XCTAssertEqual(result.absoluteString,
                       "https://catalog.example/find?q=%ED%95%9C%20%EA%B8%80%2B%2F%3F%23%26%3D%25~_#results")
    }

    func testOpenSearchUsesKnownDefaultsAndRejectsUnsupportedRequiredParameters() throws {
        let template = "/find?q={searchTerms}&page={startPage}&index={startIndex}&lang={language}" +
            "&input={inputEncoding}&output={outputEncoding}&count={count?}&facet={ext:facet?}#top"
        let expanded = try OPDSParser.searchURL(template: template, query: "책", baseURL: baseURL)
        XCTAssertEqual(expanded.absoluteString,
                       "https://catalog.example/find?q=%EC%B1%85&page=1&index=1&lang=*&input=UTF-8&output=UTF-8#top")
        for required in ["count", "ext:facet"] {
            assertInvalid(try OPDSParser.searchURL(template: "/find?q={searchTerms}&required={\(required)}",
                                                   query: "책", baseURL: baseURL))
        }
    }

    func testRFC6570ExpandsSimpleAndQueryFormsAndDropsOtherExpressions() throws {
        XCTAssertEqual(try OPDSParser.searchURL(template: "search/{query}{optional}{?query,limit}{?notSupported}",
                                               query: "책", baseURL: baseURL).absoluteString,
                       "https://catalog.example/opds/search/%EC%B1%85?query=%EC%B1%85")
        XCTAssertEqual(try OPDSParser.searchURL(template: "{?query}", query: "책", baseURL: baseURL).absoluteString,
                       "https://catalog.example/opds/index?query=%EC%B1%85")
    }

    func testOPDS2SearchLeavesOpenSearchVariableNamesUndefinedInRFC6570() throws {
        for (template, expected) in [
            ("/search{count}{?query}", "https://catalog.example/search?query=%EC%B1%85"),
            ("{startPage}{?query}", "https://catalog.example/opds/index?query=%EC%B1%85"),
            ("/search/{query}{outputEncoding}", "https://catalog.example/search/%EC%B1%85"),
        ] {
            let feed = try parse("""
            {"navigation":[],"links":[{"rel":"search","href":"\(template)","templated":true}]}
            """)
            guard case let .template(absolute)? = feed.search else {
                XCTFail("Missing search link for \(template)")
                continue
            }
            let expanded = try OPDSParser.searchURL(template: absolute, query: "책", baseURL: baseURL)
            XCTAssertEqual(expanded.absoluteString, expected, template)
        }
    }

    func testOPDS2NavigationNextAndTemplatedSearchWithRelationVariants() throws {
        let feed = try parse("""
          {
            "metadata": {"title":"새 전자도서관"},
            "links": [
              {"rel":"next", "href":"?page=3"},
              {"rel":"search", "href":"/not-templated?query={query}"},
              {"rel":["alternate","search"], "href":"{?query}", "templated":true}
            ],
            "navigation": [
              {"title":"소설", "href":"fiction", "description":" 한국  소설 "},
              {"title":" ", "href":"/other"}
            ]
          }
        """, contentType: "text/plain")
        XCTAssertEqual(feed, OPDSFeed(kind: .navigation, title: "새 전자도서관", navigation: [
            OPDSNavigationEntry(title: "소설", url: url("https://catalog.example/opds/fiction"), summary: "한국 소설"),
            OPDSNavigationEntry(title: "제목 없음", url: url("https://catalog.example/other")),
        ], nextURL: url("https://catalog.example/opds/index?page=3"),
            search: .template("https://catalog.example/opds/index{?query}")))
    }

    func testOPDS2FlattensGroupsInOrderAndParsesAuthorVariants() throws {
        let feed = try parse("""
        {
          "navigation":[{"title":"맨 위", "href":"/top"}],
          "publications":[{"metadata":{"title":"강", "author":"박수진"}}],
          "groups":[
            {
              "navigation":[{"title":"첫 모음", "href":"/first"}],
              "publications":[{"metadata":{"title":"산", "author":{"name":"최민호"}}}]
            },
            null,
            {
              "navigation":[{"title":"둘째 모음", "href":"/second"}],
              "publications":[null, {"metadata":{"identifier":"urn:book:3", "description":"<p>깊은 숲</p>",
                                                  "author":["김수아", {"name":"이지수"}, "", 42, {"name":" 정민 "}]}},
                              {"metadata":{"title":"끝"}}]
            }
          ]
        }
        """, contentType: "APPLICATION/OPDS+JSON")
        XCTAssertEqual(feed.kind, .acquisition)
        XCTAssertEqual(feed.navigation.map(\.title), ["맨 위", "첫 모음", "둘째 모음"])
        XCTAssertEqual(feed.publications, [
            OPDSPublication(title: "강", authors: ["박수진"]),
            OPDSPublication(title: "산", authors: ["최민호"]),
            OPDSPublication(identifier: "urn:book:3", title: "제목 없음", authors: ["김수아", "이지수", "정민"], summary: "깊은 숲"),
            OPDSPublication(title: "끝"),
        ])
    }

    func testOPDS2PrefersSizedThumbnailsAndIgnoresUnsafeImages() throws {
        let feed = try parse("""
        {"publications":[
          {"metadata":{"title":"나무"}, "images":[
            {"href":"unsized.jpg"},
            {"href":"large.jpg", "width":1200, "height":1600},
            {"href":"medium.jpg", "width":300},
            {"href":"small.jpg", "width":120, "height":180},
            {"href":"data:image/png,abc", "width":8, "height":8},
            {"href":"missing.jpg", "width":0, "height":0}
          ]},
          {"metadata":{"title":"꽃"}, "images":[{"href":"/fallback.jpg"}, {"href":"other.jpg"}]}
        ]}
        """)
        XCTAssertEqual(feed.publications.compactMap(\.thumbnailURL), [
            url("https://catalog.example/opds/small.jpg"), url("https://catalog.example/fallback.jpg"),
        ])
    }

    func testOPDS2AcquisitionsUseOuterTypeAndOnlyTopLevelUnsignedLength() throws {
        let feed = try parse("""
        {"publications":[{"metadata":{"title":"시간"}, "links":[
          {"rel":"http://opds-spec.org/acquisition", "href":"b.pdf", "type":"application/pdf", "length":true},
          {"rel":["alternate","http://opds-spec.org/acquisition/open-access"], "href":"a.epub",
           "type":"application/epub+zip", "length":18446744073709551615, "properties":{"length":1}},
          {"rel":"http://opds-spec.org/acquisition/sample", "href":"sample.txt", "type":"text/plain", "length":0},
          {"rel":"http://opds-spec.org/acquisition", "href":"c.cbz", "type":"application/x-cbz", "properties":{"length":17}},
          {"rel":"http://opds-spec.org/acquisition", "href":"d.zip", "type":"application/zip", "length":1.25},
          {"rel":"http://opds-spec.org/acquisition", "href":"locked.lcpl", "type":"application/vnd.readium.lcp.license.v1.0+json",
           "properties":{"indirectAcquisition":[{"type":"application/epub+zip"}]}},
          {"rel":"http://opds-spec.org/acquisition", "href":"untyped", "properties":{"indirectAcquisition":[{"type":"application/pdf"}]}},
          {"rel":"http://opds-spec.org/acquisition/buy", "href":"buy", "type":"application/epub+zip"},
          {"rel":"http://opds-spec.org/acquisition", "href":"rare.rar", "type":"application/x-rar-compressed"}
        ]}]}
        """)
        let links = try XCTUnwrap(feed.publications.first?.acquisitions)
        XCTAssertEqual(links.map(\.fileExtension), ["epub", "pdf", "cbz", "zip", "txt"])
        XCTAssertEqual(links.map(\.byteCount), [UInt64.max, nil, nil, nil, 0])
    }

    func testAtomRejectsUnsupportedIndirectTypesAnywhereInAnImportableLink() throws {
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/2010/catalog">
          <entry><title>별빛</title>
            <link rel="http://opds-spec.org/acquisition" href="/adept" type="application/epub+zip">
              <opds:indirectAcquisition type="APPLICATION/VND.ADOBE.ADEPT+XML; version=1"/>
            </link>
            <link rel="http://opds-spec.org/acquisition" href="/lcp" type="application/zip">
              <opds:indirectAcquisition type="application/epub+zip">
                <opds:indirectAcquisition type="application/vnd.readium.lcp.license.v1.0+json"/>
              </opds:indirectAcquisition>
            </link>
            <link rel="http://opds-spec.org/acquisition" href="/wrapper" type="application/zip">
              <opds:indirectAcquisition type="application/vnd.example.license">
                <opds:indirectAcquisition type="application/epub+zip"/>
              </opds:indirectAcquisition>
            </link>
            <link rel="http://opds-spec.org/acquisition" href="/book" type="application/zip">
              <opds:indirectAcquisition type="application/epub+zip"/>
            </link>
          </entry>
        </feed>
        """)
        XCTAssertEqual(feed.publications.first?.acquisitions.map(\.url), [url("https://catalog.example/book")])
    }

    func testAcquisitionsMarkedPaidOrProtectedAreNeverOfferedAsDirectImports() throws {
        let atom = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/2010/catalog">
          <entry><title>새벽</title>
            <link rel="http://opds-spec.org/acquisition/open-access" type="application/epub+zip" href="/paid">
              <opds:price currencycode="KRW"> 12.50 </opds:price>
            </link>
            <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/free">
              <opds:price currencycode="KRW">0.00</opds:price>
            </link>
          </entry>
        </feed>
        """)
        XCTAssertEqual(atom.publications.first?.acquisitions.map(\.url), [url("https://catalog.example/free")])

        let json = try parse("""
        {"publications":[{"metadata":{"title":"별"}, "links":[
          {"rel":"http://opds-spec.org/acquisition", "type":"application/epub+zip", "href":"/encrypted",
           "properties":{"encrypted":{}}},
          {"rel":"http://opds-spec.org/acquisition", "type":"application/epub+zip", "href":"/paid",
           "properties":{"price":{"currency":"KRW","value":12.50}}},
          {"rel":"http://opds-spec.org/acquisition", "type":"application/epub+zip", "href":"/adept",
           "properties":{"indirectAcquisition":{"type":"APPLICATION/VND.ADOBE.ADEPT+XML; version=1"}}},
          {"rel":"http://opds-spec.org/acquisition", "type":"application/epub+zip", "href":"/lcp",
           "properties":{"indirectAcquisition":[{"type":"application/zip","child":[
             {"type":"application/vnd.readium.lcp.license.v1.0+json"}]}]}},
          {"rel":"http://opds-spec.org/acquisition", "type":"application/epub+zip", "href":"/free",
           "properties":{"price":{"currency":"KRW","value":0},"indirectAcquisition":[{"type":"application/pdf"}]}}
        ]}]}
        """)
        XCTAssertEqual(json.publications.first?.acquisitions.map(\.url), [url("https://catalog.example/free")])
    }

    func testMediaTypeMappingNormalizesCaseAndParametersWithoutGuessing() {
        let supported = [
            "  APPLICATION/EPUB+ZIP ; version=3": "epub", "application/pdf": "pdf",
            "application/vnd.comicbook+zip": "cbz", "application/x-cbz": "cbz", "application/zip": "zip",
            "text/plain": "txt", "text/html": "html", "text/markdown": "md",
        ]
        for (mediaType, expected) in supported {
            XCTAssertEqual(OPDSParser.fileExtension(forMediaType: mediaType), expected, mediaType)
        }
        for mediaType in ["application/x-cbr", "application/vnd.rar", "application/x-mobipocket-ebook",
                          "application/vnd.amazon.ebook", "application/octet-stream", ""] {
            XCTAssertNil(OPDSParser.fileExtension(forMediaType: mediaType), mediaType)
        }
    }

    func testUnsafeURLsAreDroppedWithoutDiscardingSafeSiblings() throws {
        let feed = try parse("""
        {"navigation":[
          {"href":"javascript:alert(1)"}, {"href":"data:text/plain,hello"}, {"href":"file:///fictional"},
          {"href":"ftp://catalog.example/share"}, {"href":"https:///missing-host"},
          {"href":"https://user:password@catalog.example/private"}, {"href":"https://@catalog.example/empty"},
          {"href":"//safe.example/open", "title":"안전한 링크"}
        ], "publications":[{"metadata":{"title":"정원"}, "links":[
          {"rel":"http://opds-spec.org/acquisition", "type":"application/pdf", "href":"file:///fictional.pdf"}
        ]}], "links":[
          {"rel":"next", "href":"file:///fictional/page2"},
          {"rel":"search", "templated":true, "href":"data:text/plain,{?query}"}
        ]}
        """)
        XCTAssertEqual(feed.navigation, [OPDSNavigationEntry(title: "안전한 링크", url: url("https://safe.example/open"))])
        XCTAssertEqual(feed.publications.first?.acquisitions, [])
        XCTAssertNil(feed.nextURL)
        XCTAssertNil(feed.search)
        for template in ["javascript:{query}", "file:///{query}", "https://user@catalog.example/?q={query}",
                         "https:///missing-host?q={query}", "/bad/{query", "/bad/{nested{query}}"] {
            assertInvalid(try OPDSParser.searchURL(template: template, query: "책", baseURL: baseURL))
        }
        assertInvalid(try OPDSParser.searchURL(template: "/search{?query}", query: "책", baseURL: url("relative/base")))
    }

    func testDTDAndEntityDeclarationsAreRejectedForBothXMLDocuments() {
        let atom = """
        <!DOCTYPE feed [<!ENTITY external SYSTEM "file:///fictional-opds-fixture">]>
        <feed xmlns="http://www.w3.org/2005/Atom"><title>&external;</title></feed>
        """
        assertInvalid(try parse(atom))
        let openSearch = """
        <!DOCTYPE OpenSearchDescription>
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <Url type="application/atom+xml" template="/search?q={searchTerms}"/>
        </OpenSearchDescription>
        """
        assertInvalid(try OPDSParser.parseOpenSearchDescription(Data(openSearch.utf8), baseURL: baseURL))
    }

    func testMalformedDocumentsAndNonCatalogRootsAreRejected() throws {
        for input in ["", "{not valid}", "{}", #"{"metadata":{"title":"not a feed"},"links":[]}"#,
                      #"{"navigation":"not an array"}"#,
                      "<feed/>", #"<entry xmlns="http://www.w3.org/2005/Atom"/>"#,
                      #"<feed xmlns="http://www.w3.org/2005/Atom"><title></feed>"#] {
            assertInvalid(try parse(input))
        }
        assertInvalid(try parse(#"<feed xmlns="http://www.w3.org/2005/Atom"/>"#, contentType: "application/json"))
        assertInvalid(try OPDSParser.parseOpenSearchDescription(
            Data("<OpenSearchDescription/>".utf8), baseURL: baseURL))
        assertInvalid(try OPDSParser.parseOpenSearchDescription(Data("""
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <Url template="/no-search-variable"/>
        </OpenSearchDescription>
        """.utf8), baseURL: baseURL))
        let empty = try parse(#"{"publications":[]}"#)
        XCTAssertEqual(empty.kind, .acquisition)
        XCTAssertTrue(empty.publications.isEmpty)
    }

    func testByteCapAcceptsExactLimitAndRejectsOneExtraByte() throws {
        var data = Data(#"{"navigation":[]}"#.utf8)
        data.append(Data(repeating: 0x20, count: 8 * 1024 * 1024 - data.count))
        XCTAssertNoThrow(try OPDSParser.parseFeed(data, contentType: nil, baseURL: baseURL))
        data.append(0x20)
        assertInvalid(try OPDSParser.parseFeed(data, contentType: "application/opds+json", baseURL: baseURL))
        assertInvalid(try OPDSParser.parseOpenSearchDescription(data, baseURL: baseURL))
    }

    func testAtomEntryCapKeepsOnlyFirstTenThousand() throws {
        let repeatedEntry = #"<entry><title>앞</title><link rel="subsection" href="/before"/></entry>"#
        let lastEntry = #"<entry><title>뒤</title><link rel="subsection" href="/after"/></entry>"#
        let feed = try parse("""
        <feed xmlns="http://www.w3.org/2005/Atom">\(String(repeating: repeatedEntry, count: 10_000))\(lastEntry)</feed>
        """)
        XCTAssertEqual(feed.navigation.count, 10_000)
        XCTAssertEqual(feed.navigation.last?.url, url("https://catalog.example/before"))
    }

    func testOPDS2EntryCapIsCombinedAcrossKindsAndGroups() throws {
        let navigation = Array(repeating: #"{"href":"/nav"}"#, count: 9_998).joined(separator: ",")
        let feed = try parse("""
        {"navigation":[\(navigation)],"publications":[{"metadata":{"title":"첫 책"}}],"groups":[
          {"publications":[{"metadata":{"title":"마지막 책"}},{"metadata":{"title":"한도 이후"}}]},
          {"navigation":[{"href":"/not-included"}]}
        ]}
        """)
        XCTAssertEqual(feed.navigation.count, 9_998)
        XCTAssertEqual(feed.publications.map(\.title), ["첫 책", "마지막 책"])
    }

    private func parse(_ text: String, contentType: String? = nil) throws -> OPDSFeed {
        try OPDSParser.parseFeed(Data(text.utf8), contentType: contentType, baseURL: baseURL)
    }

    private func url(_ value: String) -> URL { URL(string: value)! }

    private func assertInvalid<T>(_ expression: @autoclosure () throws -> T, file: StaticString = #filePath,
                                  line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? RemoteLibraryError, .invalidResponse, file: file, line: line)
        }
    }
}
