import Foundation
import XCTest
@testable import TextEngine

final class TextChapterPropertyTests: XCTestCase {
    func testHeadingOffsetsAndContextAcrossMixedLineBreaksAndChunkCuts() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        for trial in 0..<40 {
            var rng = PropertySeed(0xC4A9 + UInt64(trial))
            try await propertyCheck(rng) {
                let breaks = ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"]
                let title = rng.pick(["서막", "éclair", "🎬"])
                let chapter = UInt64(rng.int(1...99))
                let heading = rng.pick(["Chapter \(chapter)", "Ch. \(chapter)", "Ep.\(chapter)", "[\(chapter)화]",
                                        "제\(chapter)장", "\(chapter)화", "第\(chapter)章"])
                let explicit = heading + ": " + title
                let lines: [(String, String?)] = [
                    ("평범한 본문 😀", nil), (explicit, explicit), ("“\(explicit)”", nil),
                    ("\(heading) ordinary prose.", nil), ("\t◆ \(title)  ", "◆ \(title)"),
                    ("‘◆ \(title)’", nil), ("◆ " + String(repeating: "😀", count: 100), nil),
                    ("re:[ is invalid", nil), ("  §\(chapter)  ", "§\(chapter)"),
                    ("## \(title)", title),
                ]
                var bytes: [UInt8] = rng.pick([[], [0xEF, 0xBB, 0xBF]])
                var expected: [TextChapter] = []
                for (index, line) in lines.enumerated() {
                    if let title = line.1 {
                        expected.append(.init(title: title, byteOffset: UInt64(bytes.count), depth: index == 9 ? 1 : 0))
                    }
                    bytes += Array(line.0.utf8)
                    if index + 1 < lines.count { bytes += Array(rng.pick(breaks).utf8) }
                }
                if rng.pick([true, false]) { bytes += Array(rng.pick(breaks).utf8) }
                try Data(bytes).write(to: url)
                let rules = TextChapterRules(parsing: #"re:[ , re:  , ◆, re:^§\d+$"#)
                for chunk in [1, rng.int(2...30), bytes.count + 1] {
                    let detection = try await TextChapterDetector.detection(
                        fileURL: url, encodingOverride: .utf8, chunkSize: chunk, rules: rules
                    )
                    XCTAssertEqual(detection.chapters, expected, "\(rng), chunk \(chunk), heading \(heading)")
                    XCTAssertTrue(detection.slowRules.isEmpty, "\(rng), chunk \(chunk)")
                }
            }
        }
    }

    func testFastRulesReachTheLastLineOnEarnedBudgetAndDropsDoNotLeakToAnotherScan() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        for trial in 0..<8 {
            var rng = PropertySeed(0xD5EB927 + UInt64(trial))
            try await propertyCheck(rng) {
                let prefix = rng.pick(["§", "◆", "Scene"])
                let entry = "re:^\(prefix) [0-9]+$"
                let rules = TextChapterRules(parsing: entry + ", Always")
                let count = rng.int(200...700)
                var expected: [TextChapter] = []
                var text = ""
                let cadence = rng.int(25...70)
                for i in 1...count {
                    let isHeading = i == 1 || i % cadence == 0 || i == count
                    let line = isHeading ? "\(prefix) \(i)" : "평범한 행 \(i)"
                    if isHeading { expected.append(.init(title: line, byteOffset: UInt64(text.utf8.count), depth: 0)) }
                    text += line + rng.pick(["\n", "\r\n", "\u{2028}"])
                }
                let always = TextChapter(title: "Always visible", byteOffset: UInt64(text.utf8.count), depth: 0)
                text += always.title
                try Data(text.utf8).write(to: url)
                let noCredit = try await TextChapterDetector.detection(
                    fileURL: url, encodingOverride: .utf8, chunkSize: rng.int(64...301), rules: rules,
                    regexBudget: .zero, regexLineAllowance: .zero
                )
                XCTAssertEqual(noCredit.slowRules, [entry], "\(rng)")
                XCTAssertEqual(noCredit.chapters.filter { $0.title != expected[0].title }, [always], "\(rng)")
                let credited = try await TextChapterDetector.detection(
                    fileURL: url, encodingOverride: .utf8, chunkSize: rng.int(64...301), rules: rules,
                    regexBudget: .zero, regexLineAllowance: .seconds(10)
                )
                XCTAssertEqual(credited.slowRules, [], "\(rng)")
                XCTAssertEqual(credited.chapters, expected + [always], "\(rng)")
            }
        }
    }

    func testBacktrackingRuleDropsWithoutHidingOtherHeadings() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        for trial in 0..<5 {
            var rng = PropertySeed(0x5107 + UInt64(trial))
            try await propertyCheck(rng) {
                let letter = rng.pick(["a", "b", "c"])
                let entry = "re:^(\(letter)+)+$"
                let early = String(repeating: letter, count: rng.int(2...5))
                let late = early + letter
                let slow = String(repeating: letter, count: rng.int(23...28)) + "!"
                let before = "Part 2: Early"
                let after = "Part 3: Late"
                let separator = rng.pick(["\r\n", "\n", "\u{2028}"])
                let lines = [early, before] + Array(repeating: slow, count: rng.int(1_200...1_600)) + [late, after]
                try Data(lines.joined(separator: separator).utf8).write(to: url)
                let result = try await TextChapterDetector.detection(
                    fileURL: url, encodingOverride: .utf8, chunkSize: rng.int(30...200),
                    rules: TextChapterRules(parsing: entry + ", Part"),
                    regexBudget: .milliseconds(250), regexLineAllowance: .microseconds(40)
                )
                XCTAssertEqual(result.slowRules, [entry], "\(rng)")
                XCTAssertEqual(result.chapters.map(\.title), [early, before, after], "\(rng)")
            }
        }
    }

    func testVersionOneChapterCacheCannotBeReusedAndCurrentCacheIsInputScoped() async throws {
        let directory = try propertyDirectory()
        let cache = TextPaginationCache(directory: directory)
        for trial in 0..<12 {
            var rng = PropertySeed(0xCAC4 + UInt64(trial))
            try await propertyCheck(rng) {
                let document = "chapter-\(trial)"
                let identity = rng.pick(["revision;1", "이전", "x=5:🐈"])
                let encoding = rng.pick([TextEncodingKind.utf8, .cp949, .utf16BE])
                let rules = rng.pick(["Part", "re:^◆", "re:^[0-9]+"])
                let salt = rng.pick(["a", "🖋", "1:2"])
                let fp = TextChapterCacheKey(documentID: document, contentIdentity: identity, encoding: encoding,
                                             keywords: rules, osVersionSalt: salt)
                let digest = TextSHA256.hexDigest(of: ["1", document, identity, encoding.rawValue, rules, salt]
                    .map { "\($0.utf8.count):\($0)" }.joined().utf8)
                let old = TextChapterDetection(chapters: [], slowRules: [rules])
                let fixture = TextChapterCacheKey.Entry(digest: digest, detection: old)
                try JSONEncoder().encode(fixture).write(to: directory.appendingPathComponent("\(document)_\(digest).tcx"))
                let token = cache.publicationToken(documentID: document)
                defer { cache.revoke(token) }
                XCTAssertNil(cache.loadChapters(fp, token: token), "\(rng): reused partial detection")
                let full = TextChapterDetection(chapters: [.init(title: "◆", byteOffset: 4, depth: 1)], slowRules: [])
                XCTAssertTrue(try cache.storeChapters(full, for: fp, token: token), "\(rng)")
                let reader = cache.publicationToken(documentID: document)
                defer { cache.revoke(reader) }
                XCTAssertEqual(cache.loadChapters(fp, token: reader), full, "\(rng)")
                for field in 0...3 {
                    let changed = TextChapterCacheKey(
                        documentID: document, contentIdentity: field == 0 ? identity + "!" : identity,
                        encoding: field == 1 ? .utf32LE : encoding, keywords: field == 2 ? rules + "!" : rules,
                        osVersionSalt: field == 3 ? salt + "!" : salt
                    )
                    XCTAssertNil(cache.loadChapters(changed, token: reader), "\(rng), field \(field)")
                }
            }
        }
    }

    func testRuleHistoryIsAThreeEntryUniqueUndoListAcrossEveryShortEditTrace() throws {
        let rules = ["", "Part", "◆", "re:^§"]
        for edits in propertyWords(rules, through: 5) {
            var previous = ""
            var history = TextChapterRuleHistory()
            var reference: [String] = []
            for current in edits {
                if current != previous {
                    reference = Array(([previous] + reference.filter { $0 != previous && $0 != current }).prefix(3))
                }
                history.record(replacing: previous, with: current)
                previous = current
                history = try XCTUnwrap(TextChapterRuleHistory(rawValue: history.rawValue))
                XCTAssertEqual(history.entries, reference, "\(edits)")
            }
        }
    }
}
