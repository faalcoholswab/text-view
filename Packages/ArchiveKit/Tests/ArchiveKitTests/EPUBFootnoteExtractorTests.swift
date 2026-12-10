import ArchiveKit
import Foundation
import XCTest

final class EPUBFootnoteExtractorTests: XCTestCase {
    func testEPUB3AsideKeepsParagraphsAndInlineText() throws {
        let preview = try XCTUnwrap(extract("fn1", """
        <p>Chapter text.</p>
        <aside id="fn1" epub:type="footnote"><p>First <em>paragraph</em>.</p>
        <p>Second   paragraph.</p></aside><p>Unrelated text.</p>
        """))
        XCTAssertEqual(preview.bodyText, "First paragraph.\n\nSecond paragraph.")
        XCTAssertFalse(preview.isTruncated)
    }

    func testEPUB2EmptyAnchorsUseTheEnclosingParagraph() {
        for anchor in [#"<a id="fn1"></a>"#, #"<a id="fn1"/>"#, #"<a name="fn1"> &nbsp; </a>"#] {
            XCTAssertEqual(extract("fn1", "<p>Before.</p><p>1. \(anchor)Legacy note.</p><p>After.</p>")?.bodyText,
                           "1. Legacy note.")
        }
    }

    func testLabeledAnchorIncludesTheNoteBodyWithoutNeighboringDefinitions() {
        XCTAssertEqual(extract("fn1", """
        <section><p><a id="fn1" href="#r1">1</a> Note body.</p>
        <p><a id="fn2" href="#r2">2</a> Another note.</p></section>
        """)?.bodyText, "1 Note body.")
        XCTAssertEqual(extract("fn1", """
        <section><div><a id="fn1">[1]</a> Standalone note.</div></section>
        """)?.bodyText, "[1] Standalone note.")
        XCTAssertEqual(extract("fn1", """
        <section><a id="fn1">[1]</a> First note.<br><a id="fn2">[2]</a> Second note.</section>
        """)?.bodyText, "[1]")
    }

    func testSpanIDUsesTheEnclosingParagraph() {
        assertExtraction("fn1", #"<p><span id="fn1">1.</span> Full note</p>"#, bodyText: "1. Full note")
    }

    func testSiblingSpanDefinitionsDoNotShareAnEnclosingDiv() {
        let html = #"<div><span id="fn1">1.</span> First note. <span id="fn2">2.</span> Second note.</div>"#
        assertExtraction("fn1", html, bodyText: "1.")
        assertExtraction("fn2", html, bodyText: "2.")
    }

    func testDefinitionsOnTheSpansAncestorsAndDescendantsDoNotCompete() {
        assertExtraction("fn1", """
        <div id="notes"><span id="wrapper">
        <span id="fn1"><span id="open">[</span><span id="number">1]</span></span> Full note</span></div>
        """, bodyText: "[1] Full note")
    }

    func testUnmarkedNumericIDRequiresEvidenceWhenRequested() {
        let html = #"<p id="n1">Ordinary text.</p>"#
        assertExtraction("n1", html, bodyText: nil, requiresFootnoteContext: true)
        assertExtraction("n1", html, bodyText: "Ordinary text.", requiresFootnoteContext: false)
    }

    func testLegacyExtractionFunctionReferencesKeepTheirOriginalTypes() {
        let extractText: (String, String, String, String, Int) -> EPUBFootnotePreview? =
            EPUBFootnoteExtractor.extract(fragmentID:fromHTML:sourceHref:label:maxCharacters:)
        let extractData: (String, Data, String, String, Int) -> EPUBFootnotePreview? =
            EPUBFootnoteExtractor.extract(fragmentID:fromHTML:sourceHref:label:maxCharacters:)
        let html = #"<p id="n1">1. Note.</p>"#
        let expected = EPUBFootnotePreview(id: "n1", label: "[1]", bodyText: "1.", isTruncated: true, sourceHref: "#n1")
        XCTAssertEqual(extractText("n1", html, "#n1", "[1]", 2), expected)
        XCTAssertEqual(extractData("n1", Data(html.utf8), "#n1", "[1]", 2), expected)
    }

    func testFootnoteTypesRolesAndClassTokensSupplyContext() {
        for attribute in [
            #"epub:type="other footnote""#, #"epub:type="endnote""#, #"epub:type="endnotes""#,
            #"role="note doc-footnote""#, #"role="doc-endnote""#, #"role="doc-rearnote""#,
            #"class="content FOOTNOTE""#, #"class="footnotes""#, #"class="EndNote""#, #"class="ENDNOTES""#,
        ] {
            assertExtraction("n1", "<section \(attribute)><p><span id='n1'>1.</span> Note.</p></section>",
                             bodyText: "1. Note.", requiresFootnoteContext: true)
        }
        assertExtraction("n1", #"<p><span id="n1" role="doc-footnote">1.</span> Note.</p>"#,
                         bodyText: "1. Note.", requiresFootnoteContext: true)
    }

    func testClassLookalikesAndSemanticsOnDescendantsDoNotSupplyContext() {
        let html = """
        <div class="footnote-marker endnotes-list footnotes\u{00A0}section"><p id="n1">
        Ordinary <em class="footnote">text.</em></p></div>
        """
        assertExtraction("n1", html, bodyText: nil, requiresFootnoteContext: true)
    }

    func testRecognizedBacklinkSuppliesContextOnlyInsideTheSelectedContainer() {
        let backlink = #"<a href="main.xhtml#ref1" role="doc-backlink"><span>Return to text</span></a>"#
        assertExtraction("n1", "<div><span id='n1'>1.</span> Full note \(backlink)</div>",
                         bodyText: "1. Full note", requiresFootnoteContext: true)
        assertExtraction("n1", "<aside>\(backlink)<p><span id='n1'>1.</span> Ordinary text.</p></aside>",
                         bodyText: nil, requiresFootnoteContext: true)
        assertExtraction("n1", "<div><span id='n1'>1.</span><span id='n2'>2.</span> \(backlink)</div>",
                         bodyText: nil, requiresFootnoteContext: true)
        assertExtraction("n1", "<div><span id='n1'>Note \(backlink)</span><span id='n2'>2.</span></div>",
                         bodyText: "Note", requiresFootnoteContext: true)
    }

    func testBacklinkMarkerWithoutADestinationDoesNotSupplyContext() {
        assertExtraction("n1", #"<p id="n1">Ordinary text. <a role="doc-backlink">Return</a></p>"#,
                         bodyText: nil, requiresFootnoteContext: true)
    }

    func testDefinitionsInsideABacklinkFollowTheSameContainerRules() {
        let label = #"<span id="return-label">Back</span>"#
        assertExtraction("n1", """
        <div><a id="n1" href="#ref1" role="doc-backlink">\(label)</a> Full note.</div>
        """, bodyText: "Full note.", requiresFootnoteContext: true)
        assertExtraction("n2", """
        <div><span id="n2">Note</span> Outside the target. <a href="#ref1" role="doc-backlink">\(label)</a></div>
        """, bodyText: "Note")
    }

    func testTargetInsideABacklinkIsFoundAndOnlyTheBacklinkTextIsDropped() {
        let html = ##"<p><a role="doc-backlink" href="#r1"><span id="n1">1</span></a>Note.</p><p>After.</p>"##
        assertExtraction("n1", html, bodyText: "Note.")
        assertExtraction("n1", html, bodyText: "Note.", requiresFootnoteContext: true)
    }

    func testSiblingDefinitionsInsideOneParagraphDoNotShareIt() {
        let html = #"<p><span id="n1">1.</span> First note.<br><span id="n2">2.</span> Second note.</p>"#
        assertExtraction("n1", html, bodyText: "1.")
        assertExtraction("n2", html, bodyText: "2.")
        assertExtraction("fn1", #"<p><a id="fn1">1.</a> Note</p>"#, bodyText: "1. Note")
    }

    func testScopedOPSPrefixesSupplyEPUBTypes() {
        let ops = "http://www.idpf.org/2007/ops"
        for html in [
            #"<section xmlns:ops="\#(ops)" ops:type="footnotes"><p id="n1">Note.</p></section>"#,
            #"<div xmlns:x="\#(ops)"><aside x:type="footnote"><p id="n1">Note.</p></aside></div>"#,
            ##"<div xmlns:x="\##(ops)"><p id="n1">Note. <a href="#r1" x:type="backlink">Back</a></p></div>"##,
        ] {
            assertExtraction("n1", html, bodyText: "Note.", requiresFootnoteContext: true)
        }
        for html in [
            #"<section xmlns:ops="urn:other" ops:type="footnotes"><p id="n1">Note.</p></section>"#,
            #"<div xmlns:x="\#(ops)"></div><aside x:type="footnote"><p id="n1">Note.</p></aside>"#,
            #"<div xmlns:x="\#(ops)"><aside xmlns:x="urn:other" x:type="footnote"><p id="n1">Note.</p></aside></div>"#,
        ] {
            assertExtraction("n1", html, bodyText: nil, requiresFootnoteContext: true)
        }
    }

    func testBacklinkIDFindsTheNoteWithoutKeepingTheBacklinkLabel() {
        XCTAssertEqual(extract("fn1", """
        <p><a id="fn1" class="footnote-backlink">1↩</a> Note body.</p>
        """)?.bodyText, "Note body.")
    }

    func testListItemDoesNotIncludeNeighboringNotes() {
        XCTAssertEqual(extract("note-2", """
        <ol><li id="note-1">First note.</li><li id="note-2">Second note.</li><li>Third note.</li></ol>
        """)?.bodyText, "Second note.")
    }

    func testStripsBacklinkAnchorsAndReturnGlyphsWithoutRemovingExponents() {
        XCTAssertEqual(extract("fn1", """
        <div id="fn1">Use 2^3 <a href="#ref1" role="note doc-backlink"><span>Return to text</span></a>
        and 2^4<a epub:type="other backlink" href="#ref2">Back</a>. ↩ ↑ ^</div>
        """)?.bodyText, "Use 2^3 and 2^4.")
    }

    func testDecodesFragmentAndPlainTextEntities() throws {
        let preview = try XCTUnwrap(extract("%ED%95%9C&amp;1", """
        <span id="한&amp;1">한국어&nbsp;日本語 &#128512; &#x1F680; &amp; &lt;b&gt; &quot; &apos;</span>
        """))
        XCTAssertEqual(preview.id, "한&1")
        XCTAssertEqual(preview.bodyText, "한국어 日本語 😀 🚀 & <b> \" '")
    }

    func testCaseSensitiveAttributeTakesPriorityOverEarlierFoldedMatch() {
        let html = #"<p id="FN1">Uppercase</p><p name="fn1">Exact</p>"#
        XCTAssertEqual(extract("fn1", html)?.bodyText, "Exact")
        XCTAssertEqual(extract("Fn1", html)?.id, "FN1")
    }

    func testScriptAndStyleAreNotPartOfThePreviewOrSearchableTargets() {
        let html = """
        <aside id="fn1">Safe <script>let fake = '<p id="fn2">Fake</p>';</script>
        <style>p::after { content: 'hidden'; }</style><b>text</b>.</aside>
        """
        XCTAssertEqual(extract("fn1", html)?.bodyText, "Safe text.")
        XCTAssertNil(extract("fn2", html))
    }

    func testTruncationCountsUserPerceivedCharactersAndReportsAnExactFit() throws {
        let html = #"<p id="fn1"> 한👨‍👩‍👧‍👦字 &nbsp; </p>"#
        let cropped = try XCTUnwrap(extract("fn1", html, maxCharacters: 2))
        XCTAssertEqual(cropped.bodyText, "한👨‍👩‍👧‍👦")
        XCTAssertTrue(cropped.isTruncated)
        let exact = try XCTUnwrap(extract("fn1", html, maxCharacters: 3))
        XCTAssertEqual(exact.bodyText, "한👨‍👩‍👧‍👦字")
        XCTAssertFalse(exact.isTruncated)
    }

    func testPromotedSpanTruncatesAtTheDefaultGraphemeLimit() {
        let prefix = String(repeating: "한", count: 1799)
        let expected = "\(prefix)👨‍👩‍👧‍👦"
        let html = "<p><span id='fn1'>\(prefix)</span>👨‍👩‍👧‍👦字</p>"
        assertExtraction("fn1", html, bodyText: expected, isTruncated: true)
    }

    func testMalformedUnclosedMarkupStillYieldsOnlyTheFootnote() {
        XCTAssertEqual(extract("fn1", #"<ol><li id="fn1">First <em>note<li>Second"#)?.bodyText, "First note")
        XCTAssertEqual(extract("fn2", #"<aside id="fn2"><p>Still readable <em>here"#)?.bodyText,
                       "Still readable here")
    }

    func testDeeplyNestedNoteStillClosesBeforeFollowingText() {
        let html = #"<aside id="fn1">"# + String(repeating: "<span>", count: 4_096)
            + "Deep content" + String(repeating: "</span>", count: 4_096) + "</aside><p>Outside</p>"
        XCTAssertEqual(extract("fn1", html)?.bodyText, "Deep content")
    }

    func testEmptyMissingAndGlyphOnlyNotesReturnNil() {
        let html = #"<p id="fn1"> &nbsp; ↑ ^ </p>"#
        XCTAssertNil(extract("", html))
        XCTAssertNil(extract("missing", html))
        XCTAssertNil(extract("fn1", html))
    }

    func testCrossChapterEndnoteKeepsSourceHrefAndReferenceLabel() throws {
        let html = #"<section epub:type="endnotes"><dd id="fn3">Endnote from another file.</dd></section>"#
        let preview = try XCTUnwrap(EPUBFootnoteExtractor.extract(
            fragmentID: "fn3",
            fromHTML: Data([0xFF, 0xFE]) + Data(try XCTUnwrap(html.data(using: .utf16LittleEndian))),
            sourceHref: "../back/endnotes.xhtml#fn3", label: "[3]"
        ))
        XCTAssertEqual(preview, EPUBFootnotePreview(
            id: "fn3", label: "[3]", bodyText: "Endnote from another file.", isTruncated: false,
            sourceHref: "../back/endnotes.xhtml#fn3"
        ))
    }

    private func extract(_ id: String, _ html: String, maxCharacters: Int = 1800) -> EPUBFootnotePreview? {
        EPUBFootnoteExtractor.extract(fragmentID: id, fromHTML: html, sourceHref: "#\(id)", maxCharacters: maxCharacters)
    }

    private func assertExtraction(
        _ id: String, _ html: String, bodyText: String?, requiresFootnoteContext: Bool = false,
        isTruncated: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) {
        let href = "#\(id)"
        let expected = bodyText.map {
            EPUBFootnotePreview(id: id, label: "", bodyText: $0, isTruncated: isTruncated, sourceHref: href)
        }
        XCTAssertEqual(EPUBFootnoteExtractor.extract(
            fragmentID: id, fromHTML: html, sourceHref: href, requiresFootnoteContext: requiresFootnoteContext
        ), expected, file: file, line: line)
        XCTAssertEqual(EPUBFootnoteExtractor.extract(
            fragmentID: id, fromHTML: Data(html.utf8), sourceHref: href, requiresFootnoteContext: requiresFootnoteContext
        ), expected, file: file, line: line)
    }
}
