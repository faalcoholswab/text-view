import ArchiveKit
import Foundation
import XCTest

final class EPUBImageCatalogTests: XCTestCase {
    private static let svgMarkup = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><circle cx="50" cy="50" r="40"/></svg>
    """

    func testExtractsBookImagesInReadingOrderWithOccurrences() throws {
        let dataURI = "data:image/png;base64," + EPUBFixture.pngBytes.base64EncodedString()
        let dataHash = EPUBImageCatalog.fingerprint(of: dataURI)
        let files: [EPUBFixture.File] = [
            EPUBFixture.container(),
            EPUBFixture.File("OEBPS/content.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="id">img-book</dc:identifier>
                <dc:title>Image Book</dc:title>
              </metadata>
              <manifest>
                <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="text/ch2.svg" media-type="image/svg+xml"/>
                <item id="c3" href="text/ch3.xhtml" media-type="application/xhtml+xml"/>
                <item id="i1" href="images/one.png" media-type="image/png"/>
                <item id="i2" href="images/two.jpg" media-type="image/jpeg"/>
                <item id="note" href="images/readme.txt" media-type="text/plain"/>
              </manifest>
              <spine>
                <itemref idref="c1"/>
                <itemref idref="c2"/>
                <itemref idref="c3"/>
              </spine>
            </package>
            """),
            EPUBFixture.File("OEBPS/text/ch1.xhtml", EPUBFixture.xhtml("""
            <p><img src="../images/one.png" alt="first"/></p>
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
              <rect width="100" height="100"/>
              <image width="100" height="100" xlink:href="../images/two.jpg"/>
            </svg>
            <p><img src="../images/one.png" alt="repeat"/></p>
            <script>const x = '<img src="../images/two.jpg"/>';</script>
            <template><img src="../images/two.jpg"/></template>
            <noscript><img src="../images/two.jpg"/></noscript>
            <p><img src="https://example.com/remote.png"/><img src="../images/readme.txt"/></p>
            """)),
            EPUBFixture.File("OEBPS/text/ch2.svg", Self.svgMarkup),
            EPUBFixture.File("OEBPS/text/ch3.xhtml", EPUBFixture.xhtml("""
            <p><img src="\(dataURI)"/></p>
            <p><img src="../images/two.jpg"/></p>
            """)),
            EPUBFixture.File("OEBPS/images/one.png", data: EPUBFixture.pngBytes),
            EPUBFixture.File("OEBPS/images/two.jpg", data: EPUBFixture.jpegBytes),
            EPUBFixture.File("OEBPS/images/readme.txt", "not an image"),
        ]

        let archive = try EPUBFixture.zip(files)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).epub")
        try archive.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let package = try EPUBParser.open(fileURL: url)
        let entries = try EPUBImageCatalog.entries(in: package)

        XCTAssertEqual(entries, [
            EPUBImageEntry(chapterIndex: 0, occurrenceInChapter: 0, kind: .resource(path: "OEBPS/images/one.png")),
            EPUBImageEntry(chapterIndex: 0, occurrenceInChapter: 0, kind: .resource(path: "OEBPS/images/two.jpg")),
            EPUBImageEntry(chapterIndex: 0, occurrenceInChapter: 1, kind: .resource(path: "OEBPS/images/one.png")),
            EPUBImageEntry(chapterIndex: 1, occurrenceInChapter: 0, kind: .svgChapter),
            EPUBImageEntry(chapterIndex: 2, occurrenceInChapter: 0, kind: .dataURL(index: 0, fingerprint: dataHash)),
            EPUBImageEntry(chapterIndex: 2, occurrenceInChapter: 0, kind: .resource(path: "OEBPS/images/two.jpg")),
        ])

        XCTAssertEqual(
            EPUBImageCatalog.initialIndex(
                in: entries, chapterIndex: 0, kind: .resource(path: "OEBPS/images/one.png"), occurrenceInChapter: 1
            ),
            2
        )
        XCTAssertEqual(
            EPUBImageCatalog.initialIndex(
                in: entries, chapterIndex: 2, kind: .dataURL(index: 0, fingerprint: dataHash), occurrenceInChapter: 0
            ),
            4
        )
        XCTAssertEqual(
            EPUBImageCatalog.initialIndex(
                in: entries, chapterIndex: 2, kind: .resource(path: "OEBPS/images/two.jpg"), occurrenceInChapter: 0
            ),
            5
        )
        XCTAssertEqual(
            EPUBImageCatalog.initialIndex(
                in: entries, chapterIndex: 1, kind: .svgChapter, occurrenceInChapter: 0
            ),
            3
        )
        XCTAssertEqual(
            EPUBImageCatalog.initialIndex(
                in: entries, chapterIndex: 0, kind: .resource(path: "OEBPS/images/one.png"), occurrenceInChapter: 99
            ),
            0
        )

        let ch3 = try package.chapterData(at: 2)
        XCTAssertEqual(try EPUBImageCatalog.dataURL(at: 0, inMarkup: ch3), dataURI)
        XCTAssertNil(try EPUBImageCatalog.dataURL(at: 1, inMarkup: ch3))
    }

    func testExtractsAndResolvesDataImagesFromStandaloneHTMLMarkup() throws {
        let first = "data:image/jpeg;base64," + EPUBFixture.jpegBytes.base64EncodedString()
        let second = "data:image/png;base64," + EPUBFixture.pngBytes.base64EncodedString()
        let firstHash = EPUBImageCatalog.fingerprint(of: first)
        let secondHash = EPUBImageCatalog.fingerprint(of: second)
        let html = Data("""
        <html><head><img src="\(first)"/></head><body>
          <img src="\(first)"/>
          <img src="data:text/plain;base64,SGVsbG8="/>
          <img src="\(second)"/>
          <img src="\(first)"/>
        </body></html>
        """.utf8)

        let entries = try EPUBImageCatalog.entries(fromHTMLMarkup: html)
        XCTAssertEqual(entries, [
            EPUBImageEntry(chapterIndex: 0, occurrenceInChapter: 0, kind: .dataURL(index: 0, fingerprint: firstHash)),
            EPUBImageEntry(chapterIndex: 0, occurrenceInChapter: 0, kind: .dataURL(index: 1, fingerprint: secondHash)),
            EPUBImageEntry(chapterIndex: 0, occurrenceInChapter: 1, kind: .dataURL(index: 2, fingerprint: firstHash)),
        ])
        XCTAssertEqual(try EPUBImageCatalog.dataURL(at: 0, inMarkup: html), first)
        XCTAssertEqual(try EPUBImageCatalog.dataURL(at: 1, inMarkup: html), second)
        XCTAssertEqual(try EPUBImageCatalog.dataURL(at: 2, inMarkup: html), first)
        XCTAssertEqual(
            EPUBImageCatalog.initialIndex(
                in: entries, chapterIndex: 0, kind: .dataURL(index: 0, fingerprint: firstHash), occurrenceInChapter: 1
            ),
            2
        )
    }
}
