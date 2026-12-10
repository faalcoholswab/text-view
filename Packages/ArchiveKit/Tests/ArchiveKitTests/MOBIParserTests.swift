@testable import ArchiveKit
import Foundation
import XCTest

final class MOBIParserTests: XCTestCase {
    func testLargePartOfLineBreaksCarriesIntoNextChapter() async throws {
        let count = 110_000
        let text = String(repeating: "<br>", count: count) + "<mbp:pagebreak/><h1>End</h1>"
        let data = makeMOBI(Data(text.utf8))
        let finished = expectation(description: "MOBI conversion")
        let conversion = Task.detached {
            defer { finished.fulfill() }
            return try MOBIParser.convert(data: data)
        }
        await fulfillment(of: [finished], timeout: 15)
        conversion.cancel()
        let book = try await conversion.value
        XCTAssertEqual(book.chapters.map(\.title), ["End"])
        XCTAssertEqual(book.chapters.map(\.body), [String(repeating: "<br/>", count: count) + "<h1>End</h1>"])
    }

    func testFileposKeepsTextOffsetsAndLooksBackAtMost4096Bytes() throws {
        let links = "<p><a FILEPOS='0000000000'>tag</a> <a filepos=0000000001>far</a>"
            + " <a filepos=\"0000000002\">text</a></p><mbp:pagebreak/>"
        let tag = "<p data-padding='" + String(repeating: "x", count: 4_096) + "'>"
        let tagTarget = links.utf8.count + 4_096
        let farTarget = tagTarget + 1
        let textTarget = links.utf8.count + tag.utf8.count + 2
        let text = links
            .replacingOccurrences(of: "0000000000", with: String(format: "%010d", tagTarget))
            .replacingOccurrences(of: "0000000001", with: String(format: "%010d", farTarget))
            .replacingOccurrences(of: "0000000002", with: String(format: "%010d", textTarget))
            + tag + "abcd</p>"
        let book = try MOBIParser.convert(data: makeMOBI(Data(text.utf8)))
        XCTAssertEqual(book.chapters.map(\.body), [
            "<p><a href=\"ch0002.xhtml#filepos\(tagTarget)\">tag</a> far <a href=\"ch0002.xhtml#filepos\(textTarget)\">text</a></p>",
            "<a id=\"filepos\(tagTarget)\"></a><p>ab<a id=\"filepos\(textTarget)\"></a>cd</p>",
        ])
    }

    func testFileposCountsDistinctTargetsEvenInComments() throws {
        let references = "<!-- >abc filepos=6 FILEPOS='6' filepos=7 "
        let suffix = "--><p>Text</p>"
        let limits = ConvertedBookLimits(maxNodes: 2)
        let accepted = try MOBIParser.convert(data: makeMOBI(Data((references + suffix).utf8)), limits: limits)
        XCTAssertEqual(accepted.chapters.map(\.body), ["<p>Text</p>"])
        let rejected = makeMOBI(Data((references + "filepos=8 " + suffix).utf8))
        XCTAssertThrowsError(try MOBIParser.convert(data: rejected, limits: limits)) {
            XCTAssertEqual($0 as? ConvertedBookError, .limitExceeded("문서 구성 요소 수"))
        }
    }

    func testFileposChargesExpandedTextBytes() throws {
        let text = Data("<p>Text <a filepos=3>link</a></p>".utf8)
        let data = makeMOBI(text)
        let expandedSize = text.count + "<a id=\"filepos3\"></a>".utf8.count
        let book = try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxTextBytes: expandedSize))
        XCTAssertEqual(book.chapters.map(\.body), ["<p><a id=\"filepos3\"></a>Text <a href=\"ch0001.xhtml#filepos3\">link</a></p>"])
        XCTAssertThrowsError(try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxTextBytes: expandedSize - 1))) {
            XCTAssertEqual($0 as? ConvertedBookError, .limitExceeded("본문 크기"))
        }
    }

    func testPageBreakPartsShareNodeBudgetInConversionAndSearch() async throws {
        let data = makeMOBI(Data("<p>One</p><mbp:pagebreak/><p>Two</p>".utf8))
        let accepted = try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxNodes: 4))
        XCTAssertEqual(accepted.chapters.count, 2)
        let limits = ConvertedBookLimits(maxNodes: 3)
        XCTAssertThrowsError(try MOBIParser.convert(data: data, limits: limits)) {
            XCTAssertEqual($0 as? ConvertedBookError, .limitExceeded("문서 구성 요소 수"))
        }
        let source = try await MOBIParser.chapterSource(source: ArchivePropertySource(data), limits: limits, checkpoint: {})
        let first = try await source.next()
        XCTAssertEqual(first?.body, "<p>One</p>")
        for _ in 0..<2 {
            do {
                _ = try await source.next()
                XCTFail("Expected the cumulative node limit to be exceeded")
            } catch {
                XCTAssertEqual(error as? ConvertedBookError, .limitExceeded("문서 구성 요소 수"))
            }
        }
    }

    func testPageBreakPartsShareDecodedTextBudget() throws {
        var page = Data("<p>".utf8)
        page.append(Data(repeating: 0x80, count: 100))
        page.append(contentsOf: "</p>".utf8)
        let data = makeMOBI(page + Data("<mbp:pagebreak/>".utf8) + page, encoding: 1_252)
        let accepted = try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxTextBytes: 600))
        XCTAssertEqual(accepted.chapters.count, 2)
        XCTAssertThrowsError(try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxTextBytes: 599))) {
            XCTAssertEqual($0 as? ConvertedBookError, .limitExceeded("문서 구성 요소 수"))
        }
    }

    func testSearchEnforcesChapterLimitWhileSplittingOnePart() async throws {
        let paragraph = "<p>" + String(repeating: "x", count: 300_000) + "</p>"
        let data = makeMOBI(Data((paragraph + paragraph).utf8))
        let limits = ConvertedBookLimits(maxChapters: 1)
        let source = try await MOBIParser.chapterSource(source: ArchivePropertySource(data), limits: limits, checkpoint: {})
        do {
            _ = try await source.next()
            XCTFail("Expected the chapter limit to be exceeded before yielding the first chapter")
        } catch {
            XCTAssertEqual(error as? ConvertedBookError, .limitExceeded("장 수"))
        }
    }

    func testKF8GroupsHTMLRangesWhenChapterLimitRequiresIt() throws {
        let text = "<html><body><h1>One</h1></body></html><html><body><h1>Two</h1></body></html>"
        let data = makeMOBI(Data(text.utf8), kf8: true)
        let book = try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxChapters: 1))
        XCTAssertEqual(book.chapters.map(\.body), ["<h1>One</h1><h1>Two</h1>"])
    }

    func testConvertEnforcesCumulativeAttributeBudgetAcrossPageBreaks() {
        let attrs = (0..<12).map { "a\($0)='1'" }.joined(separator: " ")
        let part = "<p \(attrs)>x</p>"
        let text = [part, part, part].joined(separator: "<mbp:pagebreak/>")
        let data = makeMOBI(Data(text.utf8))
        XCTAssertThrowsError(try MOBIParser.convert(data: data, limits: ConvertedBookLimits(maxNodes: 15))) { error in
            XCTAssertEqual(error as? ConvertedBookError, .limitExceeded("문서 구성 요소 수"))
        }
    }

    private func makeMOBI(_ text: Data, kf8: Bool = false, encoding: UInt32 = 65_001) -> Data {
        var header = MOBIFixture.palmDOCHeader(compression: 1, textLength: text.count, recordCount: 1)
        header.append(contentsOf: "MOBI".utf8)
        header.append(Data(count: 0x100 - header.count))
        func put(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.bigEndian) { header.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        put(0xF0, at: 20)
        put(encoding, at: 28)
        put(kf8 ? 8 : 6, at: 36)
        put(UInt32.max, at: 0x6C)
        put(UInt32.max, at: 0xF8)
        put(UInt32.max, at: 0xFC)
        return MOBIFixture.palmDatabase(type: "BOOKMOBI", name: "fixture", records: [header, text])
    }
}
