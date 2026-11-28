@testable import ArchiveKit
import XCTest

/// Regressions for the security and robustness review of the EPUB engine.
final class EPUBHardeningTests: XCTestCase {
    private let chapterItem = "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/>"

    /// One readable chapter `a` plus the given manifest, spine and files.
    private func book(manifest: String = "", spine: String = "", extra: [EPUBFixture.File] = []) -> [EPUBFixture.File] {
        EPUBFixture.minimalBook(manifest: chapterItem + manifest, spine: "<itemref idref='a'/>" + spine,
                                extra: [.init("OEBPS/a.xhtml", "<p>A</p>")] + extra)
    }

    private func book(opf: String, extra: [EPUBFixture.File] = []) -> [EPUBFixture.File] {
        [EPUBFixture.container(), .init("OEBPS/content.opf", opf), .init("OEBPS/a.xhtml", "<p>A</p>")] + extra
    }

    private func replacing(_ files: [EPUBFixture.File], _ name: String, with text: String) -> [EPUBFixture.File] {
        files.map { $0.name == name ? EPUBFixture.File(name, text) : $0 }
    }

    private func nav(_ items: String) -> String {
        """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
        <nav epub:type="toc"><ol>\(items)</ol></nav></body></html>
        """
    }

    // MARK: M1 shared refusal check

    func testRefusedAreasAreNeverChaptersOrResourcesIncludingCombiningMarkComponents() throws {
        let hidden = "META-INF/\u{301}secret.xhtml"
        let package = try openEPUB(book(
            manifest: """
            <item id='m' href='../META-INF/hidden.xhtml' media-type='application/xhtml+xml'/>
            <item id='c' href='../META-INF/%CC%81secret.xhtml' media-type='application/xhtml+xml'/>
            <item id='t' href='../mimetype' media-type='application/xhtml+xml'/>
            """,
            spine: "<itemref idref='m'/><itemref idref='c'/><itemref idref='t'/>",
            extra: [.init("META-INF/hidden.xhtml", "<p>hidden</p>"), .init(hidden, "<p>secret</p>")]
        ))
        XCTAssertEqual(package.chapters.map(\.path), ["OEBPS/a.xhtml"])
        XCTAssertEqual(try package.resolve("../META-INF/%CC%81secret.xhtml", relativeTo: "OEBPS/a.xhtml"), hidden)
        assertEPUBError(try package.resource(atPath: hidden), .unsafeResourcePath(hidden))
        assertEPUBError(try package.resource(atPath: "Meta-Inf/hidden.xhtml"), .unsafeResourcePath("Meta-Inf/hidden.xhtml"))
        XCTAssertEqual(EPUBPath.normalize("a/\u{301}/../b", relativeToFile: ""), "a/b")
    }

    // MARK: M2 encryption.xml

    private func encryption(_ records: String, root: String = "encryption") -> EPUBFixture.File {
        .init("META-INF/encryption.xml", """
        <\(root) xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">\(records)</\(root)>
        """)
    }

    private func record(_ uri: String, method: String = "http://www.idpf.org/2008/embedding") -> String {
        "<enc:EncryptedData><enc:EncryptionMethod Algorithm='\(method)'/><enc:CipherData><enc:CipherReference URI='\(uri)'/></enc:CipherData></enc:EncryptedData>"
    }

    func testEncryptionDocumentFailsClosedUnlessEveryRecordIsCompleteFontObfuscation() throws {
        let base = book(extra: [.init("OEBPS/fonts/a.otf", data: Data(repeating: 1, count: 16))])
        let fontOnly = try openEPUB(base + [encryption(record("OEBPS/fonts/a.otf"))])
        assertEPUBError(try fontOnly.resource(atPath: "OEBPS/fonts/a.otf"), .unsafeResourcePath("OEBPS/fonts/a.otf"))
        XCTAssertNoThrow(try openEPUB(base + [encryption("")]))

        let method = "<enc:EncryptionMethod Algorithm='http://www.idpf.org/2008/embedding'/>"
        let rejected: [EPUBFixture.File] = [
            .init("META-INF/encryption.xml", "not markup at all"),
            encryption("", root: "other"),
            encryption("<enc:EncryptedKey/>"),
            encryption("<enc:EncryptedData/>"),
            encryption("<enc:EncryptedData>\(method)</enc:EncryptedData>"),
            encryption("<enc:EncryptedData>\(method)<enc:CipherData/></enc:EncryptedData>"),
            encryption(record("OEBPS/fonts/missing.otf")),
            encryption(record("OEBPS/a.xhtml")),
            encryption(record("OEBPS/fonts/a.otf#x")),
            encryption(record("OEBPS/fonts/a.otf?v=1")),
            encryption(record("../OEBPS/fonts/a.otf")),
            encryption(record("")),
            encryption(record("OEBPS/fonts/a.otf", method: "http://www.w3.org/2001/04/xmlenc#aes128-cbc")),
            encryption("""
            <enc:EncryptedData>\(method)<enc:EncryptionMethod Algorithm='http://www.w3.org/2001/04/xmlenc#aes128-cbc'/>
            <enc:CipherData><enc:CipherReference URI='OEBPS/fonts/a.otf'/></enc:CipherData></enc:EncryptedData>
            """),
            encryption("""
            <enc:EncryptedData>\(method)<enc:CipherData><enc:CipherReference URI='OEBPS/fonts/a.otf'/>
            <enc:CipherReference URI='OEBPS/a.xhtml'/></enc:CipherData></enc:EncryptedData>
            """),
            encryption(record("OEBPS/fonts/a.otf") + "<unknown/>"),
        ]
        for file in rejected {
            assertEPUBError(try openEPUB(base + [file]), .drmProtected)
        }
    }

    func testEncryptionAndContainerDocumentsMustBeWellFormed() throws {
        let base = book(extra: [.init("OEBPS/fonts/a.otf", data: Data(repeating: 1, count: 16))])
        let open = "<encryption xmlns='urn:oasis:names:tc:opendocument:xmlns:container' xmlns:enc='http://www.w3.org/2001/04/xmlenc#'>"
        let font = record("OEBPS/fonts/a.otf")
        func encryptionFile(_ text: String) -> EPUBFixture.File { .init("META-INF/encryption.xml", text) }
        let doctype = "<!DOCTYPE encryption [<!ENTITY x \"y\">]><!-- note -->"
        XCTAssertNoThrow(try openEPUB(base + [encryptionFile(doctype + open + font + "</encryption>")]))
        XCTAssertNoThrow(try openEPUB(base + [encryptionFile(open + font + "</encryption \t\r\n>")]))
        for text in [
            open + font + "</encryption extra>",                 // junk after the end-tag name
            open + font + "</encryption/>",
            open + font,                                        // root never closed
            open + font + "</encryption",                       // close tag cut off
            open + font + "</other></encryption>",              // mismatched end tag
            open + font + "</encryption></encryption>",         // stray end tag
            open + "<enc:EncryptedData>" + font + "</encryption>", // inner element left open
            open + font + "</encryption><!-- ",                  // comment cut off
            open + "<enc:EncryptedData", // start tag cut off
        ] {
            assertEPUBError(try openEPUB(base + [encryptionFile(text)]), .drmProtected)
        }
        let container = "<container><rootfiles><rootfile full-path='OEBPS/content.opf' media-type='application/oebps-package+xml'/></rootfiles>"
        let files = book().filter { $0.name != "META-INF/container.xml" }
        XCTAssertNoThrow(try openEPUB(files + [.init("META-INF/container.xml", container + "</container>")]))
        assertEPUBError(try openEPUB(files + [.init("META-INF/container.xml", container)]), .malformedContainer)
        assertEPUBError(try openEPUB(files + [.init("META-INF/container.xml", container + "</container extra>")]),
                        .malformedContainer)
        assertEPUBError(try openEPUB(files + [.init("META-INF/container.xml", container + "</Container>")]),
                        .malformedContainer)
    }

    func testRightsXMLAloneOpensButNotAlongsideEncryption() throws {
        let rights = EPUBFixture.File("META-INF/rights.xml", "<rights xmlns='http://ns.adobe.com/adept'><licenseToken/></rights>")
        XCTAssertEqual(try openEPUB(book() + [rights]).chapters.count, 1)
        let encrypted = encryption(record("OEBPS/a.xhtml", method: "http://www.w3.org/2001/04/xmlenc#aes128-cbc"))
        assertEPUBError(try openEPUB(book() + [rights, encrypted]), .drmProtected)
    }

    // MARK: M3 budgets and metadata

    func testMetadataReadsOnlyDirectChildrenAndCapsAuthors() throws {
        let manifest = "<manifest>\(chapterItem)</manifest><spine><itemref idref='a'/></spine>"
        let nested = try openEPUB(book(opf: """
        <package version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:creator>A<dc:creator>B<dc:creator>C</dc:creator></dc:creator></dc:creator>
        <meta><dc:title>Nested</dc:title><dc:creator>Inner</dc:creator></meta><dc:title>Real</dc:title>
        </metadata>\(manifest)</package>
        """))
        XCTAssertEqual(nested.metadata.authors, ["ABC"])
        XCTAssertEqual(nested.metadata.title, "Real")

        let creators = (0..<100).map { "<dc:creator>Author \($0)</dc:creator>" }.joined()
        let many = try openEPUB(book(opf: "<package><metadata>\(creators)</metadata>\(manifest)</package>"))
        XCTAssertEqual(many.metadata.authors.count, EPUBParser.maxAuthors)
        XCTAssertEqual(many.metadata.authors.first, "Author 0")
    }

    func testManifestKeepsOnlyExistingFilesWithinArchiveBudgets() throws {
        let missing = (0..<200).map { "<item id='m\($0)' href='deep/dir/missing\($0).xhtml' media-type='application/xhtml+xml'/>" }
        let package = try openEPUB(book(manifest: missing.joined(), spine: "<itemref idref='m1'/>"))
        XCTAssertEqual(package.manifest.map(\.id), ["a"])
        XCTAssertEqual(package.chapters.map(\.path), ["OEBPS/a.xhtml"])

        let aliases = (0..<20).map { "<item id='alias\($0)' href='a.xhtml' media-type='application/xhtml+xml'/>" }.joined()
        func limits(entries: UInt64 = 100, nameBytes: UInt64 = 1_024) -> EPUBLimits {
            var limits = EPUBLimits.standard
            limits.archive = ArchiveOpenLimits(maxEntryCount: entries, maxTotalUncompressedBytes: 1 << 30,
                                               maxIndexNameBytes: nameBytes)
            return limits
        }
        XCTAssertEqual(try openEPUB(book(manifest: aliases), limits: limits()).manifest.count, 21)
        assertEPUBError(try openEPUB(book(manifest: aliases), limits: limits(entries: 10)), .malformedPackageDocument)
        assertEPUBError(try openEPUB(book(manifest: aliases), limits: limits(nameBytes: 300)), .malformedPackageDocument)
    }

    func testScannedAttributesCountAgainstTheTreeBudgetEvenWhenDropped() throws {
        // 1_200 tags × 256 kept attributes stay under 300k retained; scanned ones do not.
        let tag = "<x " + (0..<300).map { "a\($0)=''" }.joined(separator: " ") + "/>"
        let metadata = String(repeating: tag, count: 1_100)
        let opf = "<package version='2.0'><metadata>\(metadata)</metadata><manifest>"
            + "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/></manifest>"
            + "<spine><itemref idref='a'/></spine></package>"
        let files = book().filter { $0.name != "OEBPS/content.opf" } + [.init("OEBPS/content.opf", opf)]
        assertEPUBError(try openEPUB(files), .malformedPackageDocument)
        let fewer = opf.replacingOccurrences(of: metadata, with: String(repeating: tag, count: 900))
        XCTAssertNoThrow(try openEPUB(book().filter { $0.name != "OEBPS/content.opf" } + [.init("OEBPS/content.opf", fewer)]))
    }

    func testTreeBudgetsBoundMetadataDocuments() throws {
        // Stored, because the filler would trip the archive's compression-ratio limit first.
        let filler = String(repeating: "<x/>", count: 160_000)
        let manifest = "<manifest>\(chapterItem)</manifest><spine><itemref idref='a'/></spine>"
        let opf = EPUBFixture.File("OEBPS/content.opf", "<package><metadata>\(filler)</metadata>\(manifest)</package>",
                                   stored: true)
        assertEPUBError(try openEPUB(book().map { $0.name == opf.name ? opf : $0 }), .malformedPackageDocument)
        // An oversized navigation document is skipped in favour of the NCX.
        let files = EPUBFixture.epub3Book()
        let navText = String(decoding: try XCTUnwrap(files.first { $0.name == "OEBPS/nav.xhtml" }).data, as: UTF8.self)
        let bigNav = EPUBFixture.File("OEBPS/nav.xhtml", navText + filler, stored: true)
        let big = try openEPUB(files.map { $0.name == bigNav.name ? bigNav : $0 })
        XCTAssertEqual(big.tocSource, .ncx)
        XCTAssertEqual(big.toc.map(\.title), ["NCX only"])

        let budget = MarkupElement.Budget(maxNodes: 100, maxAttributes: 2, maxTextBytes: 8)
        XCTAssertThrowsError(try MarkupElement.parse(Data("<a>hello</a><b>world</b>".utf8), budget: budget)) {
            XCTAssertTrue($0 is MarkupElement.BudgetExceeded)
        }
        XCTAssertThrowsError(try MarkupElement.parse(Data("<a x='1' y='2' z='3'/>".utf8), budget: budget)) {
            XCTAssertTrue($0 is MarkupElement.BudgetExceeded)
        }
        XCTAssertNoThrow(try MarkupElement.parse(Data("<a x='1'>hello</a>".utf8), budget: budget))

        let attributes = (0..<1_000).map { "a\($0)='v'" }.joined(separator: " ")
        var tokenizer = MarkupTokenizer(bytes: Array("<a \(attributes)/>".utf8))
        guard case .startTag(let tag)? = try tokenizer.next() else { return XCTFail("expected a start tag") }
        XCTAssertEqual(tag.attributes.count, MarkupTokenizer.defaultMaxAttributesPerTag)
        XCTAssertTrue(tag.selfClosing)
    }

    func testTOCWorkAndLabelLengthAreBounded() throws {
        var limits = EPUBLimits.standard
        limits.maxTOCEntries = 1
        let empties = String(repeating: "<li><a href='text/ch1.xhtml'></a></li>", count: 10)
        let files = replacing(EPUBFixture.epub3Book(), "OEBPS/nav.xhtml",
                              with: nav(empties + "<li><a href='text/ch1.xhtml'>Late</a></li>"))
        let bounded = try openEPUB(files, limits: limits)
        XCTAssertEqual(bounded.tocSource, .ncx)
        XCTAssertEqual(bounded.toc.map(\.title), ["NCX only"])

        let long = String(repeating: "가", count: 2_000)
        let labelled = try openEPUB(replacing(EPUBFixture.epub3Book(), "OEBPS/nav.xhtml",
                                              with: nav("<li><a href='text/ch1.xhtml'>\(long)</a></li>")))
        let title = try XCTUnwrap(labelled.toc.first?.title)
        XCTAssertLessThanOrEqual(title.utf8.count, EPUBParser.maxTOCLabelBytes)
        XCTAssertTrue(long.hasPrefix(title))
        XCTAssertFalse(title.isEmpty)
    }

    // MARK: M4 text extraction

    func testDeepSkippedNestingNeverLeaksAndUnmatchedEndTagsStayCheap() throws {
        let depth = 300
        let markup = String(repeating: "<noscript>", count: depth) + "hidden"
            + String(repeating: "</noscript>", count: depth - 1) + "still hidden</noscript><p>shown</p>"
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: markup), ["shown"])

        let count = 20_000
        let heavy = String(repeating: "<noscript>", count: count) + String(repeating: "</b>", count: count)
            + String(repeating: "</noscript>", count: count) + "<p>ok</p>"
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: heavy), ["ok"])
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: "<html><head><title>T<body><p>body</p>"), ["body"])
    }

    func testTokenizerChecksCancellationInsideLongScans() async throws {
        for markup in [String(repeating: "a", count: 200_000), "<!--" + String(repeating: "b", count: 200_000)] {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                var tokenizer = MarkupTokenizer(bytes: Array(markup.utf8))
                return try tokenizer.next()
            }
            do {
                _ = try await task.value
                XCTFail("Cancelled scan returned a token")
            } catch is CancellationError {}
        }
    }

    // MARK: M5 spine fallbacks and SVG

    func testSpineFallbackChainsAndSVGContentDocuments() throws {
        let package = try openEPUB(book(
            manifest: """
            <item id='x' href='x.xml' media-type='application/x-custom' fallback='y'/>
            <item id='y' href='y.dat' media-type='application/x-other' fallback='z'/>
            <item id='z' href='z.xhtml' media-type='application/xhtml+xml'/>
            <item id='loop1' href='l1.xml' media-type='application/x-custom' fallback='loop2'/>
            <item id='loop2' href='l2.xml' media-type='application/x-custom' fallback='loop1'/>
            <item id='svg' href='page.svg' media-type='image/svg+xml'/>
            <item id='ncx' href='toc.ncx' media-type='application/x-dtbncx+xml'/>
            """,
            spine: "<itemref idref='x'/><itemref idref='loop1'/><itemref idref='svg'/>",
            extra: [
                .init("OEBPS/x.xml", "<custom/>"), .init("OEBPS/y.dat", "data"), .init("OEBPS/z.xhtml", "<p>Z</p>"),
                .init("OEBPS/l1.xml", "<l/>"), .init("OEBPS/l2.xml", "<l/>"),
                .init("OEBPS/page.svg", "<svg xmlns='http://www.w3.org/2000/svg'><title>t</title><text>SVG words</text></svg>"),
                .init("OEBPS/toc.ncx", """
                <ncx><navMap>
                <navPoint><navLabel><text>Custom</text></navLabel><content src="x.xml#f"/></navPoint>
                <navPoint><navLabel><text>Picture</text></navLabel><content src="page.svg"/></navPoint>
                </navMap></ncx>
                """),
            ]
        ))
        XCTAssertEqual(package.chapters.map(\.path), ["OEBPS/a.xhtml", "OEBPS/z.xhtml", "OEBPS/page.svg"])
        XCTAssertEqual(package.chapters.map(\.manifestID), ["a", "z", "svg"])
        XCTAssertEqual(package.chapters.map(\.mediaType), ["application/xhtml+xml", "application/xhtml+xml", "image/svg+xml"])
        XCTAssertEqual(package.tocSource, .ncx)
        XCTAssertEqual(package.toc.map(\.chapterIndex), [1, 2])
        XCTAssertEqual(package.toc.map(\.fragment), ["f", nil])
        XCTAssertEqual(package.chapters.map(\.title), [nil, "Custom", "Picture"])
        XCTAssertEqual(package.chapterIndex(forPath: "OEBPS/x.xml"), 1)
        XCTAssertEqual(try package.chapterText(at: 2), "SVG words")
        XCTAssertEqual(try package.resource(atPath: "OEBPS/page.svg").mimeType, "image/svg+xml")
    }

    func testDistinctSpineItemsSharingAFallbackStaySeparateChapters() throws {
        let package = try openEPUB(book(
            manifest: """
            <item id='x' href='x.xml' media-type='application/x-custom' fallback='z'/>
            <item id='y' href='y.xml' media-type='application/x-custom' fallback='z'/>
            <item id='z' href='z.xhtml' media-type='application/xhtml+xml'/>
            <item id='ncx' href='toc.ncx' media-type='application/x-dtbncx+xml'/>
            """,
            spine: "<itemref idref='x'/><itemref idref='y'/><itemref idref='x'/>",
            extra: [
                .init("OEBPS/x.xml", "<custom/>"), .init("OEBPS/y.xml", "<custom/>"), .init("OEBPS/z.xhtml", "<p>Z</p>"),
                .init("OEBPS/toc.ncx", """
                <ncx><navMap>
                <navPoint><navLabel><text>X</text></navLabel><content src="x.xml"/></navPoint>
                <navPoint><navLabel><text>Y</text></navLabel><content src="y.xml#f"/></navPoint>
                </navMap></ncx>
                """),
            ]
        ))
        XCTAssertEqual(package.chapters.map(\.path), ["OEBPS/a.xhtml", "OEBPS/z.xhtml", "OEBPS/z.xhtml"])
        XCTAssertEqual(package.toc.map(\.chapterIndex), [1, 2])
        XCTAssertEqual(package.toc.map(\.fragment), [nil, "f"])
        XCTAssertEqual(package.chapters.map(\.title), [nil, "X", "Y"])
        XCTAssertEqual(package.chapterIndex(forPath: "OEBPS/x.xml"), 1)
        XCTAssertEqual(package.chapterIndex(forPath: "OEBPS/y.xml"), 2)
        XCTAssertEqual(package.chapterIndex(forPath: "OEBPS/z.xhtml"), 1)
    }

    // MARK: M6 nav labels

    func testNavLabelWithoutTextUsesTheLabelsOwnTitle() throws {
        let long = String(repeating: "t", count: 3_000)
        let package = try openEPUB(replacing(EPUBFixture.epub3Book(), "OEBPS/nav.xhtml", with: nav("""
        <li><a href="text/ch1.xhtml" title="Own title"><img src="../images/fig1.png"/></a></li>
        <li><span title="Section"><img src="a.png"/></span></li>
        <li><a href="text/ch1.xhtml" title="\(long)"> </a></li>
        """)))
        XCTAssertEqual(package.tocSource, .navigationDocument)
        XCTAssertEqual(package.toc.count, 3)
        XCTAssertEqual(Array(package.toc.map(\.title).prefix(2)), ["Own title", "Section"])
        XCTAssertEqual(package.toc.map(\.chapterIndex), [0, nil, 0])
        XCTAssertEqual(package.toc.last?.title.utf8.count, EPUBParser.maxTOCLabelBytes)
    }

    func testNavLabelsUseImageAlternativesAndTitles() throws {
        let package = try openEPUB(replacing(EPUBFixture.epub3Book(), "OEBPS/nav.xhtml", with: nav("""
        <li><a href="text/ch1.xhtml"><img src="../images/fig1.png" alt="Picture chapter"/></a></li>
        <li><a href="text/chapter%20two.xhtml"><span title="Titled"></span></a></li>
        <li><a href="text/ch1.xhtml#x">Part <img src="a.png" alt="One"/></a></li>
        <li><a href="text/ch1.xhtml"><img src="a.png" title="Image title"/></a></li>
        """)))
        XCTAssertEqual(package.tocSource, .navigationDocument)
        XCTAssertEqual(package.toc.map(\.title), ["Picture chapter", "Titled", "Part One", "Image title"])
        XCTAssertEqual(package.toc.map(\.chapterIndex), [0, 1, 0, 0])
    }

    // MARK: L1 cover href

    func testCoverMetaHrefMatchesTheWholeNormalizedPath() throws {
        func opf(_ content: String, items: String) -> String {
            """
            <package><metadata><meta name="cover" content="\(content)"/></metadata>
            <manifest>\(chapterItem)\(items)</manifest><spine><itemref idref='a'/></spine></package>
            """
        }
        let images: [EPUBFixture.File] = [
            .init("OEBPS/images/cart.jpg", data: EPUBFixture.jpegBytes),
            .init("OEBPS/images/art.jpg", data: EPUBFixture.jpegBytes),
            .init("OEBPS/images/cover-art.png", data: EPUBFixture.pngBytes),
        ]
        let cart = "<item id='cart' href='images/cart.jpg' media-type='image/jpeg'/>"
        let art = "<item id='art' href='images/art.jpg' media-type='image/jpeg'/>"
        XCTAssertNil(try openEPUB(book(opf: opf("art.jpg", items: cart), extra: images)).coverPath)
        XCTAssertEqual(try openEPUB(book(opf: opf("images/art.jpg", items: cart + art), extra: images)).coverPath,
                       "OEBPS/images/art.jpg")
        // A non-image cover declaration does not hide an image found later.
        let named = "<item id='c' href='images/cover-art.png' media-type='image/png'/>"
        XCTAssertEqual(try openEPUB(book(opf: opf("a", items: named), extra: images)).coverPath,
                       "OEBPS/images/cover-art.png")
    }

    // MARK: L2 raw text

    func testPrefixedRawTextElementsEndAtTheirQualifiedCloseTag() throws {
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: "<x:style>p { }</x:style><p>after</p>"), ["after"])
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: "<h:SCRIPT>if (a<b) {}</h:script><p>shown</p>"),
                       ["shown"])
    }

    // MARK: L3 duplicate keys

    func testCaseFoldedDuplicatePathsInCustomArchivesAreRejected() throws {
        let files = book() + [.init("OEBPS/Text.xhtml", "<p>1</p>"), .init("OEBPS/text.xhtml", "<p>2</p>")]
        let records = files.map { InMemoryArchive.Record(entry: ArchiveEntry(path: $0.name, kind: .file), bytes: $0.data) }
        assertEPUBError(try EPUBParser.parse(archive: InMemoryArchive(entries: records, limits: .epubBook)),
                        .archive(.duplicatePath("OEBPS/text.xhtml")))
    }

    // MARK: L4 search cancellation

    private func assertSearchCancelled(
        chapterTitle: @escaping @Sendable (Int) -> String, chapterText: @escaping @Sendable (Int) -> String,
        maxResults: Int = EPUBSearchEngine.defaultMaxResults, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let task = Task {
            try EPUBSearchEngine.search("a", chapterCount: 1, chapterTitle: chapterTitle,
                                        chapterText: chapterText, maxResults: maxResults)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled search returned results", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    func testSearchChecksCancellationAfterLoadDuringMatchingAndBeforeReturning() async {
        let cancel: @Sendable () -> Void = { withUnsafeCurrentTask { $0?.cancel() } }
        // After loading a chapter with no match.
        await assertSearchCancelled(chapterTitle: { _ in "t" }, chapterText: { _ in cancel(); return "zzz" })
        // During matching: cancelled while the first match is recorded.
        await assertSearchCancelled(chapterTitle: { _ in cancel(); return "t" }, chapterText: { _ in "a a a" })
        // Before the early max-results return.
        await assertSearchCancelled(chapterTitle: { _ in cancel(); return "t" }, chapterText: { _ in "a" }, maxResults: 1)
    }
}
