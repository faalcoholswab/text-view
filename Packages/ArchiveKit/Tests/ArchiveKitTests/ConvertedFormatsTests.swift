@testable import ArchiveKit
import Foundation
import XCTest

final class ConvertedFormatsTests: XCTestCase {

    func testPalmDOCLiteralsBackReferencesAndSpacePairs() throws {
        // "abc", copy distance 3 length 3, " A", two literal bytes, then an overlapping run.
        let input: [UInt8] = [0x61, 0x62, 0x63, 0x80, 0x18, 0xC1, 0x02, 0x81, 0x01, 0x7A, 0x80, 0x0A]
        let output = try PalmDOCLZ77.decompress(input)
        XCTAssertEqual(output, Array("abcabc A".utf8) + [0x81, 0x01] + Array("zzzzzz".utf8))
    }

    func testPalmDOCRejectsReferencesBeforeTheStartAndBoundsOutput() throws {
        XCTAssertThrowsError(try PalmDOCLZ77.decompress([0x61, 0x80, 0x18]))
        XCTAssertThrowsError(try PalmDOCLZ77.decompress([0x05, 0x61]))
        XCTAssertEqual(try PalmDOCLZ77.decompress([0x61, 0x80, 0x0F, 0x80, 0x0F, 0x80, 0x0F], limit: 7).count, 7)
    }

    func testPalmDOCRejectsBackReferenceIntoPreviousRecord() {
        let header = MOBIFixture.palmDOCHeader(compression: 2, textLength: 6, recordCount: 2)
        let input = MOBIFixture.palmDatabase(type: "TEXtREAd", name: "fixture", records: [
            header, Data("abc".utf8), Data([0x80, 0x18]),
        ])
        XCTAssertThrowsError(try MOBIParser.convert(data: input)) {
            XCTAssertEqual($0 as? ConvertedBookError, .damaged("PalmDOC 레코드 2"))
        }
    }

    func testMOBISearchReadsTextWithoutFetchingTheCoverRecord() async throws {
        struct TextBytes: RandomAccessByteSource {
            enum Failure: Error { case imageRead }
            let bytes: Data
            var byteCount: UInt64 { UInt64(bytes.count) }
            func read(at offset: UInt64, count: Int) throws -> Data {
                let start = Int(offset)
                let end = start + count
                guard end <= bytes.count - ConvertedFormatsTestsPNG.png.count else { throw Failure.imageRead }
                return bytes.subdata(in: start..<end)
            }
        }
        let source = try await MOBIParser.chapterSource(source: TextBytes(bytes: MOBIFixture.make()), checkpoint: {})
        let hits = try await EPUBSearchEngine.search("target text", in: source, maxResults: 1, beforeChapter: { _ in })
        XCTAssertEqual(hits.map(\.chapterIndex), [1])
        XCTAssertEqual(hits.map(\.chapterTitle), ["Chapter Two"])
        XCTAssertTrue(hits.first?.snippet.hasSuffix("Target text") == true)
    }

    func testMOBIConvertsChaptersLinksImagesAndMetadata() throws {
        let book = try MOBIParser.convert(data: MOBIFixture.make())
        XCTAssertEqual(book.title, "Fixture Title")
        XCTAssertEqual(book.authors, ["Jane Author"])
        XCTAssertEqual(book.language, "en")
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", "Chapter Two"])
        XCTAssertEqual(book.toc.map(\.chapterIndex), [0, 1])
        XCTAssertTrue(book.chapters[0].body.contains("href=\"ch0002.xhtml#filepos"), book.chapters[0].body)
        XCTAssertTrue(book.chapters[1].body.contains("<a id=\"filepos"), book.chapters[1].body)
        XCTAssertEqual(book.resources.map(\.mediaType), ["image/png"])
        XCTAssertEqual(book.coverPath, book.resources.first?.path)
        XCTAssertTrue(book.chapters[1].body.contains("<img src=\"../\(book.resources[0].path)\""))
        XCTAssertFalse(book.chapters.contains { $0.body.contains("script") || $0.body.contains("alert") })
        XCTAssertFalse(book.chapters.contains { $0.body.contains("&quot;") })
        for chapter in book.chapters { try assertWellFormed(chapter.body) }
    }

    func testKF8ReadsFlowZeroFilesInStoredOrderWithEmbeddedImages() throws {
        let book = try MOBIParser.convert(data: MOBIFixture.make(kf8: true))
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", "Chapter Two"])
        XCTAssertTrue(book.chapters[0].body.contains("<p>Hello pos</p>"), book.chapters[0].body)
        XCTAssertTrue(book.chapters[1].body.contains("<img src=\"../\(book.resources[0].path)\""), book.chapters[1].body)
        XCTAssertFalse(book.chapters.contains { $0.body.contains("kindle:") || $0.body.contains("color: red") })
        for chapter in book.chapters { try assertWellFormed(chapter.body) }
    }

    func testIndexedKF8IsRejectedBeforeShowingUnreconstructedText() {
        XCTAssertThrowsError(try MOBIParser.convert(data: MOBIFixture.make(kf8: true, indexed: true))) {
            XCTAssertEqual($0 as? ConvertedBookError, .unsupported("AZW3/KF8 색인형 본문(SKEL/FRAG)"))
        }
    }

    func testMOBIOutOfRangeImageRecordsAreIgnoredWithoutOverflow() throws {
        for firstImage in [UInt32(3), .max, .max - 1] {
            let book = try MOBIParser.convert(data: MOBIFixture.make(
                firstImage: firstImage, imageReference: String(Int.max), includeCover: false
            ))
            XCTAssertEqual(book.chapters.count, 2)
            XCTAssertTrue(book.resources.isEmpty)
        }
    }

    func testMOBIRejectsDRMBeforeReadingText() {
        XCTAssertThrowsError(try MOBIParser.convert(data: MOBIFixture.make(encryption: 2))) {
            XCTAssertEqual($0 as? ConvertedBookError, .drmProtected)
        }
        XCTAssertThrowsError(try MOBIParser.convert(data: MOBIFixture.make(encryption: 1))) {
            XCTAssertEqual($0 as? ConvertedBookError, .drmProtected)
        }
    }

    func testMOBIRejectsHuffmanCompressionAndUnknownContainers() {
        XCTAssertThrowsError(try MOBIParser.convert(data: MOBIFixture.make(compression: 17480))) {
            XCTAssertEqual($0 as? ConvertedBookError, .unsupported("HUFF/CDIC 압축"))
        }
        var other = MOBIFixture.make()
        other.replaceSubrange(60..<68, with: Data("PNRdPPrs".utf8))
        XCTAssertThrowsError(try MOBIParser.convert(data: other)) {
            XCTAssertEqual($0 as? ConvertedBookError, .unsupported("eReader PDB"))
        }
        XCTAssertThrowsError(try MOBIParser.convert(data: Data("not a palm database".utf8))) {
            XCTAssertEqual($0 as? ConvertedBookError, .notRecognized)
        }
    }

    func testMOBIRecordOffsetsOutsideTheFileAreDamaged() {
        var data = MOBIFixture.make()
        data.replaceSubrange(78..<82, with: Data([0x7F, 0xFF, 0xFF, 0xFF]))
        XCTAssertThrowsError(try MOBIParser.convert(data: data)) {
            guard case .damaged = $0 as? ConvertedBookError else { return XCTFail("\($0)") }
        }
    }

    func testPalmDOCTextBecomesParagraphs() throws {
        let text = Array("First line\nSecond & <line>\n\nThird".utf8)
        let data = MOBIFixture.palmDatabase(type: "TEXtREAd", name: "Plain Doc", records: [
            MOBIFixture.palmDOCHeader(compression: 1, textLength: text.count, recordCount: 1), Data(text),
        ])
        let book = try MOBIParser.convert(data: data)
        XCTAssertEqual(book.title, "Plain Doc")
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].body, "<p>First line</p>\n<p>Second &amp; &lt;line&gt;</p>\n<p>Third</p>\n")
    }

    func testFB2ConvertsSectionsNotesImagesAndWindows1251() throws {
        let book = try FB2Parser.convert(data: FB2Fixture.windows1251())
        XCTAssertEqual(book.title, "Война и мир")
        XCTAssertEqual(book.authors, ["Лев Николаевич Толстой"])
        XCTAssertEqual(book.language, "ru")
        XCTAssertEqual(book.chapters.map(\.title), ["Часть первая", "Часть вторая", "Примечания"])
        XCTAssertEqual(book.toc.map(\.title), ["Часть первая", "Глава 1", "Часть вторая", "Примечания"])
        XCTAssertEqual(book.toc.map(\.depth), [0, 1, 0, 0])
        XCTAssertNotNil(book.toc[1].fragment)
        XCTAssertEqual(book.resources.count, 1)
        XCTAssertEqual(book.coverPath, book.resources[0].path)
        let first = book.chapters[0].body
        XCTAssertTrue(first.contains("<h1>Часть первая</h1>"), first)
        XCTAssertTrue(first.contains("<h2>Глава 1</h2>"), first)
        XCTAssertTrue(first.contains("<strong>жирный</strong>"), first)
        XCTAssertTrue(first.contains("<em>курсив</em>"), first)
        XCTAssertTrue(first.contains("href=\"ch0003.xhtml#n1\""), first)
        XCTAssertTrue(first.contains("&lt;script&gt;"), first)
        XCTAssertTrue(book.chapters[1].body.contains("<img src=\"../\(book.resources[0].path)\""))
        XCTAssertTrue(book.chapters[2].body.contains("id=\"n1\""))
        for chapter in book.chapters { try assertWellFormed(chapter.body) }
    }

    func testFB2LinksToFlattenedElementsKeepTheirTargets() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><book-title>Links</book-title></title-info></description>
        <body><section><title><p>One</p></title>
        <p><a l:href="#line">to line</a> <a l:href="#word">to word</a> <a l:href="#cell">to cell</a></p>
        <poem><title><p id="line">Poem</p></title><stanza><v>Verse <style id="word" name="x">word</style></v></stanza></poem>
        <table><tr><td id="cell">C</td></tr></table>
        </section></body></FictionBook>
        """
        let book = try FB2Parser.convert(data: Data(xml.utf8))
        let body = book.chapters[0].body
        for id in ["line", "word", "cell"] {
            XCTAssertTrue(body.contains("href=\"ch0001.xhtml#\(id)\""), body)
            XCTAssertTrue(body.contains("id=\"\(id)\""), body)
        }
        try assertWellFormed(body)
    }

    func testFB2WithoutFictionBookRootIsNotRecognized() {
        XCTAssertThrowsError(try FB2Parser.convert(data: Data("<html><body/></html>".utf8))) {
            XCTAssertEqual($0 as? ConvertedBookError, .notRecognized)
        }
    }

    func testFB2NodeBudgetIsEnforced() {
        var limits = ConvertedBookLimits.standard
        limits.maxNodes = 10
        XCTAssertThrowsError(try FB2Parser.convert(data: FB2Fixture.windows1251(), limits: limits)) {
            XCTAssertEqual($0 as? ConvertedBookError, .limitExceeded("문서 구성 요소 수"))
        }
    }

    func testDOCXConvertsHeadingsRunsListsTablesLinksAndImages() async throws {
        let url = try await DOCXFixture.write(in: directory())
        XCTAssertTrue(try DOCXParser.isDOCX(fileURL: url))
        let book = try DOCXParser.convert(fileURL: url)
        XCTAssertEqual(book.title, "Fixture Report")
        XCTAssertEqual(book.authors, ["Kim Writer"])
        XCTAssertEqual(book.language, "ko-KR")
        XCTAssertEqual(book.chapters.map(\.title), ["Introduction", "Results"])
        XCTAssertEqual(book.toc.map(\.title), ["Introduction", "Background", "Results"])
        XCTAssertEqual(book.toc.map(\.depth), [0, 1, 0])
        let intro = book.chapters[0].body
        XCTAssertTrue(intro.contains("<strong>bold</strong>"), intro)
        XCTAssertTrue(intro.contains("<em>italic</em>"), intro)
        XCTAssertTrue(intro.contains("<s>gone</s>"), intro)
        XCTAssertTrue(intro.contains("<sup>2</sup>"), intro)
        XCTAssertTrue(intro.contains("<ol><li>First step</li><li>Second step<ul><li>Nested bullet</li></ul></li></ol>"), intro)
        XCTAssertTrue(intro.contains("<a href=\"https://example.com/\">link</a>"), intro)
        XCTAssertTrue(intro.contains("<a href=\"ch0002.xhtml#results\">jump</a>"), intro)
        XCTAssertFalse(intro.contains("HYPERLINK"), "field codes stay hidden")
        let results = book.chapters[1].body
        XCTAssertTrue(results.contains("<table><tr><td colspan=\"2\"><p>Wide</p></td></tr><tr><td><p>A</p></td><td><p>B</p></td></tr></table>"), results)
        XCTAssertEqual(book.resources.map(\.mediaType), ["image/png"])
        XCTAssertTrue(results.contains("<img src=\"../\(book.resources[0].path)\" alt=\"Chart\"/>"), results)
        for chapter in book.chapters { try assertWellFormed(chapter.body) }
    }

    func testDOCXPreservesRubyBaseAndReadingRuns() async throws {
        let body = try await docxBody("""
        <w:p><w:r><w:t xml:space="preserve">Before </w:t><w:ruby>
          <w:rt><w:r><w:t>한자</w:t></w:r></w:rt>
          <w:rubyBase><w:r><w:t>漢字</w:t></w:r></w:rubyBase>
        </w:ruby><w:t xml:space="preserve"> after</w:t></w:r></w:p>
        <w:p><w:r><w:ruby>
          <w:rt><w:r><w:t>ふり</w:t></w:r><w:r><w:t>がな&amp;&lt;</w:t></w:r></w:rt>
          <w:rubyBase><w:r><w:rPr><w:b/></w:rPr><w:t>振り</w:t></w:r><w:r><w:t>仮名</w:t></w:r></w:rubyBase>
        </w:ruby></w:r></w:p>
        <w:p><w:r><w:ruby><w:rt/><w:rubyBase><w:r><w:t>語</w:t></w:r></w:rubyBase></w:ruby></w:r></w:p>
        """)
        XCTAssertTrue(body.contains("<p>Before <ruby>漢字<rt>한자</rt></ruby> after</p>"), body)
        XCTAssertTrue(body.contains("<ruby><strong>振り</strong>仮名<rt>ふりがな&amp;&lt;</rt></ruby>"), body)
        XCTAssertTrue(body.contains("<ruby>語<rt></rt></ruby>"), body)
        try assertWellFormed(body)
    }

    func testDOCXShowsMovedToRunsAndHidesMovedFromAndDeletedRuns() async throws {
        let body = try await docxBody("""
        <w:p>
          <w:moveFrom><w:r><w:t>Old place</w:t></w:r></w:moveFrom>
          <w:del><w:r><w:t>Removed</w:t></w:r></w:del>
          <w:moveTo><w:r><w:t>New place</w:t></w:r></w:moveTo>
        </w:p>
        <w:p><w:moveFrom><w:r><w:t>Old paragraph</w:t></w:r></w:moveFrom></w:p>
        """)
        XCTAssertEqual(body, "<p>New place</p>")
    }

    func testDOCXUnwrapsTableRowsCellsAndBlocks() async throws {
        let body = try await docxBody("""
        <w:tbl>
          <w:sdt><w:sdtContent><w:tr>
            <w:sdt><w:sdtContent>
              <w:tc><w:tcPr><w:gridSpan w:val="2"/></w:tcPr>
                <w:sdt><w:sdtContent><w:p><w:r><w:t>A</w:t></w:r></w:p></w:sdtContent></w:sdt>
              </w:tc>
              <w:tc><w:ins><w:p><w:r><w:t>B</w:t></w:r></w:p></w:ins></w:tc>
            </w:sdtContent></w:sdt>
            <w:customXml><w:tc><w:p><w:r><w:t>C</w:t></w:r></w:p></w:tc></w:customXml>
          </w:tr></w:sdtContent></w:sdt>
          <w:moveTo><w:tr><w:tc><w:customXml>
            <w:tbl><w:tr><w:tc><w:p><w:r><w:t>Nested</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
          </w:customXml></w:tc></w:tr></w:moveTo>
        </w:tbl>
        """)
        XCTAssertEqual(
            body,
            "<table><tr><td colspan=\"2\"><p>A</p></td><td><p>B</p></td><td><p>C</p></td></tr>"
                + "<tr><td><table><tr><td><p>Nested</p></td></tr></table></td></tr></table>"
        )
    }

    func testDOCXWrappedTablesRespectNestingLimit() async throws {
        let open = "<w:tbl><w:sdt><w:sdtContent><w:tr><w:tc>"
        let close = "</w:tc></w:tr></w:sdtContent></w:sdt></w:tbl>"
        let tables = String(repeating: open, count: 17)
            + "<w:p><w:r><w:t>Too deep</w:t></w:r></w:p>" + close
            + "<w:p><w:r><w:t>At limit</w:t></w:r></w:p>" + String(repeating: close, count: 16)
        let body = try await docxBody(tables)
        XCTAssertEqual(body.components(separatedBy: "<table>").count - 1, 16)
        XCTAssertTrue(body.contains("<p>At limit</p>"), body)
        XCTAssertFalse(body.contains("Too deep"), body)
    }

    func testDOCXImageRelationshipsStayInsideWordMedia() async throws {
        let url = try directory().appendingPathComponent("rels.docx")
        let writer = try ZipArchiveWriter(destinationURL: url)
        let ns = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" "
            + "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" "
            + "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\""
        let type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
        let relations: [(id: String, kind: String, target: String, mode: String?)] = [
            ("rUp", "image", "../docProps/thumb.png", nil),
            ("rEncoded", "image", "media/%2E%2E/%2E%2E/docProps/thumb.png", nil),
            ("rOutside", "image", "/docProps/thumb.png", nil),
            ("rExternal", "image", "media/ok.png", "External"),
            ("rWrongType", "hyperlink", "media/ok.png", nil),
            ("rOK", "image", "media/ok.png", nil),
        ]
        let paragraphs = relations.map { "<w:p><w:r><w:drawing><a:blip r:embed=\"\($0.id)\"/></w:drawing></w:r></w:p>" }
        let document = "<w:document \(ns)><w:body><w:p><w:r><w:t>Text</w:t></w:r></w:p>\(paragraphs.joined())</w:body></w:document>"
        let rels = relations.map { relation in
            let mode = relation.mode.map { " TargetMode=\"\($0)\"" } ?? ""
            return "<Relationship Id=\"\(relation.id)\" Type=\"\(type)\(relation.kind)\" Target=\"\(relation.target)\"\(mode)/>"
        }
        try await writer.addData(Data(document.utf8), path: "word/document.xml")
        try await writer.addData(Data("<Relationships>\(rels.joined())</Relationships>".utf8), path: "word/_rels/document.xml.rels")
        try await writer.addData(ConvertedFormatsTestsPNG.png, path: "docProps/thumb.png")
        try await writer.addData(ConvertedFormatsTestsPNG.png, path: "word/media/ok.png")
        try await writer.finalize()
        let book = try DOCXParser.convert(fileURL: url)
        XCTAssertEqual(book.resources.count, 1)
        let body = book.chapters.map(\.body).joined()
        XCTAssertEqual(body.components(separatedBy: "<img ").count - 1, 1, body)
    }

    func testDOCXWithoutMainDocumentIsNotRecognized() async throws {
        let url = try directory().appendingPathComponent("other.zip")
        let writer = try ZipArchiveWriter(destinationURL: url)
        try await writer.addData(Data("x".utf8), path: "readme.txt")
        try await writer.finalize()
        XCTAssertFalse(try DOCXParser.isDOCX(fileURL: url))
        XCTAssertThrowsError(try DOCXParser.convert(fileURL: url)) {
            XCTAssertEqual($0 as? ConvertedBookError, .notRecognized)
        }
    }

    func testConvertedBooksOpenAsEPUBWithTOCAndCover() async throws {
        let parent = try directory()
        for (name, book) in [
            ("fb2", try FB2Parser.convert(data: FB2Fixture.windows1251())),
            ("mobi", try MOBIParser.convert(data: MOBIFixture.make())),
            ("docx", try DOCXParser.convert(fileURL: await DOCXFixture.write(in: parent))),
        ] {
            let url = parent.appendingPathComponent("\(name).epub")
            try await ConvertedBookEPUBWriter.write(book, to: url)
            let package = try EPUBParser.open(fileURL: url)
            XCTAssertEqual(package.chapters.count, book.chapters.count, name)
            XCTAssertEqual(package.metadata.title, book.title, name)
            XCTAssertEqual(package.metadata.authors, book.authors, name)
            XCTAssertEqual(package.tocSource, .navigationDocument, name)
            XCTAssertEqual(package.toc.map(\.title), book.toc.map(\.title), name)
            XCTAssertEqual(package.toc.map(\.depth), book.toc.map(\.depth), name)
            XCTAssertEqual(package.toc.map(\.chapterIndex), book.toc.map(\.chapterIndex), name)
            XCTAssertEqual(package.coverPath, book.coverPath.map { "OEBPS/" + $0 }, name)
            for chapter in package.chapters {
                XCTAssertTrue(try EPUBMarkupCheck.isWellFormedXML(package.chapterData(at: chapter.index)), name)
            }
            if let cover = try package.coverImage() { XCTAssertEqual(cover.data, ConvertedFormatsTestsPNG.png) }
        }
    }

    func testHighlyCompressibleChapterOpensOnDiskAndInMemory() async throws {
        let html = "<p>" + String(repeating: "a", count: 300_000) + "</p>"
        let book = ConvertedBook(title: "Repetition", chapters: [.init(title: "Repetition", body: html)])
        let url = try directory().appendingPathComponent("repetition.epub")
        try await ConvertedBookEPUBWriter.write(book, to: url)
        let disk = try EPUBParser.open(fileURL: url)
        let memory = try ConvertedBookEPUBWriter.openInMemory(book)
        XCTAssertEqual(try disk.chapterData(at: 0), try memory.chapterData(at: 0))
        XCTAssertTrue(try disk.chapterData(at: 0).count > 300_000)
    }

    func testNavigationDocumentNestsClampedDepths() async throws {
        let book = ConvertedBook(
            title: "T", chapters: [ConvertedBook.Chapter(title: "A", body: "<p>a</p>"), ConvertedBook.Chapter(title: "B", body: "<p>b</p>")],
            toc: [
                ConvertedBook.TOCEntry(title: "A", depth: 0, chapterIndex: 0),
                ConvertedBook.TOCEntry(title: "A.1.1", depth: 2, chapterIndex: 0, fragment: "x y"),
                ConvertedBook.TOCEntry(title: "B", depth: 0, chapterIndex: 1),
            ]
        )
        let url = try directory().appendingPathComponent("nav.epub")
        try await ConvertedBookEPUBWriter.write(book, to: url)
        let package = try EPUBParser.open(fileURL: url)
        XCTAssertEqual(package.toc.map(\.depth), [0, 1, 0])
        XCTAssertEqual(package.toc[1].fragment, "x y")
    }

    private func docxBody(_ body: String) async throws -> String {
        let url = try directory().appendingPathComponent("document.docx")
        let writer = try ZipArchiveWriter(destinationURL: url)
        let namespace = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        let document = "<w:document xmlns:w=\"\(namespace)\"><w:body>\(body)</w:body></w:document>"
        try await writer.addData(Data(document.utf8), path: "word/document.xml")
        try await writer.finalize()
        let book = try DOCXParser.convert(fileURL: url)
        return try XCTUnwrap(book.chapters.first).body
    }

    private func assertWellFormed(_ body: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let document = "<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><body>\(body)</body></html>"
        XCTAssertTrue(try EPUBMarkupCheck.isWellFormedXML(Data(document.utf8)), body, file: file, line: line)
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

enum MOBIFixture {
    static func make(
        encryption: UInt16 = 0, compression: UInt16 = 2, kf8: Bool = false, indexed: Bool = false,
        firstImage: UInt32 = 3, imageReference: String = "00001", includeCover: Bool = true
    ) -> Data {
        let head = "<html><head><title>x</title><script>alert(1)</script></head><body><h1>Chapter One</h1>"
            + "<p>Hello <a filepos=0000000000>jump</a></p><mbp:pagebreak/>"
        let tail = "<h1>Chapter Two</h1><p>Target text</p><img recindex=\"\(imageReference)\"/></body></html>"
        let target = head.utf8.count
        let html: String
        let kf8Flow0 = "<html><head><link href=\"kindle:flow:0001?mime=text/css\"/></head><body aid=\"0\"></body></html>"
            + "<div aid=\"1\"><h1>Chapter One</h1><p>Hello <a href=\"kindle:pos:fid:0000:off:0000000000\">pos</a></p></div>"
            + "<html><head></head><body></body></html><div><h2>Chapter Two</h2><img src=\"kindle:embed:0001?mime=image/png\"/></div>"
        if kf8 {
            html = kf8Flow0 + "p { color: red }"
        } else {
            html = head.replacingOccurrences(of: "0000000000", with: String(format: "%010d", target)) + tail
        }
        let text = Array(html.utf8)
        let split = text.count / 2
        let records = [Array(text[..<split]), Array(text[split...])].map { Data($0 + [0x11, 0x22, 0x83]) }
        var exth = Data()
        func exthRecord(_ type: UInt32, _ value: Data) {
            exth.be32(type)
            exth.be32(UInt32(value.count + 8))
            exth.append(value)
        }
        exthRecord(100, Data("Jane Author".utf8))
        exthRecord(503, Data("Fixture Title".utf8))
        exthRecord(524, Data("en".utf8))
        var cover = Data()
        cover.be32(0)
        if includeCover { exthRecord(201, cover) }
        var record0 = palmDOCHeader(compression: compression, textLength: text.count, recordCount: 2, encryption: encryption)
        let headerLength: UInt32 = kf8 ? 0xF0 : 0xE8
        var mobi = Data("MOBI".utf8)
        mobi.be32(headerLength)
        mobi.be32(2)
        mobi.be32(65001) // UTF-8
        mobi.append(Data(count: Int(headerLength) - mobi.count))
        func put(_ value: UInt32, at offset: Int) {
            let bytes = [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
            mobi.replaceSubrange((offset - 16)..<(offset - 12), with: bytes)
        }
        put(kf8 ? 8 : 6, at: 36)
        put(firstImage, at: 0x6C)
        if kf8 {
            put(4, at: 0xC0)
            put(indexed ? 5 : UInt32.max, at: 0xF8)
            put(indexed ? 6 : UInt32.max, at: 0xFC)
        }
        put(0x40, at: 0x80) // EXTH present
        let name = Data("Full Name".utf8)
        put(UInt32(16 + Int(headerLength) + 12 + exth.count), at: 0x54)
        put(UInt32(name.count), at: 0x58)
        mobi.replaceSubrange((0xF2 - 16)..<(0xF4 - 16), with: [0x00, 0x02])
        record0.append(mobi)
        record0.append(Data("EXTH".utf8))
        record0.be32(UInt32(12 + exth.count))
        record0.be32(includeCover ? 4 : 3)
        record0.append(exth)
        record0.append(name)
        record0.append(Data(count: 4))
        var fdst = Data("FDST".utf8)
        fdst.be32(12)
        fdst.be32(2)
        for bound in [0, kf8Flow0.utf8.count, kf8Flow0.utf8.count, text.count] { fdst.be32(UInt32(bound)) }
        return palmDatabase(
            type: "BOOKMOBI", name: "fixture", records: [record0] + records + [ConvertedFormatsTestsPNG.png] + (kf8 ? [fdst] : [])
        )
    }

    static func palmDOCHeader(compression: UInt16, textLength: Int, recordCount: Int, encryption: UInt16 = 0) -> Data {
        var header = Data()
        header.be16(compression)
        header.be16(0)
        header.be32(UInt32(textLength))
        header.be16(UInt16(recordCount))
        header.be16(4096)
        header.be16(encryption)
        header.be16(0)
        return header
    }

    static func palmDatabase(type: String, name: String, records: [Data]) -> Data {
        var data = Data(name.utf8.prefix(31))
        data.append(Data(count: 32 - data.count))
        data.append(Data(count: 28))
        data.append(Data(type.utf8))
        data.append(Data(count: 8))
        data.be16(UInt16(records.count))
        var offset = 78 + records.count * 8 + 2
        for (index, record) in records.enumerated() {
            data.be32(UInt32(offset))
            data.be32(UInt32(index))
            offset += record.count
        }
        data.append(Data(count: 2))
        for record in records { data.append(record) }
        return data
    }
}

enum ConvertedFormatsTestsPNG {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
}

enum FB2Fixture {
    static func windows1251() -> Data {
        let xml = """
        <?xml version="1.0" encoding="windows-1251"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><genre>prose</genre>
        <author><first-name>Лев</first-name><middle-name>Николаевич</middle-name><last-name>Толстой</last-name></author>
        <book-title>Война и мир</book-title><lang>ru</lang>
        <coverpage><image l:href="#cover.png"/></coverpage></title-info></description>
        <body>
        <section><title><p>Часть первая</p></title>
        <epigraph><p>Эпиграф</p><text-author>Автор</text-author></epigraph>
        <section><title><p>Глава 1</p></title>
        <p>Текст <strong>жирный</strong> и <emphasis>курсив</emphasis><a l:href="#n1" type="note">[1]</a>.</p>
        <p>&lt;script&gt;alert(1)&lt;/script&gt;</p>
        <empty-line/>
        <poem><stanza><v>Строка</v></stanza></poem>
        </section></section>
        <section><title><p>Часть вторая</p></title><image l:href="#cover.png"/><p>Конец.</p></section>
        </body>
        <body name="notes"><title><p>Примечания</p></title>
        <section id="n1"><title><p>1</p></title><p>Сноска.</p></section></body>
        <binary id="cover.png" content-type="image/png">\(ConvertedFormatsTestsPNG.png.base64EncodedString())</binary>
        </FictionBook>
        """
        return Data(encode1251(xml))
    }

    private static func encode1251(_ text: String) -> [UInt8] {
        text.unicodeScalars.map { scalar in
            if scalar.value < 0x80 { return UInt8(scalar.value) }
            if (0x410...0x44F).contains(scalar.value) { return UInt8(scalar.value - 0x410 + 0xC0) }
            if scalar.value == 0x401 { return 0xA8 }
            if scalar.value == 0x451 { return 0xB8 }
            return 0x3F
        }
    }
}

enum DOCXFixture {
    static func write(in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).docx")
        let writer = try ZipArchiveWriter(destinationURL: url)
        let w = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" "
            + "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" "
            + "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" "
            + "xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\""
        let document = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document \(w)><w:body>
        <w:p><w:pPr><w:pStyle w:val="1"/></w:pPr><w:r><w:t>Introduction</w:t></w:r></w:p>
        <w:p><w:r><w:t xml:space="preserve">Plain </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>bold</w:t></w:r>
        <w:r><w:t xml:space="preserve"> and </w:t></w:r><w:r><w:rPr><w:i/><w:b w:val="0"/></w:rPr><w:t>italic</w:t></w:r>
        <w:r><w:rPr><w:strike/></w:rPr><w:t>gone</w:t></w:r><w:r><w:t>E=mc</w:t></w:r>
        <w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr><w:t>2</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="2"/></w:pPr><w:r><w:t>Background</w:t></w:r></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>First step</w:t></w:r></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>Second step</w:t></w:r></w:p>
        <w:p><w:pPr><w:numPr><w:ilvl w:val="1"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>Nested bullet</w:t></w:r></w:p>
        <w:p><w:hyperlink r:id="rId9"><w:r><w:t>link</w:t></w:r></w:hyperlink><w:r><w:t xml:space="preserve"> </w:t></w:r>
        <w:hyperlink w:anchor="results"><w:r><w:t>jump</w:t></w:r></w:hyperlink>
        <w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText>HYPERLINK "x"</w:instrText></w:r>
        <w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>!</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>
        <w:p/>
        <w:p><w:pPr><w:pStyle w:val="1"/></w:pPr><w:bookmarkStart w:id="0" w:name="results"/><w:r><w:t>Results</w:t></w:r><w:bookmarkEnd w:id="0"/></w:p>
        <w:tbl><w:tr><w:tc><w:tcPr><w:gridSpan w:val="2"/></w:tcPr><w:p><w:r><w:t>Wide</w:t></w:r></w:p></w:tc></w:tr>
        <w:tr><w:tc><w:p><w:r><w:t>A</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>B</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
        <w:p><w:r><w:drawing><wp:inline><wp:docPr id="1" name="Picture" descr="Chart"/><a:graphic><a:graphicData>
        <a:blip r:embed="rId5"/></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
        <w:sectPr/></w:body></w:document>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image1.png"/>
        <Relationship Id="rId9" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" Target="https://example.com/" TargetMode="External"/>
        </Relationships>
        """
        let styles = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:styles \(w)>
        <w:style w:type="paragraph" w:styleId="1"><w:name w:val="heading 1"/></w:style>
        <w:style w:type="paragraph" w:styleId="2"><w:name w:val="heading 2"/><w:basedOn w:val="1"/></w:style>
        </w:styles>
        """
        let numbering = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:numbering \(w)><w:abstractNum w:abstractNumId="7">
        <w:lvl w:ilvl="0"><w:numFmt w:val="decimal"/></w:lvl><w:lvl w:ilvl="1"><w:numFmt w:val="bullet"/></w:lvl>
        </w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="7"/></w:num></w:numbering>
        """
        let core = """
        <?xml version="1.0" encoding="UTF-8"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
        xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Fixture Report</dc:title><dc:creator>Kim Writer</dc:creator>
        <dc:language>ko-KR</dc:language></cp:coreProperties>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """
        try await writer.addData(Data("<Types/>".utf8), path: "[Content_Types].xml")
        try await writer.addData(Data(rootRels.utf8), path: "_rels/.rels")
        try await writer.addData(Data(document.utf8), path: "word/document.xml")
        try await writer.addData(Data(rels.utf8), path: "word/_rels/document.xml.rels")
        try await writer.addData(Data(styles.utf8), path: "word/styles.xml")
        try await writer.addData(Data(numbering.utf8), path: "word/numbering.xml")
        try await writer.addData(Data(core.utf8), path: "docProps/core.xml")
        try await writer.addData(ConvertedFormatsTestsPNG.png, path: "word/media/image1.png")
        try await writer.finalize()
        return url
    }
}

private extension Data {
    mutating func be16(_ value: UInt16) { append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)]) }
    mutating func be32(_ value: UInt32) {
        append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }
}
