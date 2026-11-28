import ArchiveKit
import XCTest

final class EPUBResourceTests: XCTestCase {
    private let chapter = "OEBPS/text/ch1.xhtml"

    func testRejectsEscapingAbsoluteSchemeAndControlPaths() throws {
        let book = try openEPUB(EPUBFixture.epub3Book())
        let unsafe = [
            "../../../etc/passwd", "../../../../x.png", "/etc/passwd", "//host/share/a.png",
            "http://example.com/a.png", "https:a.png", "file:///etc/passwd", "data:image/png;base64,AAAA",
            "javascript:alert(1)", "C:/Windows/a.png", "..\\images\\fig1.png", "../images/fig1.png\u{0}",
            "a%00b.png", "%2E%2E/%2E%2E/%2E%2E/x.png", "..%2F..%2F..%2Fx.png", "..%5Cimages%5Cfig1.png",
            "%2Fetc%2Fpasswd", "a%3Ab.png",
        ]
        for href in unsafe {
            assertEPUBError(try book.resolve(href, relativeTo: chapter), .unsafeResourcePath(href))
        }
        for path in ["../OEBPS/images/fig1.png", "/OEBPS/images/fig1.png", "OEBPS\\images\\fig1.png"] {
            assertEPUBError(try book.resource(atPath: path), .unsafeResourcePath(path))
        }
        for path in ["META-INF/container.xml", "meta-inf/container.xml", "mimetype"] {
            assertEPUBError(try book.resource(atPath: path), .unsafeResourcePath(path))
        }
        // META-INF resolves to a real entry, but its bytes are never served.
        XCTAssertEqual(try book.resolve("../../META-INF/container.xml", relativeTo: chapter), "META-INF/container.xml")
    }

    func testMissingResourcesAndDirectories() throws {
        let book = try openEPUB(EPUBFixture.epub3Book())
        assertEPUBError(try book.resolve("../images/nope.png", relativeTo: chapter), .resourceNotFound("OEBPS/images/nope.png"))
        assertEPUBError(try book.resolve("../images/", relativeTo: chapter), .resourceNotFound("OEBPS/images"))
        assertEPUBError(try book.resolve("../..", relativeTo: chapter), .resourceNotFound(""))
        assertEPUBError(try book.resolve("#top", relativeTo: ""), .resourceNotFound(""))
        assertEPUBError(try book.resource(atPath: "OEBPS/nope.css"), .resourceNotFound("OEBPS/nope.css"))
        assertEPUBError(try book.resource(atPath: ""), .unsafeResourcePath(""))
    }

    func testCaseMismatchedHrefFindsTheRealEntry() throws {
        let book = try openEPUB(EPUBFixture.epub3Book())
        XCTAssertEqual(try book.resolve("../Images/FIG1.png", relativeTo: chapter), "OEBPS/images/fig1.png")
    }

    func testByteCapsApplyToResourcesChaptersCoversAndMetadata() throws {
        let book = try openEPUB(EPUBFixture.epub3Book())
        let figure = "OEBPS/images/fig1.png"
        assertEPUBError(try book.resource(atPath: figure, maxBytes: 3), .resourceTooLarge(limit: 3))
        XCTAssertEqual(try book.resource(atPath: figure, maxBytes: UInt64(EPUBFixture.pngBytes.count)).data,
                       EPUBFixture.pngBytes)

        var limits = EPUBLimits.standard
        limits.maxResourceBytes = 10
        let small = try openEPUB(EPUBFixture.epub3Book(), limits: limits)
        assertEPUBError(try small.resource(atPath: figure), .resourceTooLarge(limit: 10))
        assertEPUBError(try small.resource(atPath: figure, maxBytes: 1_000), .resourceTooLarge(limit: 10))
        XCTAssertNoThrow(try small.resource(atPath: chapter))
        assertEPUBError(try small.coverImage(), .resourceTooLarge(limit: 10))

        limits = .standard
        limits.maxCoverBytes = 8
        assertEPUBError(try openEPUB(EPUBFixture.epub3Book(), limits: limits).coverImage(), .resourceTooLarge(limit: 8))

        limits = .standard
        limits.maxChapterBytes = 64
        let chapters = try openEPUB(EPUBFixture.epub3Book(), limits: limits)
        assertEPUBError(try chapters.chapterData(at: 0), .resourceTooLarge(limit: 64))
        assertEPUBError(try chapters.chapterText(at: 0), .resourceTooLarge(limit: 64))
        assertEPUBError(try chapters.resource(atPath: chapter), .resourceTooLarge(limit: 64))

        limits = .standard
        limits.maxMetadataDocumentBytes = 100
        assertEPUBError(try openEPUB(EPUBFixture.epub3Book(), limits: limits), .resourceTooLarge(limit: 100))
    }

    func testMediaTypes() {
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "a/b.XHTML"), "application/xhtml+xml")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.htm"), "text/html")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.css"), "text/css")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.jpg"), "image/jpeg")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.webp"), "image/webp")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.svg"), "image/svg+xml")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.otf"), "font/otf")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "noext"), "application/octet-stream")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.png", declared: "Image/JPG"), "image/jpeg")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.png", declared: "application/octet-stream"), "image/png")
        XCTAssertEqual(EPUBMediaType.mimeType(forPath: "b.html", declared: "text/html; charset=utf-8"), "text/html")
        XCTAssertTrue(EPUBMediaType.isImage("image/svg+xml"))
        XCTAssertTrue(EPUBMediaType.isImage("IMAGE/PNG"))
        XCTAssertFalse(EPUBMediaType.isImage("image/tiff"))
        XCTAssertTrue(EPUBMediaType.isHTML("application/xhtml+xml"))
        XCTAssertTrue(EPUBMediaType.isHTML("text/html;charset=utf-8"))
        XCTAssertFalse(EPUBMediaType.isHTML("text/css"))
    }
}
