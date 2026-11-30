@testable import ArchiveKit
import Foundation
import XCTest

final class BookSearchPropertyTests: XCTestCase {
    func testLayoutResolutionForAllPairsOfSpineOverrides() throws {
        let layouts: [(String, Bool?)] = [("", nil), ("reflowable", false), ("pre-paginated", true)]
        for (bookLayout, bookFixed) in layouts {
            for (first, firstFixed) in layouts {
                for (second, secondFixed) in layouts {
                    let metadata = bookFixed == nil ? "" : "<meta property='rendition:layout'>\(bookLayout)</meta>"
                    let spine = [first, second].enumerated().map { index, layout in
                        let extra = layout.isEmpty ? "" : " rendition:layout-\(layout)"
                        return "<itemref idref='c\(index)' properties='page-spread-left\(extra)'/>"
                    }.joined()
                    let opf = """
                    <package version="3.0"><metadata>\(metadata)</metadata><manifest>
                    <item id="c0" href="a.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c1" href="b.xhtml" media-type="application/xhtml+xml"/>
                    </manifest><spine>\(spine)</spine></package>
                    """
                    let files: [EPUBFixture.File] = [
                        EPUBFixture.container(), .init("OEBPS/content.opf", opf),
                        .init("OEBPS/a.xhtml", EPUBFixture.xhtml("<p>A</p>")),
                        .init("OEBPS/b.xhtml", EPUBFixture.xhtml("<p>B</p>")),
                    ]
                    let result = try parse(files)
                    let expected = [firstFixed, secondFixed].map { $0 ?? bookFixed ?? false }
                    XCTAssertEqual(result.chapters.map(\.isPrePaginated), expected,
                                   "book=\(bookLayout) first=\(first) second=\(second)")
                }
            }
        }
    }

    func testSearchOnlyLoadsApprovedChaptersAndStopsAtResultCap() async throws {
        enum Paused: Error { case stop }
        for chapterCount in 1...4 {
            for stop in 0...chapterCount {
                for cap in 0...(chapterCount + 1) {
                    let readCount = min(stop, cap)
                    let shouldPause = stop < chapterCount && stop < cap
                    var approvals: [Int] = []
                    var reads: [Int] = []
                    let label = "count=\(chapterCount) stop=\(stop) cap=\(cap)"
                    do {
                        let matches = try await EPUBSearchEngine.search(
                            "needle", chapterCount: chapterCount, chapterTitle: { "C\($0)" },
                            chapterText: { reads.append($0); return "needle" }, maxResults: cap,
                            beforeChapter: { approvals.append($0); if $0 == stop { throw Paused.stop } }
                        )
                        XCTAssertFalse(shouldPause, label)
                        XCTAssertEqual(matches.map(\.chapterIndex), Array(0..<readCount), label)
                    } catch Paused.stop {
                        XCTAssertTrue(shouldPause, label)
                    }
                    XCTAssertEqual(reads, Array(0..<readCount), label)
                    XCTAssertEqual(approvals, Array(0..<(readCount + (shouldPause ? 1 : 0))), label)
                }
            }
        }
    }

    func testConvertedSearchReadsOnlyThePrefixNeededForResults() async throws {
        enum UnexpectedChapter: Error { case afterCap }
        for firstHit in 0...4 {
            for cap in 0...4 {
                var reads: [Int] = []
                let acceptedCount = cap == 0 ? 0 : firstHit + cap
                let source = ConvertedChapterSource(count: 10) { index in
                    guard index < acceptedCount else { throw UnexpectedChapter.afterCap }
                    reads.append(index)
                    let text = index < firstHit ? "preface" : "needle"
                    return .init(title: "C\(index)", body: "<p>\(text)</p>")
                }
                let label = "first=\(firstHit) cap=\(cap)"
                do {
                    let matches = try await EPUBSearchEngine.search("needle", in: source, maxResults: cap, beforeChapter: { _ in })
                    XCTAssertEqual(matches.map(\.chapterIndex), cap == 0 ? [] : Array(firstHit..<acceptedCount), label)
                    XCTAssertEqual(reads, Array(0..<acceptedCount), label)
                } catch { XCTFail("\(label): \(error)") }
            }
        }
    }

    func testSearchOrdinalsFollowLengthPreservingScalarCaseMapping() throws {
        let alphabet: [(glyph: String, matches: Bool)] = [("σ", true), ("Σ", true), ("ς", false), ("🙂", false)]
        let padding = String(repeating: "x", count: 120)
        for expandingCount in [0, 1, 100] {
            let expanding = String(repeating: "\u{0130}", count: expandingCount)
            for first in alphabet {
                for second in alphabet {
                    for third in alphabet {
                        let terms = [first, second, third]
                        let text = expanding + terms.map(\.glyph).joined(separator: padding) + padding
                        let expected = terms.filter(\.matches).map(\.glyph)
                        let clue = "\(expandingCount) expanding scalars before \(terms)"
                        let hits = try EPUBSearchEngine.search("σ", chapterCount: 1, chapterTitle: { _ in "" }, chapterText: { _ in text })
                        XCTAssertEqual(hits.map(\.occurrenceIndex), Array(expected.indices), clue)
                        XCTAssertEqual(hits.map { $0.snippet.filter { $0 == "σ" || $0 == "Σ" } }, expected, clue)
                    }
                }
            }
        }
    }

    func testLateEPUBTextRemainsSearchableAcrossMarkupBoundaries() {
        let seed: UInt64 = 0xE9AB
        var random = ArchivePropertyRandom(seed: seed)
        for trial in 0..<24 {
            let count = 128 + Int(random.next() % 1024)
            let prefix = String(repeating: "a", count: count)
            let needle = "lighthouse\(random.next())"
            let split = needle.index(needle.startIndex, offsetBy: 1 + Int(random.next() % UInt64(needle.count - 1)))
            let body: String
            switch trial % 3 {
            case 0: body = "<p>\(prefix)\(needle)</p>"
            case 1: body = "<p>\(prefix)</p><p>\(needle)</p>"
            default: body = "<p>\(prefix)\(needle[..<split])<em>\(needle[split...])</em></p>"
            }
            let files = EPUBFixture.epub2Book().map { $0.name == "OEBPS/ch2.xhtml" ? .init($0.name, EPUBFixture.xhtml(body)) : $0 }
            let clue = "seed=\(seed) trial=\(trial) prefix=\(count)"
            do {
                let hits = try EPUBSearchEngine.search(needle, in: parse(files))
                XCTAssertEqual(hits.map(\.chapterIndex), [1], clue)
                XCTAssertEqual(hits.map(\.occurrenceIndex), [0], clue)
                XCTAssertTrue(hits.first?.snippet.hasSuffix(needle) == true, clue)
            } catch { XCTFail("\(clue): \(error)") }
        }
    }

    func testSearchDoesNotTruncateOneLongTextNode() throws {
        let needle = "lighthouse"
        let prefix = String(repeating: "a", count: 4_000_001 - needle.count)
        let files = EPUBFixture.epub2Book().map {
            $0.name == "OEBPS/ch2.xhtml" ? .init($0.name, EPUBFixture.xhtml("<p>\(prefix)\(needle)</p>")) : $0
        }
        let hits = try EPUBSearchEngine.search(needle, in: parse(files), maxResults: 1)
        let match = try XCTUnwrap(hits.first)
        XCTAssertEqual(match.chapterIndex, 1)
        XCTAssertEqual(match.occurrenceIndex, 0)
        XCTAssertTrue(match.snippet.hasSuffix(needle))
    }

    func testMOBISearchDoesNotReadTheImageRecordRegardlessOfCoverMetadata() async throws {
        for hasCover in [false, true] {
            for imageReference in ["00001", "00002", "99999"] {
                let data = MOBIFixture.make(imageReference: imageReference, includeCover: hasCover)
                let imageRecordStart = data.count - ConvertedFormatsTestsPNG.png.count
                let bytes = ArchivePropertySource(data, watching: imageRecordStart..<data.count, refuseWatched: true)
                for (query, chapter) in [("hello", 0), ("target text", 1)] {
                    let source = try await MOBIParser.chapterSource(source: bytes, checkpoint: {})
                    let hits = try await EPUBSearchEngine.search(query, in: source, maxResults: 1, beforeChapter: { _ in })
                    XCTAssertEqual(hits.map(\.chapterIndex), [chapter])
                    XCTAssertTrue(hits.first?.snippet.lowercased().contains(query) == true)
                }
                XCTAssertEqual(bytes.watchedBytes, 0, "cover=\(hasCover) reference=\(imageReference)")
            }
        }
    }

    func testSearchDoesNotReturnImageAltFallbackAsBookProse() throws {
        for tag in ["span", "div", "p"] {
            for alt in ["beacon", "BEACON", "b&#101;acon"] {
                let markup = "<p>First beacon</p><\(tag) data-tv-image-alt=''>\(alt)</\(tag)><p>Second beacon</p>"
                let text = try EPUBTextExtractor.plainText(fromMarkup: Data(markup.utf8))
                let hits = try EPUBSearchEngine.search("beacon", chapterCount: 1, chapterTitle: { _ in "" }, chapterText: { _ in text })
                XCTAssertEqual(hits.map(\.occurrenceIndex), [0, 1], "\(tag): \(alt)")
            }
        }
    }

    @MainActor
    func testTextOnlyConversionKeepsProseAndChapterOrderWithoutIndexingImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let docx = try await DOCXFixture.write(in: directory)
        let fb2 = directory.appendingPathComponent("book.fb2")
        let prose = ["Chapterzero", "Chapterone", "Chaptertwo"]
        let sections = prose.map { "<section><title><p>\($0)</p></title><p>beacon</p></section>" }.joined()
        let imageText = "notprose"
        let xml = "<FictionBook><body>\(sections)</body><binary id='image'>\(imageText)</binary></FictionBook>"
        try Data(xml.utf8).write(to: fb2)
        for (query, chapters) in [("beacon", [0, 1, 2]), (imageText, []), ("chapterone", [1])] {
            let source = try await FB2Parser.chapterSource(fileURL: fb2, checkpoint: {})
            let results = try await EPUBSearchEngine.search(query, in: source, maxResults: 4, beforeChapter: { _ in })
            XCTAssertEqual(results.map(\.chapterIndex), chapters, query)
            XCTAssertEqual(results.map(\.chapterTitle), chapters.map { prose[$0] }, query)
        }
        for (query, chapters) in [("First step", [0]), ("Wide", [1]), ("Chart", []), ("HYPERLINK", [])] {
            let source = try await DOCXParser.chapterSource(fileURL: docx, checkpoint: {})
            let results = try await EPUBSearchEngine.search(query, in: source, maxResults: 4, beforeChapter: { _ in })
            XCTAssertEqual(results.map(\.chapterIndex), chapters, query)
        }
    }

    private func parse(_ files: [EPUBFixture.File]) throws -> EPUBPackage {
        let records = files.map { InMemoryArchive.Record(entry: .init(path: $0.name, kind: .file), bytes: $0.data) }
        return try EPUBParser.parse(archive: InMemoryArchive(entries: records, limits: .epubBook))
    }
}
