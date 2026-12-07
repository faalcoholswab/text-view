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
}
