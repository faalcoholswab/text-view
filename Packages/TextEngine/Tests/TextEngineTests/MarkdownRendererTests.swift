import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
@testable import TextEngine
import XCTest

final class MarkdownRendererTests: XCTestCase {
    private func render(_ source: String) throws -> MarkdownDocument {
        let document = try MarkdownRenderer.render(source) { "ch\($0 + 1).xhtml" }
        for chapter in document.chapters { try assertWellFormed(chapter.body) }
        return document
    }

    private func body(_ source: String) throws -> String {
        try render(source).chapters.map(\.body).joined()
    }

    func testHeadingsSplitChaptersAndFormTheTOC() throws {
        let document = try render("""
        # Guide

        Intro text.

        ## Install
        Steps.

        ### Details
        More.

        ## Install
        Again.
        """)
        XCTAssertEqual(document.title, "Guide")
        XCTAssertEqual(document.chapters.map(\.title), ["Guide", "Install", "Install"])
        XCTAssertEqual(document.headings.map(\.id), ["guide", "install", "details", "install-1"])
        XCTAssertEqual(document.headings.map(\.chapterIndex), [0, 1, 1, 2])
        XCTAssertEqual(document.headings.map(\.fragment), [nil, nil, "details", nil])
        XCTAssertTrue(document.chapters[1].body.contains("<h3 id=\"details\">Details</h3>"))
    }

    func testSetextHeadingsRulesAndBlockQuotes() throws {
        let html = try body("""
        Title
        =====

        Sub
        ---

        ***

        > quoted **text**
        lazy line
        > > nested
        """)
        XCTAssertTrue(html.contains("<h1 id=\"title\">Title</h1>"), html)
        XCTAssertTrue(html.contains("<h2 id=\"sub\">Sub</h2>"), html)
        XCTAssertTrue(html.contains("<hr/>"), html)
        XCTAssertTrue(html.contains("<blockquote>\n<p>quoted <strong>text</strong>\nlazy line</p>\n<blockquote>\n<p>nested</p>"), html)
    }

    func testBlockProbesPreserveSpaceAndTabRules() throws {
        let html = try body("   ## Heading ### \t\n\n# Hash\t##\n\n#\tprose\n\n"
            + "> Title\n> \t---\t\n\n  * * *\n\n*\t* *\n\nOrdinary prose\n---prose\n")
        XCTAssertEqual(html, "<h2 id=\"heading\">Heading</h2>\n<h1 id=\"hash-\">Hash\t##</h1>\n<p>#\tprose</p>\n"
            + "<blockquote>\n<h2 id=\"title\">Title</h2>\n</blockquote>\n<hr/>\n<p>*\t* *</p>\n<p>Ordinary prose\n---prose</p>\n")
    }

    func testTextSearchChaptersKeepRenderedTextButOmitInlineImagePayloads() throws {
        let next = try MarkdownRenderer.chapterSource("""
        # First
        A ![dot](data:image/png;base64,iVBORw0KGgo=) lighthouse

        # Second
        Another ![remote label](https://example.com/photo.png)
        """, chapterFileName: { "ch\($0 + 1).xhtml" })
        let first = try XCTUnwrap(next())
        let second = try XCTUnwrap(next())
        XCTAssertEqual([first.title, second.title], ["First", "Second"])
        XCTAssertTrue(first.body.contains(" lighthouse"))
        XCTAssertFalse(first.body.contains("iVBORw0KGgo="))
        XCTAssertTrue(second.body.contains("remote label"))
        XCTAssertNil(try next())
    }

    func testListsTasksAndOrderedStart() throws {
        let html = try body("""
        - one
        - two
          - nested
        - [x] done
        - [ ] todo

        3. three
        4. four

        * loose

        * items
        """)
        XCTAssertTrue(html.contains("<ul>\n<li>one</li>\n<li>two<ul>\n<li>nested</li>\n</ul>\n</li>"), html)
        XCTAssertTrue(html.contains("<li class=\"tv-task\"><input type=\"checkbox\" disabled=\"disabled\" checked=\"checked\"/>done</li>"), html)
        XCTAssertTrue(html.contains("<li class=\"tv-task\"><input type=\"checkbox\" disabled=\"disabled\"/>todo</li>"), html)
        XCTAssertTrue(html.contains("<ol start=\"3\">\n<li>three</li>\n<li>four</li>\n</ol>"), html)
        XCTAssertTrue(html.contains("<li><p>loose</p>\n</li>"), html)
    }

    func testGFMTablesWithAlignmentEscapedPipesAndInlineCode() throws {
        let html = try body("""
        | Name | Count | Note |
        |:-----|:-----:|-----:|
        | a \\| b | `x|y` | **bold** |
        | short |
        """)
        XCTAssertTrue(html.contains("<thead><tr><th class=\"tv-left\">Name</th><th class=\"tv-center\">Count</th><th class=\"tv-right\">Note</th></tr></thead>"), html)
        XCTAssertTrue(html.contains("<tr><td class=\"tv-left\">a | b</td><td class=\"tv-center\"><code>x|y</code></td><td class=\"tv-right\"><strong>bold</strong></td></tr>"), html)
        XCTAssertTrue(html.contains("<tr><td class=\"tv-left\">short</td><td class=\"tv-center\"></td><td class=\"tv-right\"></td></tr>"), html)
    }

    func testFencedAndIndentedCode() throws {
        let html = try body("""
        ```
        <b>raw</b>
        ```

            indented & code
        """)
        XCTAssertTrue(html.contains("<pre class=\"tv-code\"><code>&lt;b&gt;raw&lt;/b&gt;</code></pre>"), html)
        XCTAssertTrue(html.contains("<pre class=\"tv-code\"><code>indented &amp; code</code></pre>"), html)
    }

    func testEmphasisStrongStrikeCodeAndBreaks() throws {
        let html = try body("**bold** *it* _under_ ***both*** ~~gone~~ `a < b` snake_case_word  \nnext\\\nlast")
        XCTAssertEqual(html, "<p><strong>bold</strong> <em>it</em> <em>under</em> <em><strong>both</strong></em> <del>gone</del> "
            + "<code>a &lt; b</code> snake_case_word<br/>\nnext<br/>\nlast</p>\n")
    }

    func testDenseEmphasisNestingAndWorkBudget() throws {
        let dense = Array(repeating: "*x*", count: 110).joined(separator: " ")
        let resolved = Array(repeating: "<em>x</em>", count: 110).joined(separator: " ")
        let nested = "**a *b* c** [***d***](https://example.com) *left and right_"
        XCTAssertEqual(try body("\(dense)\n\n\(nested)"), "<p>\(resolved)</p>\n"
            + "<p><strong>a <em>b</em> c</strong> <a href=\"https://example.com\"><em><strong>d</strong></em></a>"
            + " *left and right_</p>\n")
        let exhausted = dense + " *x*"
        XCTAssertEqual(try body(exhausted), "<p>\(exhausted)</p>\n")
    }

    func testReferenceLinksAutolinksAndInternalAnchors() throws {
        let document = try render("""
        # One
        See [results](#results), [docs][d], <https://example.com/a?b=1&c=2>, www.example.org and <me@example.com>.

        [d]: https://docs.example.com "Docs"

        # Results
        Done.
        """)
        let html = document.chapters[0].body
        XCTAssertTrue(html.contains("<a href=\"ch2.xhtml#results\">results</a>"), html)
        XCTAssertTrue(html.contains("<a href=\"https://docs.example.com\" title=\"Docs\">docs</a>"), html)
        XCTAssertTrue(html.contains("<a href=\"https://example.com/a?b=1&amp;c=2\">https://example.com/a?b=1&amp;c=2</a>"), html)
        XCTAssertTrue(html.contains("<a href=\"http://www.example.org\">www.example.org</a> and"), html)
        XCTAssertTrue(html.contains("<a href=\"mailto:me@example.com\">me@example.com</a>"), html)
    }

    func testRawHTMLAndScriptsAreShownAsText() throws {
        let html = try body("""
        <script>alert(1)</script>

        <img src=x onerror="alert(2)"> and <a href="javascript:alert(3)">x</a>
        """)
        XCTAssertFalse(html.contains("<script"), html)
        XCTAssertFalse(html.contains("<img"), html)
        XCTAssertFalse(html.contains("<a "), html)
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"), html)
        XCTAssertTrue(html.contains("onerror=&quot;alert(2)&quot;"), html)
    }

    func testDangerousLinkAndImageTargetsLoseTheirLinks() throws {
        let cases = [
            "[a](javascript:alert(1))", "[b](JaVaScRiPt:alert(1))", "[c](java\tscript:alert(1))",
            "[d](&#106;avascript:alert(1))", "[e](vbscript:msgbox)", "[f](data:text/html;base64,PHNjcmlwdD4=)",
            "[g](file:///etc/passwd)", "[h](//evil.example/x)", "[i](relative/page.md)", "<javascript:alert(1)>",
        ]
        for source in cases {
            let html = try body(source)
            XCTAssertFalse(html.contains("href="), "\(source) → \(html)")
        }
        let images = try body("![remote](https://example.com/a.png) ![svg](data:image/svg+xml;base64,PHN2Zz4=)")
        XCTAssertFalse(images.contains("<img"), images)
        XCTAssertTrue(images.contains("<span class=\"tv-image-alt\">remote</span>"), images)
        let inline = try body("![dot](data:image/png;base64,iVBORw0KGgo=)")
        XCTAssertTrue(inline.contains("<img src=\"data:image/png;base64,iVBORw0KGgo=\" alt=\"dot\"/>"), inline)
    }

    func testOversizedSourceIsRejected() {
        var limits = MarkdownLimits.standard
        limits.maxSourceBytes = 4
        XCTAssertThrowsError(try MarkdownRenderer.render("12345", limits: limits) { "\($0)" }) {
            XCTAssertEqual($0 as? MarkdownError, .tooLarge)
        }
    }

    func testDeepNestingStaysBounded() throws {
        let source = String(repeating: "> ", count: 400) + "deep" + "\n" + String(repeating: "- ", count: 400) + "list"
        XCTAssertFalse(try body(source).isEmpty)
        let emphasis = String(repeating: "*a", count: 5_000)
        XCTAssertFalse(try body(emphasis).isEmpty)
    }

    func testQuotesPastTheNestingLimitStayLiteralText() throws {
        var limits = MarkdownLimits.standard
        limits.maxNesting = 1
        let html = try MarkdownRenderer.render("> > deep", limits: limits) { "\($0)" }.chapters.map(\.body).joined()
        try assertWellFormed(html)
        XCTAssertEqual(html.components(separatedBy: "<blockquote>").count - 1, 1, html)
        XCTAssertTrue(html.contains("&gt; deep"), html)
    }

    func testCodeAboveTheHighlightLimitIsEscapedWithoutTokens() throws {
        var limits = MarkdownLimits.standard
        limits.maxHighlightedBytes = 8
        let html = try MarkdownRenderer.render("```swift\nlet value = \"<x>\"\n```", limits: limits) { "\($0)" }
            .chapters.map(\.body).joined()
        XCTAssertTrue(html.contains("<code class=\"language-swift\">let value = &quot;&lt;x&gt;&quot;</code>"), html)
        XCTAssertFalse(html.contains("tok-"), html)
    }

    func testEmphasisDelimitersPastTheParagraphLimitStayLiteral() throws {
        var limits = MarkdownLimits.standard
        limits.maxDelimitersPerParagraph = 2
        let html = try MarkdownRenderer.render("*a* *b*", limits: limits) { "\($0)" }.chapters.map(\.body).joined()
        XCTAssertTrue(html.contains("<em>a</em> *b*"), html)
    }

    func testCharactersForbiddenInXMLAreDropped() throws {
        let html = try body("a\u{1}b\u{FFFE}c\u{FFFF}d")
        XCTAssertTrue(html.contains("abcd"), html)
    }

    func testDeepInlineImagesAndEmphasisFallBackToLiteralSource() throws {
        let images = String(repeating: "![", count: 10_000) + "center" + String(repeating: "](x)", count: 10_000)
        let markup = try body(images)
        XCTAssertTrue(markup.hasPrefix("<p>![!["))
        XCTAssertTrue(markup.contains("center"))
        XCTAssertFalse(markup.contains("<img"))
        let emphasis = String(repeating: "*a ", count: 100) + "center" + String(repeating: " a*", count: 100)
        let rendered = try body(emphasis)
        XCTAssertTrue(rendered.contains("center"))
        XCTAssertLessThanOrEqual(rendered.components(separatedBy: "<em>").count - 1, 32)
    }

    func testPathologicalInlineScanAndTableExpansionStayBounded() throws {
        let clock = ContinuousClock()
        let start = clock.now
        let variedTicks = (1...620).map { String(repeating: "`", count: $0) }.joined(separator: "x")
        let input = String(repeating: "]", count: 100_000)
            + String(repeating: "[x](<runaway", count: 6_000) + variedTicks
        let output = try body(input)
        XCTAssertLessThan(output.utf8.count, 512 * 1_024)
        let header = "|" + String(repeating: " x |", count: 128)
        let alignment = "|" + String(repeating: " --- |", count: 128)
        let table = header + "\n" + alignment + "\n" + String(repeating: "| x |\n", count: 2_000)
        XCTAssertThrowsError(try MarkdownRenderer.render(table) { "\($0).xhtml" }) {
            XCTAssertEqual($0 as? MarkdownError, .tooLarge)
        }
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(12))
    }

    func testSyntaxHighlightingPerLanguage() throws {
        let swift = try body("```swift\nlet name = \"Text\" // greet\nfunc go() -> Int { return 42 }\n@MainActor\n```")
        XCTAssertTrue(swift.contains("<code class=\"language-swift\">"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-kw\">let</span>"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-str\">&quot;Text&quot;</span>"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-com\">// greet</span>"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-fn\">go</span>"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-type\">Int</span>"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-num\">42</span>"), swift)
        XCTAssertTrue(swift.contains("<span class=\"tok-attr\">@MainActor</span>"), swift)

        let python = try body("```py\ndef f(x):\n    \"\"\"doc # not comment\"\"\"\n    return None  # done\n```")
        XCTAssertTrue(python.contains("<span class=\"tok-kw\">def</span>"), python)
        XCTAssertTrue(python.contains("<span class=\"tok-str\">&quot;&quot;&quot;doc # not comment&quot;&quot;&quot;</span>"), python)
        XCTAssertTrue(python.contains("<span class=\"tok-lit\">None</span>"), python)
        XCTAssertTrue(python.contains("<span class=\"tok-com\"># done</span>"), python)

        let json = try body("```json\n{\"key\": [1, true, null, \"v\"]}\n```")
        XCTAssertTrue(json.contains("<span class=\"tok-key\">&quot;key&quot;</span>"), json)
        XCTAssertTrue(json.contains("<span class=\"tok-str\">&quot;v&quot;</span>"), json)
        XCTAssertTrue(json.contains("<span class=\"tok-lit\">true</span>"), json)

        let sql = try body("```sql\nSELECT id FROM users WHERE name = 'a' -- c\n```")
        XCTAssertTrue(sql.contains("<span class=\"tok-kw\">SELECT</span>"), sql)
        XCTAssertTrue(sql.contains("<span class=\"tok-com\">-- c</span>"), sql)

        let bash = try body("```bash\necho \"$HOME\" ${PATH} # note\nls a#b\n```")
        XCTAssertTrue(bash.contains("<span class=\"tok-var\">${PATH}</span>"), bash)
        XCTAssertTrue(bash.contains("<span class=\"tok-com\"># note</span>"), bash)
        XCTAssertTrue(bash.contains("a#b"), bash)

        let rust = try body("```rust\nfn first<'a>(s: &'a str) -> char { 'x' }\n```")
        XCTAssertTrue(rust.contains("<span class=\"tok-attr\">&#39;a</span>"), rust)
        XCTAssertTrue(rust.contains("<span class=\"tok-str\">&#39;x&#39;</span>"), rust)

        for language in ["js", "ts", "c", "go"] {
            let html = try body("```\(language)\nconst x = 1 /* c */\n```")
            XCTAssertTrue(html.contains("<span class=\"tok-com\">/* c */</span>"), "\(language): \(html)")
        }

        let unknown = try body("```brainfuck\n+[<>]\n```")
        XCTAssertTrue(unknown.contains("<code class=\"language-brainfuck\">+[&lt;&gt;]</code>"), unknown)
    }

    func testMermaidFlowchartRendersOfflineSVG() throws {
        let html = try body("""
        ```mermaid
        flowchart LR
          A[Start] -->|go| B{Check?}
          B -- yes --> C((Done))
          B -.-> D([Retry]) & E
          click A "javascript:alert(1)"
        ```
        """)
        XCTAssertTrue(html.contains("<figure class=\"tv-mermaid\"><svg xmlns=\"http://www.w3.org/2000/svg\""), html)
        for label in [">Start<", ">Check?<", ">Done<", ">Retry<", ">go<", ">yes<"] {
            XCTAssertTrue(html.contains(label), "\(label) missing")
        }
        XCTAssertTrue(html.contains("<polygon"), "diamond")
        XCTAssertTrue(html.contains("<circle"), "circle")
        XCTAssertTrue(html.contains("stroke-dasharray"), "dotted edge")
        XCTAssertFalse(html.contains("javascript"), html)
        XCTAssertFalse(html.contains("http://") && !html.contains("http://www.w3.org/2000/svg"), html)
    }

    func testMermaidSequenceAndStateDiagrams() throws {
        let sequence = try body("""
        ```mermaid
        sequenceDiagram
          autonumber
          participant A as Alice
          actor B
          A->>B: Hello <br/> there
          B-->>A: Hi
          loop Every minute
            A-)B: ping
          end
          Note over A,B: shared
        ```
        """)
        XCTAssertTrue(sequence.contains("<svg"), sequence)
        for label in [">Alice<", ">B<", ">1. Hello<", ">there<", ">2. Hi<", "loop [Every minute]", ">shared<"] {
            XCTAssertTrue(sequence.contains(label), "\(label) missing in \(sequence)")
        }
        let state = try body("""
        ```mermaid
        stateDiagram-v2
          [*] --> Idle
          Idle --> Running : start
          state "Is done?" as Check
          Running --> Check
          Check --> [*]
        ```
        """)
        XCTAssertTrue(state.contains("<svg"), state)
        for label in [">Idle<", ">Running<", ">start<", ">Is done?<"] {
            XCTAssertTrue(state.contains(label), "\(label) missing")
        }
    }

    func testUnsupportedMermaidFallsBackToCode() throws {
        for source in [
            "flowchart TD\n  subgraph one\n    a --> b\n  end",
            "pie title Pets\n  \"Dogs\" : 386",
            "stateDiagram-v2\n  state Composite {\n    a --> b\n  }",
            "flowchart TD\n  A --> ",
        ] {
            let html = try body("```mermaid\n\(source)\n```")
            XCTAssertFalse(html.contains("<svg"), source)
            XCTAssertTrue(html.contains("<pre class=\"tv-code\"><code class=\"language-mermaid\">"), source)
        }
    }

    func testMultipleDiagramsUseDistinctMarkerIDs() throws {
        let html = try body("```mermaid\ngraph TD\nA-->B\n```\n\n```mermaid\ngraph TD\nC-->D\n```")
        XCTAssertTrue(html.contains("id=\"tv-mermaid-0-arrow\""))
        XCTAssertTrue(html.contains("id=\"tv-mermaid-1-arrow\""))
    }

    func testNestedBracketsWithActiveReferenceStayLinear() throws {
        let nested = String(repeating: "[", count: 400) + "x" + String(repeating: "]", count: 400)
        let paragraphs = Array(repeating: nested, count: 60).joined(separator: "\n\n")
        let source = "[ref]: https://example.com \"Example\"\n\n[link][ref]\n\n" + paragraphs
        let start = Date()
        let html = try body(source)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(html.contains("href=\"https://example.com\""))
        XCTAssertTrue(html.contains("title=\"Example\""))
        XCTAssertLessThan(elapsed, 2.0, "nested-bracket reference normalization took \(elapsed)s")
        try assertWellFormed(html)
    }

    func testHeadingSlugCollisionChainStaysLinear() throws {
        var slugger = MDSlugger()
        XCTAssertEqual(slugger.slug("Intro"), "intro")
        XCTAssertEqual(slugger.slug("Intro"), "intro-1")
        XCTAssertEqual(slugger.slug("Intro"), "intro-2")
        XCTAssertEqual(slugger.slug("a-1"), "a-1")
        XCTAssertEqual(slugger.slug("a-2"), "a-2")
        XCTAssertEqual(slugger.slug("a"), "a")
        XCTAssertEqual(slugger.slug("a"), "a-3")
        XCTAssertEqual(slugger.slug("a"), "a-4")
        XCTAssertEqual(slugger.slug("a-1"), "a-1-1")

        let count = 10_000
        let preseeded = (1...count).map { "# a-\($0)" }
        let duplicates = Array(repeating: "# a", count: count)
        let source = (preseeded + duplicates).joined(separator: "\n")
        let clock = ContinuousClock()
        let start = clock.now
        let document = try MarkdownRenderer.render(source) { "ch\($0 + 1).xhtml" }
        let elapsed = start.duration(to: clock.now)

        XCTAssertEqual(document.headings.count, 10_000)
        XCTAssertEqual(document.headings.first?.id, "a-1")
        XCTAssertEqual(document.headings.last?.id, "a-10000")
        XCTAssertTrue(document.chapters.last?.body.contains("id=\"a-19999\"") == true)
        XCTAssertLessThan(elapsed, .seconds(5), "heading collision chain took \(elapsed)")
    }

    func testMermaidRepeatedNodeGroupIsBoundedAndLinear() throws {
        let atCap = "flowchart TD\n" + Array(repeating: "a", count: MermaidRenderer.maxNodes).joined(separator: "&")
        XCTAssertNotNil(MermaidRenderer.render(atCap, diagramIndex: 0))

        let overCap = "flowchart TD\n" + Array(repeating: "a", count: MermaidRenderer.maxNodes + 1).joined(separator: "&")
        XCTAssertNil(MermaidRenderer.render(overCap, diagramIndex: 0))

        let pathological = "```mermaid\nflowchart TD\n"
            + Array(repeating: "a", count: 30_000).joined(separator: "&") + "\n```"
        let clock = ContinuousClock()
        let start = clock.now
        let html = try body(pathological)
        let elapsed = start.duration(to: clock.now)

        XCTAssertFalse(html.contains("<svg"))
        XCTAssertTrue(html.contains("<pre class=\"tv-code\"><code class=\"language-mermaid\">"))
        XCTAssertLessThan(elapsed, .seconds(2), "mermaid repeated node group took \(elapsed)")
    }

    func testBlankLineListContinuationStaysLinear() throws {
        let tightAfterEmptyItem = try body("- \n\n  a\n")
        XCTAssertEqual(tightAfterEmptyItem, "<ul>\n<li>a</li>\n</ul>\n")

        let tightResetPerItem = try body("- a\n- \n\n  b\n")
        XCTAssertEqual(tightResetPerItem, "<ul>\n<li>a</li>\n<li>b</li>\n</ul>\n")

        let looseTwoBlocks = try body("- \n\n  a\n\n  b\n")
        XCTAssertEqual(looseTwoBlocks, "<ul>\n<li><p>a</p>\n<p>b</p>\n</li>\n</ul>\n")

        let tightNestedList = try body("- a\n\n  - sub\n")
        XCTAssertEqual(tightNestedList, "<ul>\n<li>a<ul>\n<li>sub</li>\n</ul>\n</li>\n</ul>\n")

        let loosePathological = "- \n" + String(repeating: "\n", count: 40_000)
            + String(repeating: "\n  a\n", count: 20_000)
        let nestedPathological = "- \n" + String(repeating: "\n", count: 40_000)
            + String(repeating: "\n  - a\n", count: 10_000)
        let clock = ContinuousClock()
        let start = clock.now
        let looseDoc = try MarkdownRenderer.render(loosePathological) { "ch\($0 + 1).xhtml" }
        let nestedDoc = try MarkdownRenderer.render(nestedPathological) { "ch\($0 + 1).xhtml" }
        let elapsed = start.duration(to: clock.now)

        XCTAssertTrue(looseDoc.chapters[0].body.contains("<li><p>a</p>\n<p>a</p>"))
        XCTAssertTrue(nestedDoc.chapters[0].body.contains("<ul>\n<li><ul>\n<li><p>a</p>\n</li>"))
        XCTAssertLessThan(elapsed, .seconds(5), "blank-line list continuation took \(elapsed)")
    }

    private func assertWellFormed(_ body: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let document = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>"
        let parser = XMLParser(data: Data(document.utf8))
        XCTAssertTrue(parser.parse(), "not well-formed: \(parser.parserError.map { "\($0)" } ?? "") \(body)", file: file, line: line)
    }
}
