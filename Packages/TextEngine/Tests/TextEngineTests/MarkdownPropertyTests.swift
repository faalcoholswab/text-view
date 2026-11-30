import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest
@testable import TextEngine

final class MarkdownPropertyTests: XCTestCase {
    func testSearchChapterSourceDropsImagePayloadsButPreservesChapterOrderAndProse() throws {
        let fileName: (Int) -> String = { "part-\($0).xhtml" }
        for trial in 0..<32 {
            var rng = PropertySeed(0x4D44 + UInt64(trial))
            let count = rng.int(1...8)
            var titles: [String] = []
            var payloads: [String] = []
            var texts: [String] = []
            let source = (0..<count).map { i in
                let title = "\(rng.pick(["이야기", "Story", "Récit"])) \(i)"
                let prose = "\(rng.pick(["subway", "chapel", "bookshop"]))-\(i)"
                let payload = Data(Array(repeating: UInt8(rng.int(1...240)), count: rng.int(5...90))).base64EncodedString()
                titles.append(title)
                payloads.append(payload)
                texts.append(prose)
                return "# \(title)\n\nBefore \(prose) ![local-\(i)](data:image/png;base64,\(payload))"
                    + " ![fallback-\(i)](https://example.invalid/image-\(i).png) After."
            }.joined(separator: "\n\n")
            let full = try propertyValue(rng) { try MarkdownRenderer.render(source, chapterFileName: fileName) }
            let next = try propertyValue(rng) { try MarkdownRenderer.chapterSource(source, chapterFileName: fileName) }
            XCTAssertEqual(full.chapters.map(\.title), titles, "\(rng)")
            guard full.chapters.count == count else { return }
            for i in 0..<count {
                let chapter = try propertyValue(rng) { try XCTUnwrap(next(), "\(rng), chapter \(i)") }
                XCTAssertEqual(chapter.title, titles[i], "\(rng), chapter \(i)")
                XCTAssertTrue(full.chapters[i].body.contains(payloads[i]), "\(rng), chapter \(i)")
                XCTAssertFalse(chapter.body.contains(payloads[i]), "\(rng), chapter \(i)")
                XCTAssertTrue(chapter.body.contains("Before \(texts[i]) <img/>"), "\(rng), chapter \(i)")
                XCTAssertTrue(chapter.body.contains("fallback-\(i)"), "\(rng), chapter \(i)")
                XCTAssertTrue(chapter.body.contains(" After."), "\(rng), chapter \(i)")
            }
            XCTAssertNil(try propertyValue(rng, next), "\(rng)")
            XCTAssertNil(try propertyValue(rng, next), "\(rng)")
        }
    }

    func testSlugCollisionChainsChooseTheFirstUnusedIDInHeadingOrder() throws {
        let names = ["a", "a-1", "a-2"]
        for titles in propertyWords(names, through: 4).dropFirst() {
            let source = titles.map { "# \($0)" }.joined(separator: "\n")
            let output = try MarkdownRenderer.render(source) { "\($0).xhtml" }
            var used: Set<String> = []
            let expected = titles.map { title -> String in
                if used.insert(title).inserted { return title }
                var suffix = 1
                while !used.insert("\(title)-\(suffix)").inserted { suffix += 1 }
                return "\(title)-\(suffix)"
            }
            XCTAssertEqual(output.headings.map(\.id), expected, "\(titles)")
        }
    }

    func testBlankRunsDoNotAddListItemsOrTurnTightItemsIntoParagraphs() throws {
        for trial in 0..<24 {
            var rng = PropertySeed(0x1157 + UInt64(trial))
            let blanks = String(repeating: "\n", count: rng.int(2...300))
            let first = rng.pick(["alpha", "한글", "éclair"])
            let second = rng.pick(["beta", "둘째", "été"])
            let tight = try propertyValue(rng) {
                try MarkdownRenderer.render("- \(first)\n- " + blanks + "  \(second)\n") { "\($0).xhtml" }
            }
            XCTAssertEqual(tight.chapters.first?.body, "<ul>\n<li>\(first)</li>\n<li>\(second)</li>\n</ul>\n", "\(rng)")
            let loose = try propertyValue(rng) {
                try MarkdownRenderer.render("- " + blanks + "  \(first)" + blanks + "  \(second)\n") { "\($0).xhtml" }
            }
            XCTAssertEqual(loose.chapters.first?.body, "<ul>\n<li><p>\(first)</p>\n<p>\(second)</p>\n</li>\n</ul>\n", "\(rng)")
        }
    }

    func testRepeatedMermaidNodeGroupsFailClosedBeyondTheWorkLimit() throws {
        for trial in 0..<12 {
            var rng = PropertySeed(0x6D44 + UInt64(trial))
            let header = rng.pick(["flowchart TD", "graph LR"])
            let node = rng.pick(["a", "abc", "n12"])
            let allowed = rng.int(1...MermaidRenderer.maxNodes)
            let oversized = MermaidRenderer.maxNodes + rng.int(1...1_000)
            func diagram(_ count: Int) -> String {
                header + "\n" + Array(repeating: node, count: count).joined(separator: "&")
            }
            let svg = try XCTUnwrap(MermaidRenderer.render(diagram(allowed), diagramIndex: trial), "\(rng)")
            XCTAssertTrue(svg.hasPrefix("<svg"), "\(rng)")
            let html = try propertyValue(rng) {
                try MarkdownRenderer.render("```mermaid\n\(diagram(oversized))\n```") { "\($0).xhtml" }
            }
            XCTAssertTrue(html.chapters.first?.body.contains("<code class=\"language-mermaid\">") == true, "\(rng)")
            XCTAssertFalse(html.chapters.first?.body.contains("<svg") == true, "\(rng)")
        }
    }

    func testNestedBracketRunsStayLiteralBesideActiveReferences() throws {
        for trial in 0..<24 {
            var rng = PropertySeed(0xB2AC + UInt64(trial))
            let label = rng.pick(["gate", "target", "section"])
            let depth = rng.int(6...360)
            let nested = String(repeating: "[", count: depth) + "🧭" + String(repeating: "]", count: depth)
            let count = rng.int(2...8)
            let url = "https://example.invalid/\(label)"
            let source = "[\(label)]: \(url)\n\n[open][\(label)]\n\n"
                + Array(repeating: nested, count: count).joined(separator: "\n\n")
            let document = try propertyValue(rng) {
                try MarkdownRenderer.render(source) { "\($0).xhtml" }
            }
            let body = try XCTUnwrap(document.chapters.first?.body, "\(rng)")
            XCTAssertTrue(body.contains("<a href=\"\(url)\">open</a>"), "\(rng)")
            XCTAssertEqual(body.components(separatedBy: "<p>\(nested)</p>").count - 1, count, "\(rng)")
            let parser = XMLParser(data: Data("<html><body>\(body)</body></html>".utf8))
            XCTAssertTrue(parser.parse(), "\(rng): \(String(describing: parser.parserError))")
        }
    }
}
