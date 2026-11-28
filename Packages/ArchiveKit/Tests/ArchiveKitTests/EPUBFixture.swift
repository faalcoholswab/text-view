import ArchiveKit
import Foundation
import XCTest

/// EPUB archives assembled in code. `mimetype` is stored; other files are
/// deflated unless marked stored, so both ZIP methods are exercised.
enum EPUBFixture {
    struct File {
        var name: String
        var data: Data
        var stored = false
        var declaredCRC: UInt32?

        init(_ name: String, _ text: String, stored: Bool = false) {
            self.name = name
            data = Data(text.utf8)
            self.stored = stored
        }

        init(_ name: String, data: Data, stored: Bool = false) {
            self.name = name
            self.data = data
            self.stored = stored
        }
    }

    static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: 0x42, count: 56))
    static let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0x11, count: 60) + [0xFF, 0xD9])

    static func container(_ fullPath: String = "OEBPS/content.opf") -> File {
        File("META-INF/container.xml", """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="\(fullPath)" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """)
    }

    static func xhtml(_ body: String, title: String = "t") -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>\(title)</title><link rel="stylesheet" href="../style.css"/></head>
        <body>\(body)</body>
        </html>
        """
    }

    static func zip(_ files: [File]) throws -> Data {
        var entries = [ZipFixture.Entry("mimetype", Data("application/epub+zip".utf8))]
        for file in files {
            var entry = ZipFixture.Entry(file.name, file.data, method: file.stored ? 0 : 8)
            entry.flags = 0x0800
            entry.declaredCRC = file.declaredCRC
            entries.append(entry)
        }
        return try ZipFixture.make(entries)
    }

    // MARK: Books

    static func epub2Book() -> [File] {
        [
            container(),
            File("OEBPS/content.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <opf:package xmlns:opf="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="BookId">
              <opf:metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier opf:scheme="ISBN">978-89-0000-000-0</dc:identifier>
                <dc:identifier id="BookId">urn:uuid:1234</dc:identifier>
                <dc:title>  어린   왕자 </dc:title>
                <dc:creator opf:role="aut">앙투안 드 생텍쥐페리</dc:creator>
                <dc:creator opf:role="trl">김 번역</dc:creator>
                <dc:language>ko</dc:language>
                <opf:meta name="cover" content="cover-img"/>
              </opf:metadata>
              <opf:manifest>
                <opf:item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                <opf:item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                <opf:item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                <opf:item id="notes" href="notes.xhtml" media-type="application/xhtml+xml"/>
                <opf:item id="cover-img" href="images/cover.jpg" media-type="image/jpeg"/>
                <opf:item id="css" href="style.css" media-type="text/css"/>
              </opf:manifest>
              <opf:spine toc="ncx">
                <opf:itemref idref="c1"/>
                <opf:itemref idref="c2"/>
                <opf:itemref idref="notes" linear="no"/>
              </opf:spine>
            </opf:package>
            """),
            File("OEBPS/toc.ncx", """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE ncx PUBLIC "-//NISO//DTD ncx 2005-1//EN" "http://www.daisy.org/z3986/2005/ncx-2005-1.dtd">
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
              <docTitle><text>어린 왕자</text></docTitle>
              <navMap>
                <navPoint id="n1" playOrder="1">
                  <navLabel><text>1장 시작</text></navLabel>
                  <content src="ch1.xhtml"/>
                  <navPoint id="n1-1" playOrder="2">
                    <navLabel><text>1.1 소절</text></navLabel>
                    <content src="ch1.xhtml#sec1"/>
                    <navPoint id="n1-1-1" playOrder="3">
                      <navLabel><text>깊은 절</text></navLabel>
                      <content src="ch2.xhtml#deep"/>
                    </navPoint>
                  </navPoint>
                </navPoint>
                <navPoint id="n2" playOrder="4">
                  <navLabel><text>2장</text></navLabel>
                  <content src="ch2.xhtml"/>
                </navPoint>
                <navPoint id="n3" playOrder="5">
                  <navLabel><text>외부 링크</text></navLabel>
                  <content src="http://example.com/"/>
                </navPoint>
              </navMap>
            </ncx>
            """),
            File("OEBPS/ch1.xhtml", "\u{FEFF}" + xhtml("""
            <h1>첫 번째 장</h1>
            <p>옛날 옛적에 어린 왕자가 살았습니다.</p>
            <p id="sec1">그는 작은 별에서 왔습니다.</p>
            """)),
            File("OEBPS/ch2.xhtml", xhtml("<p id=\"deep\">두 번째 장의 이야기.</p>"), stored: true),
            File("OEBPS/notes.xhtml", xhtml("<p>주석</p>")),
            File("OEBPS/images/cover.jpg", data: jpegBytes, stored: true),
            File("OEBPS/style.css", "p { margin: 0 }"),
        ]
    }

    static func epub3Book() -> [File] {
        [
            container(),
            File("OEBPS/content.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid" xml:lang="en">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:isbn:9780000000000</dc:identifier>
                <dc:title>The Book &amp; Its &#x201C;Title&#x201D;</dc:title>
                <dc:creator id="a1">Jane Doe</dc:creator>
                <dc:language>en</dc:language>
                <meta property="dcterms:modified">2024-01-01T00:00:00Z</meta>
              </metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="ch2" href="text/chapter%20two.xhtml" media-type="application/xhtml+xml"/>
                <item id="fig1" href="images/fig1.png" media-type="image/png"/>
                <item id="fig2" href="images/%ED%95%9C%EA%B8%80.png" media-type="image/png"/>
                <item id="cover" href="images/cover.png" media-type="image/png" properties="cover-image"/>
              </manifest>
              <spine toc="ncx">
                <itemref idref="ch1"/>
                <itemref idref="ch2"/>
              </spine>
            </package>
            """),
            File("OEBPS/nav.xhtml", """
            <?xml version="1.0" encoding="utf-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <head><title>Nav</title></head>
            <body>
              <nav epub:type="landmarks"><ol><li><a href="text/ch1.xhtml">Landmark</a></li></ol></nav>
              <nav epub:type="toc" id="toc">
                <h1>Contents</h1>
                <ol>
                  <li><a href="text/ch1.xhtml">Chapter One</a>
                    <ol>
                      <li><a href="text/ch1.xhtml#s%C3%A9c">Section é</a>
                        <ol><li><span>Heading only</span></li></ol>
                      </li>
                    </ol>
                  </li>
                  <li><a href="text/chapter%20two.xhtml">Chapter <em>Two</em></a></li>
                </ol>
              </nav>
            </body>
            </html>
            """),
            File("OEBPS/toc.ncx", """
            <ncx><navMap><navPoint><navLabel><text>NCX only</text></navLabel><content src="text/ch1.xhtml"/></navPoint></navMap></ncx>
            """),
            File("OEBPS/text/ch1.xhtml", xhtml("""
            <h1>Chapter One</h1>
            <p>See <img src="../images/fig1.png" alt="fig"/> and <img src="../images/%ED%95%9C%EA%B8%80.png"/>.</p>
            <p id="séc">Section text.</p>
            """)),
            File("OEBPS/text/chapter two.xhtml", xhtml("<p>Second chapter.</p>")),
            File("OEBPS/images/fig1.png", data: pngBytes, stored: true),
            File("OEBPS/images/한글.png", data: pngBytes),
            File("OEBPS/images/cover.png", data: pngBytes),
        ]
    }

    /// A minimal EPUB 2 package with the given manifest and spine bodies.
    static func minimalBook(manifest: String, spine: String, extra: [File] = []) -> [File] {
        [
            container(),
            File("OEBPS/content.opf", """
            <package version="2.0"><metadata/><manifest>\(manifest)</manifest><spine>\(spine)</spine></package>
            """),
        ] + extra
    }
}

extension XCTestCase {
    func epubURL(_ files: [EPUBFixture.File]) throws -> URL {
        try epubURL(data: EPUBFixture.zip(files))
    }

    func epubURL(data: Data) throws -> URL {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("book.epub")
        try data.write(to: url)
        return url
    }

    func openEPUB(_ files: [EPUBFixture.File], limits: EPUBLimits = .standard) throws -> EPUBPackage {
        try EPUBParser.open(fileURL: epubURL(files), limits: limits)
    }

    func assertEPUBError<T>(
        _ expression: @autoclosure () throws -> T, _ expected: EPUBError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? EPUBError, expected, "\($0)", file: file, line: line)
        }
    }
}
