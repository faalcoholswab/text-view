import ArchiveKit
import XCTest

final class EPUBViewerSupportTests: XCTestCase {
    private func wellFormed(_ text: String) throws -> Bool {
        try EPUBMarkupCheck.isWellFormedXML(Data(text.utf8))
    }

    func testWellFormedXMLAcceptsCompleteDocuments() throws {
        XCTAssertTrue(try wellFormed("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html [<!ENTITY lol "lol"><!ENTITY lol2 "&lol;&lol;&lol;">]>
        <!-- comment -->
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <head><title>T</title><style>p > a { }</style></head>
          <body><p>A &amp; B &#x41; &lol2;<br/><epub:switch><![CDATA[<raw>]]></epub:switch></p></body>
        </html>
        """))
        XCTAssertTrue(try EPUBMarkupCheck.isWellFormedXML(Data([0xEF, 0xBB, 0xBF]) + Data("<r>한글</r>".utf8)))
    }

    func testWellFormedXMLRejectsBrokenDocuments() throws {
        for text in [
            "<html><body><p>open</body></html>",
            "<html><br></html>",
            "<html></html></html>",
            "<html><body>",
            "<html><p class=\"a></p></html>",
            "<html><!-- cut",
            "<html><P></p></html>",
            "<x:p xmlns:x='u' xmlns:y='u'></y:p>",
            "<a/><b/>",
            "text<a/>",
            "",
        ] {
            XCTAssertFalse(try wellFormed(text), text)
        }
        let deep = String(repeating: "<d>", count: 300) + String(repeating: "</d>", count: 300)
        XCTAssertFalse(try wellFormed(deep))
        let wide = "<r>" + String(repeating: "<e/>", count: 160_000) + "</r>"
        XCTAssertFalse(try wellFormed(wide), "over the tree budget")
    }

    func testWellFormedXMLChecksCharactersInTextAndAttributes() throws {
        for character in ["\u{0}", "\u{1}", "\u{8}", "\u{B}", "\u{C}", "\u{E}", "\u{1F}", "\u{FFFE}", "\u{FFFF}"] {
            for text in [
                "<r>\(character)</r>",
                "<r a='\(character)'/>",
                "<r><![CDATA[\(character)]]></r>",
                "<r><!-- \(character) --></r>",
                "<r><?pi \(character)?></r>",
            ] {
                XCTAssertFalse(try wellFormed(text), text.debugDescription)
            }
        }
        for reference in ["&#1;", "&#xB;", "&#xC;", "&#xFFFE;"] {
            XCTAssertFalse(try wellFormed("<r>\(reference)</r>"), reference)
            XCTAssertFalse(try wellFormed("<r a='\(reference)'/>"), reference)
        }
        XCTAssertTrue(try wellFormed("<r a='\t\n\r한글😀'>\t\n\r한글😀\u{FFFD}\u{10FFFF}</r>"))
    }

    func testWellFormedXMLRequiresLowercaseDeclarationAtStart() throws {
        let declaration = "<?xml version=\"1.0\"?>"
        XCTAssertTrue(try wellFormed(declaration + "<r/>"))
        XCTAssertTrue(try wellFormed("\u{FEFF}\(declaration)<r/>"))
        XCTAssertTrue(try wellFormed("<?xml-stylesheet href='style.css'?><r/>"))
        for text in [
            "\n\(declaration)<r/>",
            "\u{FEFF}\n\(declaration)<r/>",
            "<!-- comment -->\(declaration)<r/>",
            "<r>\(declaration)</r>",
            "\(declaration)\(declaration)<r/>",
            "<?XML version=\"1.0\"?><r/>",
            "<r><?XmL?></r>",
            "<!DOCTYPE r [\(declaration)]><r/>",
        ] {
            XCTAssertFalse(try wellFormed(text), text.debugDescription)
        }
    }

    func testWellFormedXMLChecksCommentsAndCharacterDataTerminators() throws {
        for text in [
            "<r><!-- a -- b --></r>",
            "<r><!---></r>",
            "<r><!-- a ---></r>",
            "<!DOCTYPE r [<!-- a -- b -->]><r/>",
            "<r>a ]]> b</r>",
        ] {
            XCTAssertFalse(try wellFormed(text), text)
        }
        XCTAssertTrue(try wellFormed("<!-- single-hyphen --><r a=']]>'><!---->a ]]&gt; b<![CDATA[< &]]></r>"))
        XCTAssertEqual(try EPUBTextExtractor.plainText(fromMarkup: "<r>a ]]> b<!-- a -- b --></r>"), "a ]]> b")
    }

    func testWellFormedXMLRejectsDuplicateAndNonXMLAttributes() throws {
        XCTAssertTrue(try wellFormed("<p xmlns:x='u' a='1' x:a='2' b=\"&amp;&#60;\"/>"))
        for text in [
            "<p a='1' a='2'/>",
            "<p xmlns:x='u' x:a='1' b='2' x:a='3'/>",
            "<p a=1/>",
            "<input disabled/>",
            "<p a='<'/>",
            "<p a='&nbsp;'/>",
        ] {
            XCTAssertFalse(try wellFormed(text), text)
        }
        let many = (0..<300).map { "a\($0)='v'" }.joined(separator: " ")
        XCTAssertTrue(try wellFormed("<p \(many)/>"))
        XCTAssertFalse(try wellFormed("<p \(many) a299='w'/>"), "duplicates past the kept-attribute cap still count")
        XCTAssertFalse(try wellFormed("<p \(many) invalid='\u{B}'/>"))
    }

    func testWellFormedXMLEntityReferencesFollowTheDoctype() throws {
        let body = "<html xmlns='http://www.w3.org/1999/xhtml'><p>a&nbsp;b&mdash;c</p></html>"
        XCTAssertFalse(try wellFormed(body))
        XCTAssertFalse(try wellFormed("<!DOCTYPE html>" + body))
        for identifier in [
            "-//W3C//DTD XHTML 1.0 Strict//EN", "-//W3C//DTD XHTML 1.0 Transitional//EN",
            "-//W3C//DTD XHTML 1.1//EN", "-//W3C//DTD XHTML Basic 1.0//EN", "-//WAPFORUM//DTD XHTML Mobile 1.2//EN",
        ] {
            XCTAssertTrue(try wellFormed("<!DOCTYPE html PUBLIC \"\(identifier)\" \"http://x/y.dtd\">" + body), identifier)
        }
        XCTAssertFalse(try wellFormed("<!DOCTYPE html PUBLIC \"-//W3C//DTD HTML 4.01//EN\" \"x.dtd\">" + body))
        XCTAssertFalse(try wellFormed("<!DOCTYPE html SYSTEM \"-//W3C//DTD XHTML 1.1//EN\">" + body))

        XCTAssertTrue(try wellFormed("<!DOCTYPE html [<!ENTITY nbsp \"&#160;\"><!ENTITY mdash '&#8212;'>]>" + body))
        for subset in [
            "<!ENTITY nbsp \"&#160;\">",
            "<!ENTITY % nbsp 'x'><!ENTITY % mdash 'y'>",
            "<!-- <!ENTITY nbsp 'x'><!ENTITY mdash 'y'> -->",
            "<!ENTITY x \"<!ENTITY nbsp 'x'><!ENTITY mdash 'y'>\">",
        ] {
            XCTAssertFalse(try wellFormed("<!DOCTYPE html [\(subset)]>" + body), subset)
        }
        XCTAssertTrue(try wellFormed("<r>&amp;&lt;&gt;&quot;&apos;&#9;&#x1F600;&#xD7FF;</r>"))
        XCTAssertTrue(try wellFormed("<r><![CDATA[&nbsp; & <]]><!-- &nbsp; & --><?pi &nbsp;?></r>"))
    }

    func testWellFormedXMLRejectsMalformedReferencesAndMarkup() throws {
        for text in [
            "<r>a & b</r>", "<r>&amp</r>", "<r>&;</r>", "<r>&1x;</r>", "<r>&#;</r>", "<r>&#x;</r>", "<r>&#12a;</r>",
            "<r>&#X41;</r>", "<r>&#0;</r>", "<r>&#xD800;</r>", "<r>&#x110000;</r>", "<r>&#99999999999;</r>",
            "<r>a < b</r>", "<r></ r></r>", "<r><!ELEMENT r ANY></r>", "<r/><!DOCTYPE r>", "<!doctype r><r/>",
            "<!DOCTYPE r><!DOCTYPE r><r/>",
        ] {
            XCTAssertFalse(try wellFormed(text), text)
        }
    }

    func testWellFormedXMLEndTagsHoldOnlyWhitespaceAfterTheName() throws {
        XCTAssertTrue(try wellFormed("<r><p></p \t\r\n></r >"))
        for text in ["<r></r x>", "<r></r/>", "<r><p></p class='x'></r>", "<r></r\u{0C}>"] {
            XCTAssertFalse(try wellFormed(text), text)
        }
    }

    func testWellFormedXMLComparesNamesByteForByte() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift String equality is canonical")
        XCTAssertTrue(try wellFormed("<\(composed)></\(composed)>"))
        XCTAssertFalse(try wellFormed("<\(composed)></\(decomposed)>"))
        XCTAssertTrue(try wellFormed("<p \(composed)='1' \(decomposed)='2'/>"), "distinct XML names")
        XCTAssertFalse(try wellFormed("<!DOCTYPE r [<!ENTITY \(composed) 'x'>]><r>&\(decomposed);</r>"))
        XCTAssertTrue(try wellFormed("<!DOCTYPE r [<!ENTITY \(composed) 'x'>]><r>&\(composed);</r>"))
    }

    func testXHTMLDoctypeAllowsExactlyTheXHTMLEntitySet() throws {
        func xhtml(_ body: String) throws -> Bool {
            try wellFormed("<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"x.dtd\"><html>\(body)</html>")
        }
        XCTAssertTrue(try xhtml("&nbsp;&iquest;&times;&yuml;&Omega;&sigmaf;&thetasym;&frasl;&sdot;&rang;&euro;&apos;"))
        for name in ["horbar", "hellip2", "NBSP", "Kelvin", "\u{212A}appa", "nbsp2", "zwsp"] {
            XCTAssertFalse(try xhtml("&\(name);"), name)
        }
        XCTAssertEqual(
            try EPUBTextExtractor.plainText(fromMarkup: "x&iquest;&times;&yuml;&Omega;&sigmaf;&omega;&rang;&euro;&apos;&frasl;&thetasym;&loz;&horbar;"),
            "x\u{BF}\u{D7}\u{FF}\u{3A9}\u{3C2}\u{3C9}\u{232A}\u{20AC}'\u{2044}\u{3D1}\u{25CA}&horbar;"
        )
    }

    func testWellFormedXMLScanBudgetsReturnFalse() throws {
        let attributes = (0..<300_001).map { "a\($0)=''" }.joined(separator: " ")
        XCTAssertFalse(try wellFormed("<r \(attributes)/>"), "scanned attributes over budget")
        let longName = String(repeating: "a", count: 4 * 1_024 * 1_024 + 1)
        XCTAssertFalse(try wellFormed("<r \(longName)=''/>"), "attribute name bytes over budget")
        XCTAssertFalse(try wellFormed("<!DOCTYPE r [<!ENTITY \(longName) 'x'>]><r/>"), "DTD names over budget")
        let half = String(repeating: "b", count: 2 * 1_024 * 1_024 - 8)
        XCTAssertTrue(try wellFormed("<!DOCTYPE r [<!ENTITY \(half) 'x'>]><r \(half)c=''/>"))
        XCTAssertFalse(try wellFormed("<!DOCTYPE r [<!ENTITY \(half) 'x'>]><r \(half)c='' \(half)d=''/>"), "charged in total")
    }

    func testWellFormedXMLChecksCancellation() async {
        let text = "<r>" + String(repeating: "<e/>", count: 100_000) + "</r>"
        let task = Task { () throws -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return try EPUBMarkupCheck.isWellFormedXML(Data(text.utf8))
        }
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testSearchMatchesDecomposedThenComposedCafeAsTwoOccurrences() throws {
        let decomposed = "cafe\u{301}", composed = "caf\u{E9}"
        let text = "Le \(decomposed) du coin, puis le \(composed.uppercased()) d'en face."
        for query in [composed, decomposed, "CAF\u{C9}"] {
            let results = try EPUBSearchEngine.search(
                query, chapterCount: 1, chapterTitle: { _ in "1장" }, chapterText: { _ in text }
            )
            XCTAssertEqual(results.map(\.occurrenceIndex), [0, 1], query)
            XCTAssertEqual(results.first?.snippet, EPUBSearchEngine.normalized(text))
            XCTAssertFalse(results.contains { $0.snippet.unicodeScalars.contains("\u{301}") })
        }
    }

    func testSearchMatchesComposedAndDecomposedKorean() throws {
        let composed = "\u{C548}\u{B155}"
        let decomposed = "\u{110B}\u{1161}\u{11AB}\u{1102}\u{1167}\u{11BC}"
        for (query, text) in [(composed, "\(decomposed)하세요 \(decomposed)히"), (decomposed, "\(composed)하세요 \(composed)히")] {
            let results = try EPUBSearchEngine.search(
                query, chapterCount: 1, chapterTitle: { _ in "1장" }, chapterText: { _ in text }
            )
            XCTAssertEqual(results.map(\.occurrenceIndex), [0, 1])
            XCTAssertEqual(results.first?.snippet, "\(composed)하세요 \(composed)히")
        }
    }
}
