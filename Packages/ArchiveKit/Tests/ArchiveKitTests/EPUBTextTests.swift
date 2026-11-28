@testable import ArchiveKit
import XCTest

final class EPUBTextTests: XCTestCase {
    func testDecodesPredefinedNumericAndHTMLNamedEntities() throws {
        let text = try EPUBTextExtractor.plainText(fromMarkup: """
        <p>&amp;&lt;&gt;&quot;&apos; &#65;&#x42;&#X43; &#xAC00;&#54620; a&nbsp;b &hellip;&mdash;&copy;&eacute;</p>
        <p>&unknown; &amp &#xZZ; &#0; &#x110000; AT&T</p>
        """)
        XCTAssertEqual(text, "&<>\"' ABC 가한 a b …—©é\n&unknown; &amp &#xZZ; \u{FFFD} \u{FFFD} AT&T")
    }

    func testDropsScriptStyleHeadAndHiddenContent() throws {
        let markup = """
        <html><head><title>Title</title><style>p { color: red } </p></style>
        <script>var s = "<p>not text</p>"; if (a < b) {}</script></head>
        <body><p>Visible<script type="text/javascript">alert("</p>")</script> text</p>
        <noscript><p>no script</p></noscript><template><p>tpl</p></template>
        <style/><p>after</p></body></html>
        """
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: markup), ["Visible text", "after"])
    }

    func testBlockElementsAndBreaksBecomeParagraphsWithCollapsedWhitespace() throws {
        let markup = """
        <body>
          <h1>  Title\n  here </h1><div>One<br/>Two<br>Three</div>
          <ul><li>A <em>b</em>  c</li><li>d</li></ul>
          <p>in<span>line</span> <b>bold</b>\t\r\nnext</p>
          <pre>line 1
        line 2</pre>
        </body>
        """
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: markup),
                       ["Title here", "One", "Two", "Three", "A b c", "d", "inline bold next", "line 1", "line 2"])
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: "<p>a</p><p></p><p> b </p>"), "a\nb")
    }

    func testCommentsCDATAProcessingInstructionsAndDoctypeAreHandled() throws {
        let markup = """
        <?xml version="1.0"?><!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
        <?xml-stylesheet href="a.css"?><body><!-- <p>hidden</p> --><p>a<![CDATA[ <b>&amp;</b> ]]>z</p>
        <p>x<!---->y</p></body>
        """
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: markup), ["a <b>&amp;</b> z", "xy"])
    }

    func testDeclaredEntitiesAreNeverExpanded() throws {
        let markup = """
        <?xml version="1.0"?>
        <!DOCTYPE lolz [
          <!ENTITY xxe SYSTEM "file:///etc/passwd">
          <!ENTITY lol "lol">
          <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
          <!ENTITY gt2 "]>">
        ]>
        <body><p>&xxe;&lol2;</p></body>
        """
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: markup), "&xxe;&lol2;")
    }

    func testByteOrderMarksAndUTF16() throws {
        let body = "<p>한글 텍스트</p>"
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: Data([0xEF, 0xBB, 0xBF]) + Data(body.utf8)), "한글 텍스트")
        var littleEndian = Data([0xFF, 0xFE])
        for unit in body.utf16 { littleEndian.append(contentsOf: [UInt8(unit & 0xFF), UInt8(unit >> 8)]) }
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: littleEndian), "한글 텍스트")
        var bigEndian = Data([0xFE, 0xFF])
        for unit in body.utf16 { bigEndian.append(contentsOf: [UInt8(unit >> 8), UInt8(unit & 0xFF)]) }
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: bigEndian), "한글 텍스트")
    }

    func testStopsAtMaxCharacters() throws {
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: "<p>abc def</p><p>ghi</p>", maxCharacters: 5), "abc d")
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: "<p>abc</p><p>def</p>", maxCharacters: 5), "abc\nd")
        XCTAssertEqual(try EPUBTextExtractor.paragraphs(fromMarkup: "<p>abc</p>", maxCharacters: 0), [])
    }

    func testExtractionHonorsCancellation() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try EPUBTextExtractor.plainText(fromMarkup: "<p>text</p>")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled extraction returned text")
        } catch is CancellationError {}
    }

    func testTokenizerHandlesPrefixesAttributesAndSelfClosingTags() throws {
        var tokenizer = MarkupTokenizer(bytes: Array("""
        <opf:item ID="a&amp;b" href=unquoted.xhtml opf:Media-Type='x' checked/><x:Y></x:Y> < 3
        """.utf8))
        guard case .startTag(let tag)? = try tokenizer.next() else { return XCTFail("expected a start tag") }
        XCTAssertEqual(tag.name, "opf:item")
        XCTAssertEqual(tag.localName, "item")
        XCTAssertTrue(tag.selfClosing)
        XCTAssertEqual(tag.attribute("id"), "a&b")
        XCTAssertEqual(tag.attribute("href"), "unquoted.xhtml")
        XCTAssertEqual(tag.attribute("media-type"), "x")
        XCTAssertEqual(tag.attribute("checked"), "")
        guard case .startTag(let second)? = try tokenizer.next() else { return XCTFail("expected a start tag") }
        XCTAssertEqual(second.localName, "y")
        XCTAssertEqual(try tokenizer.next(), .endTag(localName: "y"))
        var rest = ""
        while let token = try tokenizer.next() {
            if case .text(let text) = token { rest += text }
        }
        XCTAssertEqual(rest, " < 3")
    }

    func testTolerantTreeRecoversFromUnclosedAndStrayTags() throws {
        let root = try MarkupElement.parse(Data("<a><b>one</c><d>two</a><e>three".utf8))
        let a = try XCTUnwrap(root.firstChild("a"))
        XCTAssertEqual(a.textContent, "onetwo")
        XCTAssertEqual(a.firstChild("b")?.firstChild("d")?.textContent, "two")
        XCTAssertEqual(root.firstChild("e")?.textContent, "three")
    }
}
