import ArchiveKit
import XCTest

final class EPUBParserTests: XCTestCase {
    func testEPUB2BookWithNestedNCXCoverMetaAndKoreanChapters() throws {
        let book = try openEPUB(EPUBFixture.epub2Book())
        XCTAssertEqual(book.version, .epub2)
        XCTAssertEqual(book.packagePath, "OEBPS/content.opf")
        XCTAssertEqual(book.metadata, EPUBMetadata(
            title: "어린 왕자", authors: ["앙투안 드 생텍쥐페리", "김 번역"], language: "ko", identifier: "urn:uuid:1234"
        ))
        XCTAssertEqual(book.chapters.map(\.path), ["OEBPS/ch1.xhtml", "OEBPS/ch2.xhtml", "OEBPS/notes.xhtml"])
        XCTAssertEqual(book.chapters.map(\.isLinear), [true, true, false])
        XCTAssertEqual(book.chapters.map(\.title), ["1장 시작", "깊은 절", nil])
        XCTAssertEqual(book.chapters.map(\.id), [0, 1, 2])

        XCTAssertEqual(book.tocSource, .ncx)
        XCTAssertEqual(book.toc.map(\.title), ["1장 시작", "1.1 소절", "깊은 절", "2장", "외부 링크"])
        XCTAssertEqual(book.toc.map(\.depth), [0, 1, 2, 0, 0])
        XCTAssertEqual(book.toc.map(\.chapterIndex), [0, 0, 1, 1, nil])
        XCTAssertEqual(book.toc.map(\.fragment), [nil, "sec1", "deep", nil, nil])
        XCTAssertEqual(book.toc.map(\.id), [0, 1, 2, 3, 4])

        XCTAssertEqual(book.coverPath, "OEBPS/images/cover.jpg")
        let cover = try XCTUnwrap(book.coverImage())
        XCTAssertEqual(cover, EPUBResource(path: "OEBPS/images/cover.jpg", mimeType: "image/jpeg", data: EPUBFixture.jpegBytes))

        XCTAssertEqual(try book.chapterText(at: 0), "첫 번째 장\n옛날 옛적에 어린 왕자가 살았습니다.\n그는 작은 별에서 왔습니다.")
        XCTAssertEqual(try book.chapterText(at: 1), "두 번째 장의 이야기.")
        XCTAssertEqual(book.chapterIndex(forPath: "OEBPS/ch2.xhtml"), 1)
        XCTAssertNil(book.chapterIndex(forPath: "OEBPS/style.css"))
        XCTAssertEqual(book.manifest.first { $0.id == "css" }?.mediaType, "text/css")
    }

    func testEPUB3BookWithNestedNavCoverImageAndPercentEncodedNames() throws {
        let book = try openEPUB(EPUBFixture.epub3Book())
        XCTAssertEqual(book.version, .epub3)
        XCTAssertEqual(book.metadata.title, "The Book & Its \u{201C}Title\u{201D}")
        XCTAssertEqual(book.metadata.authors, ["Jane Doe"])
        XCTAssertEqual(book.metadata.identifier, "urn:isbn:9780000000000")
        XCTAssertEqual(book.chapters.map(\.path), ["OEBPS/text/ch1.xhtml", "OEBPS/text/chapter two.xhtml"])
        XCTAssertEqual(book.manifest.first { $0.id == "fig2" }?.path, "OEBPS/images/한글.png")
        XCTAssertEqual(book.manifest.first { $0.id == "nav" }?.properties, ["nav"])

        XCTAssertEqual(book.tocSource, .navigationDocument)
        XCTAssertEqual(book.toc.map(\.title), ["Chapter One", "Section é", "Heading only", "Chapter Two"])
        XCTAssertEqual(book.toc.map(\.depth), [0, 1, 2, 0])
        XCTAssertEqual(book.toc.map(\.chapterIndex), [0, 0, nil, 1])
        XCTAssertEqual(book.toc.map(\.fragment), [nil, "séc", nil, nil])
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", "Chapter Two"])

        let chapter = book.chapters[0].path
        let figure = try book.resolve("../images/fig1.png", relativeTo: chapter)
        XCTAssertEqual(figure, "OEBPS/images/fig1.png")
        XCTAssertEqual(try book.resolve("./../images/./fig1.png?v=2#top", relativeTo: chapter), figure)
        XCTAssertEqual(try book.resolve("../images/%ED%95%9C%EA%B8%80.png", relativeTo: chapter), "OEBPS/images/한글.png")
        XCTAssertEqual(try book.resolve("chapter%20two.xhtml#x", relativeTo: chapter), "OEBPS/text/chapter two.xhtml")
        XCTAssertEqual(try book.resolve("#s%C3%A9c", relativeTo: chapter), chapter)
        XCTAssertEqual(try book.resolve("OEBPS/images/fig1.png", relativeTo: ""), figure)
        XCTAssertEqual(try book.resource(atPath: figure), EPUBResource(path: figure, mimeType: "image/png", data: EPUBFixture.pngBytes))
        XCTAssertEqual(try book.resource(atPath: "OEBPS/images/한글.png").data, EPUBFixture.pngBytes)
        XCTAssertEqual(book.chapterIndex(forPath: "OEBPS/text/chapter two.xhtml"), 1)

        XCTAssertEqual(book.coverPath, "OEBPS/images/cover.png")
        XCTAssertEqual(try book.coverImage()?.mimeType, "image/png")
        XCTAssertEqual(try book.chapterText(at: 0), "Chapter One\nSee and .\nSection text.")
        let chapterResource = try book.resource(atPath: chapter)
        XCTAssertEqual(chapterResource.mimeType, "application/xhtml+xml")
        XCTAssertEqual(chapterResource.data, try book.chapterData(at: 0))
    }

    func testPageProgressionDirectionPreservesSpineOrderAndLinearFlags() throws {
        let cases: [(String?, EPUBPageProgressionDirection)] = [
            ("ltr", .ltr), ("rtl", .rtl), ("default", .default), (nil, .default), ("ttb", .default),
            (" \t rtl\r\n ", .rtl), ("RTL", .default), ("\u{00A0}rtl", .default),
        ]
        for (value, expected) in cases {
            let attribute = value.map { " page-progression-direction='\($0)'" } ?? ""
            let book = try openEPUB([
                EPUBFixture.container(),
                EPUBFixture.File("OEBPS/content.opf", """
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest>
                <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
                <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
                </manifest><spine\(attribute)><itemref idref="b" linear="no"/><itemref idref="a"/></spine></package>
                """),
                EPUBFixture.File("OEBPS/a.xhtml", EPUBFixture.xhtml("<p>A</p>")),
                EPUBFixture.File("OEBPS/b.xhtml", EPUBFixture.xhtml("<p>B</p>")),
            ])
            XCTAssertEqual(book.pageProgressionDirection, expected, "\(value.debugDescription)")
            XCTAssertEqual(book.chapters.map(\.manifestID), ["b", "a"])
            XCTAssertEqual(book.chapters.map(\.isLinear), [false, true])
        }
    }

    func testFixedLayoutComesFromTheBookOrEachItemref() throws {
        func chapters(metadata: String, spine: String) throws -> [Bool] {
            try openEPUB([
                EPUBFixture.container(),
                EPUBFixture.File("OEBPS/content.opf", """
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf"><metadata>\(metadata)</metadata><manifest>
                <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
                <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
                </manifest><spine>\(spine)</spine></package>
                """),
                EPUBFixture.File("OEBPS/a.xhtml", EPUBFixture.xhtml("<p>A</p>")),
                EPUBFixture.File("OEBPS/b.xhtml", EPUBFixture.xhtml("<p>B</p>")),
            ]).chapters.map(\.isPrePaginated)
        }
        let book = "<meta property=\"rendition:layout\">pre-paginated</meta>"
        XCTAssertEqual(try chapters(metadata: "", spine: "<itemref idref='a'/><itemref idref='b'/>"), [false, false])
        XCTAssertEqual(try chapters(metadata: book, spine: "<itemref idref='a'/><itemref idref='b'/>"), [true, true])
        XCTAssertEqual(try chapters(
            metadata: book, spine: "<itemref idref='a' properties='rendition:layout-reflowable'/><itemref idref='b'/>"
        ), [false, true])
        XCTAssertEqual(try chapters(
            metadata: "<meta property=\"rendition:layout\">reflowable</meta>",
            spine: "<itemref idref='a'/><itemref idref='b' properties='page-spread-left rendition:layout-pre-paginated'/>"
        ), [false, true])
    }

    func testSpineFallbackSkipsUnreadableItemsAndNumbersChapters() throws {
        let book = try openEPUB(EPUBFixture.minimalBook(
            manifest: """
            <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
            <item id="img" href="pic.png" media-type="image/png"/>
            <item id="gone" href="missing.xhtml" media-type="application/xhtml+xml"/>
            <item id="b" href="b.html"/>
            """,
            spine: "<itemref idref='a'/><itemref idref='img'/><itemref idref='gone'/><itemref idref='unknown'/><itemref idref='b'/><itemref idref='a'/>",
            extra: [
                .init("OEBPS/a.xhtml", "<p>A</p>"), .init("OEBPS/b.html", "<p>B</p>"),
                .init("OEBPS/pic.png", data: EPUBFixture.pngBytes),
            ]
        ))
        XCTAssertEqual(book.tocSource, .spine)
        XCTAssertEqual(book.chapters.map(\.path), ["OEBPS/a.xhtml", "OEBPS/b.html"])
        XCTAssertEqual(book.chapters.map(\.mediaType), ["application/xhtml+xml", "text/html"])
        XCTAssertEqual(book.toc, [
            EPUBTOCEntry(id: 0, title: "챕터 1", depth: 0, chapterIndex: 0, fragment: nil),
            EPUBTOCEntry(id: 1, title: "챕터 2", depth: 0, chapterIndex: 1, fragment: nil),
        ])
        XCTAssertEqual(book.chapters.map(\.title), [nil, nil])
        XCTAssertNil(book.coverPath)
        XCTAssertNil(try book.coverImage())
        XCTAssertEqual(book.metadata, EPUBMetadata(title: nil, authors: [], language: nil, identifier: nil))
    }

    func testMissingSpineItemsFollowFallbacksThroughMissingXHTML() throws {
        for (href, mediaType) in [("primary.bin", "application/octet-stream"), ("primary.xhtml", "application/xhtml+xml")] {
            let book = try openEPUB(EPUBFixture.minimalBook(
                manifest: """
                <item id='primary' href='\(href)' media-type='\(mediaType)' fallback='intermediate'/>
                <item id='intermediate' href='missing.xhtml' media-type='application/xhtml+xml' fallback='backup'/>
                <item id='backup' href='./%66allback.xhtml' media-type='application/xhtml+xml'/>
                """,
                spine: "<itemref idref='primary'/><itemref idref='primary'/>",
                extra: [.init("OEBPS/Fallback.xhtml", EPUBFixture.xhtml("<p>Fallback text</p>"))]
            ))
            XCTAssertEqual(book.manifest.map(\.id), ["backup"], href)
            XCTAssertEqual(book.chapters.map(\.manifestID), ["backup"], href)
            XCTAssertEqual(book.chapters.map(\.path), ["OEBPS/Fallback.xhtml"], href)
            XCTAssertEqual(try book.chapterText(at: 0), "Fallback text", href)
            XCTAssertNil(book.chapterIndex(forPath: "OEBPS/\(href)"), href)
        }
    }

    func testMissingSpineItemsWithUnresolvableOrCyclicFallbacksLeaveSpineEmpty() {
        for link in ["", " fallback='primary'"] {
            let files = EPUBFixture.minimalBook(
                manifest: """
                <item id='primary' href='primary.bin' media-type='application/octet-stream' fallback='backup'/>
                <item id='backup' href='missing.xhtml' media-type='application/xhtml+xml'\(link)/>
                """,
                spine: "<itemref idref='primary'/>"
            )
            assertEPUBError(try openEPUB(files), .emptySpine)
        }
    }

    func testUnsafeMissingManifestPathsCannotLeadToExistingFallbacks() {
        for href in ["../../outside.bin", "%2Fabsolute.bin", "https://example.org/file.bin", "bad%5Cname.bin",
                     "%00file.bin", "%FF.bin", "#fragment"] {
            let files = EPUBFixture.minimalBook(
                manifest: """
                <item id='primary' href='primary.bin' fallback='unsafe'/>
                <item id='unsafe' href='\(href)' fallback='backup'/>
                <item id='backup' href='backup.xhtml' media-type='application/xhtml+xml'/>
                """,
                spine: "<itemref idref='primary'/><itemref idref='unsafe'/>",
                extra: [.init("OEBPS/backup.xhtml", EPUBFixture.xhtml("<p>Backup</p>"))]
            )
            XCTAssertThrowsError(try openEPUB(files), href) {
                XCTAssertEqual($0 as? EPUBError, .emptySpine, href)
            }
        }
    }

    func testExistingManifestItemOverridesAnEarlierMissingDuplicateAndItsFallback() {
        let files = EPUBFixture.minimalBook(
            manifest: """
            <item id='primary' href='missing.bin' fallback='backup'/>
            <item id='primary' href='existing.png' media-type='image/png'/>
            <item id='backup' href='backup.xhtml' media-type='application/xhtml+xml'/>
            """,
            spine: "<itemref idref='primary'/>",
            extra: [.init("OEBPS/existing.png", data: EPUBFixture.pngBytes),
                    .init("OEBPS/backup.xhtml", EPUBFixture.xhtml("<p>Backup</p>"))]
        )
        assertEPUBError(try openEPUB(files), .emptySpine)
    }

    func testMissingManifestFallbacksSpendTheManifestItemBudget() throws {
        let limits = EPUBLimits(archive: ArchiveOpenLimits(maxEntryCount: 4, maxTotalUncompressedBytes: .max))
        func files(missingCount: Int) -> [EPUBFixture.File] {
            let missing = (0..<missingCount).map {
                "<item id='missing\($0)' href='missing\($0).bin' fallback='backup'/>"
            }
            let backup = "<item id='backup' href='backup.xhtml' media-type='application/xhtml+xml'/>"
            return EPUBFixture.minimalBook(
                manifest: missing.joined() + backup, spine: "<itemref idref='missing0'/>",
                extra: [.init("OEBPS/backup.xhtml", EPUBFixture.xhtml("<p>Backup</p>"))]
            )
        }
        XCTAssertEqual(try openEPUB(files(missingCount: 3), limits: limits).chapters.map(\.manifestID), ["backup"])
        assertEPUBError(try openEPUB(files(missingCount: 4), limits: limits), .malformedPackageDocument)
    }

    func testCoverMetaPointingAtNonImageYieldsNoCoverImage() throws {
        let book = try openEPUB(EPUBFixture.minimalBook(
            manifest: "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/>",
            spine: "<itemref idref='a'/>",
            extra: [.init("OEBPS/a.xhtml", "<p>A</p>")]
        ).map {
            var file = $0
            if file.name == "OEBPS/content.opf" {
                file.data = Data("""
                <package><metadata><meta name="cover" content="a"/></metadata>
                <manifest><item id='a' href='a.xhtml' media-type='application/xhtml+xml'/></manifest>
                <spine><itemref idref='a'/></spine></package>
                """.utf8)
            }
            return file
        })
        XCTAssertEqual(book.coverPath, "OEBPS/a.xhtml")
        XCTAssertNil(try book.coverImage())
    }

    func testTOCLimitsTruncateEntriesAndDepth() throws {
        var limits = EPUBLimits.standard
        limits.maxTOCDepth = 1
        XCTAssertEqual(try openEPUB(EPUBFixture.epub2Book(), limits: limits).toc.map(\.title), ["1장 시작", "2장", "외부 링크"])
        limits = .standard
        limits.maxTOCEntries = 2
        let book = try openEPUB(EPUBFixture.epub3Book(), limits: limits)
        XCTAssertEqual(book.toc.map(\.title), ["Chapter One", "Section é"])
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", nil])
    }

    func testEncryptionOtherThanFontObfuscationIsDRM() throws {
        let encryption = EPUBFixture.File("META-INF/encryption.xml", """
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/a.otf"/></enc:CipherData>
          </enc:EncryptedData>
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """)
        assertEPUBError(try openEPUB(EPUBFixture.epub2Book() + [encryption]), .drmProtected)
        let noMethod = EPUBFixture.File("META-INF/encryption.xml", """
        <encryption><EncryptedData><CipherData><CipherReference URI="OEBPS/ch1.xhtml"/></CipherData></EncryptedData></encryption>
        """)
        assertEPUBError(try openEPUB(EPUBFixture.epub2Book() + [noMethod]), .drmProtected)
    }

    func testFontObfuscationOnlyIsAcceptedButFontsAreRefused() throws {
        let encryption = EPUBFixture.File("META-INF/encryption.xml", """
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/a%20b.otf"/></enc:CipherData>
          </enc:EncryptedData>
          <EncryptedData xmlns="http://www.w3.org/2001/04/xmlenc#">
            <EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/>
            <CipherData><CipherReference URI="OEBPS/fonts/c.ttf"/></CipherData>
          </EncryptedData>
        </encryption>
        """)
        let fonts: [EPUBFixture.File] = [
            .init("OEBPS/fonts/a b.otf", data: Data(repeating: 1, count: 32)),
            .init("OEBPS/fonts/c.ttf", data: Data(repeating: 2, count: 32)),
            .init("OEBPS/fonts/plain.woff2", data: Data(repeating: 3, count: 32)),
        ]
        let book = try openEPUB(EPUBFixture.epub2Book() + [encryption] + fonts)
        assertEPUBError(try book.resource(atPath: "OEBPS/fonts/a b.otf"), .unsafeResourcePath("OEBPS/fonts/a b.otf"))
        assertEPUBError(try book.resource(atPath: "OEBPS/fonts/c.ttf"), .unsafeResourcePath("OEBPS/fonts/c.ttf"))
        XCTAssertEqual(try book.resource(atPath: "OEBPS/fonts/plain.woff2").mimeType, "font/woff2")
    }

    func testMalformedContainerPackageAndSpine() throws {
        let opf = EPUBFixture.epub2Book().filter { $0.name != "META-INF/container.xml" }
        assertEPUBError(try openEPUB(opf), .notEPUB)
        assertEPUBError(try openEPUB(opf + [.init("META-INF/container.xml", "this is <not> a container")]), .malformedContainer)
        assertEPUBError(try openEPUB(opf + [.init("META-INF/container.xml", "<container><rootfiles><rootfile full-path=''/></rootfiles></container>")]),
                        .malformedContainer)
        assertEPUBError(try openEPUB(opf + [EPUBFixture.container("OEBPS/missing.opf")]), .missingPackageDocument)
        assertEPUBError(try openEPUB(opf + [EPUBFixture.container("../outside.opf")]), .unsafeResourcePath("../outside.opf"))

        assertEPUBError(try openEPUB([EPUBFixture.container(), .init("OEBPS/content.opf", "garbage, not a package")]),
                        .malformedPackageDocument)
        assertEPUBError(try openEPUB([EPUBFixture.container(), .init("OEBPS/content.opf", "<package><metadata/><spine/></package>")]),
                        .malformedPackageDocument)
        assertEPUBError(try openEPUB(EPUBFixture.minimalBook(manifest: "", spine: "")), .emptySpine)
        assertEPUBError(try openEPUB(EPUBFixture.minimalBook(
            manifest: "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/>", spine: "<itemref idref='a'/>"
        )), .emptySpine)
        assertEPUBError(try openEPUB(EPUBFixture.minimalBook(
            manifest: "<item id='a' href='../../a.xhtml' media-type='application/xhtml+xml'/>", spine: "<itemref idref='a'/>",
            extra: [.init("a.xhtml", "<p>x</p>")]
        )), .emptySpine)
    }

    func testZipFailuresMapToArchiveAndReadErrors() throws {
        assertEPUBError(try EPUBParser.open(fileURL: epubURL(data: Data("not a zip".utf8))), .archive(.notZipArchive))
        var limits = EPUBLimits.standard
        limits.archive = ArchiveOpenLimits(maxEntryCount: 2, maxTotalUncompressedBytes: .max)
        assertEPUBError(try openEPUB(EPUBFixture.epub2Book(), limits: limits), .archive(.entryCountLimitExceeded(limit: 2)))

        var files = EPUBFixture.epub2Book()
        files[0].declaredCRC = 0xDEADBEEF
        assertEPUBError(try openEPUB(files), .read(.checksumMismatch))
        files = EPUBFixture.epub2Book()
        let chapter = try XCTUnwrap(files.firstIndex { $0.name == "OEBPS/ch2.xhtml" })
        files[chapter].declaredCRC = 0xDEADBEEF
        let book = try openEPUB(files)
        assertEPUBError(try book.chapterData(at: 1), .read(.checksumMismatch))
        assertEPUBError(try book.chapterData(at: 3), .resourceNotFound("3"))
    }

    func testParseAcceptsAnyArchiveReading() throws {
        let records = EPUBFixture.epub3Book().map {
            InMemoryArchive.Record(entry: ArchiveEntry(path: $0.name, kind: .file), bytes: $0.data)
        }
        let book = try EPUBParser.parse(archive: InMemoryArchive(entries: records, limits: .epubBook))
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.tocSource, .navigationDocument)
    }

    func testEPUBBookLimitsAndStandardDefaults() {
        let limits = ArchiveOpenLimits.epubBook
        XCTAssertEqual(limits.maxEntryCount, 10_000)
        XCTAssertEqual(limits.maxTotalUncompressedBytes, 2 << 30)
        XCTAssertEqual(limits.maxCompressionRatio, 200)
        XCTAssertEqual(EPUBLimits.standard.archive, .epubBook)
        XCTAssertEqual(EPUBLimits.standard.maxChapterBytes, 32 << 20)
        XCTAssertEqual(EPUBLimits.standard.maxTOCDepth, 16)
    }

    func testLargeBookWithOverOneThousandChaptersAndNCXResolvesAllChaptersAndTitles() throws {
        let chapterCount = 1_024
        var manifestItems = "<item id='ncx' href='toc.ncx' media-type='application/x-dtbncx+xml'/>"
        var spineItems = ""
        var navPoints = ""
        var records: [InMemoryArchive.Record] = [
            InMemoryArchive.Record(
                entry: ArchiveEntry(path: "META-INF/container.xml", kind: .file),
                bytes: EPUBFixture.container().data
            )
        ]
        records.reserveCapacity(chapterCount + 3)

        for i in 0..<chapterCount {
            let id = "ch\(i)"
            let href = "text/chapter_\(i).xhtml"
            let title = "제\(i + 1)장 이야기"
            manifestItems += "<item id='\(id)' href='\(href)' media-type='application/xhtml+xml'/>"
            spineItems += "<itemref idref='\(id)'/>"
            navPoints += "<navPoint id='n\(i)'><navLabel><text>\(title)</text></navLabel><content src='\(href)#top'/></navPoint>"
            let chapterBytes = Data("<html><head><title>\(title)</title></head><body><p id='top'>본문 \(i + 1)</p></body></html>".utf8)
            records.append(InMemoryArchive.Record(
                entry: ArchiveEntry(path: "OEBPS/\(href)", kind: .file),
                bytes: chapterBytes
            ))
        }

        let opf = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="2.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>대장편 소설</dc:title>
            <dc:language>ko</dc:language>
            <dc:identifier id="uid">urn:uuid:large-1024</dc:identifier>
          </metadata>
          <manifest>\(manifestItems)</manifest>
          <spine toc="ncx">\(spineItems)</spine>
        </package>
        """.utf8)
        let ncx = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>\(navPoints)</navMap>
        </ncx>
        """.utf8)
        records.append(InMemoryArchive.Record(entry: ArchiveEntry(path: "OEBPS/content.opf", kind: .file), bytes: opf))
        records.append(InMemoryArchive.Record(entry: ArchiveEntry(path: "OEBPS/toc.ncx", kind: .file), bytes: ncx))

        let book = try EPUBParser.parse(archive: InMemoryArchive(entries: records, limits: .epubBook))
        XCTAssertEqual(book.chapters.count, chapterCount)
        XCTAssertEqual(book.toc.count, chapterCount)
        XCTAssertEqual(book.tocSource, .ncx)
        XCTAssertEqual(book.chapters.first?.title, "제1장 이야기")
        XCTAssertEqual(book.chapters.last?.title, "제\(chapterCount)장 이야기")
        XCTAssertEqual(book.chapterIndex(forPath: "OEBPS/text/chapter_1023.xhtml"), 1_023)
        XCTAssertEqual(try book.chapterText(at: 1_023), "본문 1024")
        XCTAssertTrue(try EPUBMarkupCheck.isWellFormedXML(book.chapterData(at: 512)))
    }
}
