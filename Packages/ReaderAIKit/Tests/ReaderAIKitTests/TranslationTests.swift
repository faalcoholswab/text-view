import Foundation
import XCTest
@testable import ReaderAIKit

final class TranslationTests: XCTestCase {
    func testSegmentsSkipBlankParagraphsAndFlattenLines() {
        let segments = TranslationBatcher.segments(fromParagraphs: ["첫 문단\n둘째 줄", "   ", "", "셋째"], maxCharacters: 1_000)
        XCTAssertEqual(segments, [
            TranslationSegment(paragraph: 0, text: "첫 문단 둘째 줄"),
            TranslationSegment(paragraph: 3, text: "셋째"),
        ])
    }

    func testLongParagraphIsCutAtSentenceEndsAndJoinedBack() {
        let paragraph = "One short sentence. Another short sentence! A third one? And the last."
        let segments = TranslationBatcher.segments(fromParagraphs: [paragraph], maxCharacters: 30)
        XCTAssertGreaterThan(segments.count, 1)
        XCTAssertTrue(segments.allSatisfy { $0.text.count <= 30 && $0.paragraph == 0 })
        XCTAssertEqual(segments.map(\.part), Array(0..<segments.count))
        let joined = TranslationBatcher.paragraphs(from: Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0.text) }))
        XCTAssertEqual(joined[0], paragraph)
        let word = String(repeating: "あ", count: 25)
        let cut = TranslationBatcher.segments(fromParagraphs: [word], maxCharacters: 10)
        XCTAssertEqual(cut.map(\.text.count), [10, 10, 5])
        XCTAssertEqual(TranslationBatcher.paragraphs(from: Dictionary(uniqueKeysWithValues: cut.map { ($0.id, $0.text) }))[0], word)
    }

    func testBatchesRespectCharacterAndCountBudgets() {
        let segments = (0..<10).map { TranslationSegment(paragraph: $0, text: String(repeating: "a", count: 20)) }
        let batches = TranslationBatcher.batches(for: segments, maxCharacters: 80, maxSegments: 10)
        XCTAssertEqual(batches.flatMap(\.segments), segments)
        for batch in batches { XCTAssertLessThanOrEqual(batch.characterCount, 80) }
        XCTAssertEqual(batches.first?.segments.count, 3)
        let counted = TranslationBatcher.batches(for: segments, maxCharacters: 10_000, maxSegments: 4)
        XCTAssertEqual(counted.map(\.segments.count), [4, 4, 2])
        let oversized = TranslationBatcher.batches(for: [TranslationSegment(paragraph: 0, text: String(repeating: "b", count: 200))],
                                                   maxCharacters: 50, maxSegments: 5)
        XCTAssertEqual(oversized.count, 1)
    }

    func testMarkedTextNumbersFromOne() {
        let batch = TranslationBatch(segments: [TranslationSegment(paragraph: 4, text: "Hello"), TranslationSegment(paragraph: 9, text: "World")])
        XCTAssertEqual(batch.markedText, "[1] Hello\n[2] World")
        let halves = batch.halves()
        XCTAssertEqual(halves?.0.segments.map(\.paragraph), [4])
        XCTAssertEqual(halves?.1.segments.map(\.paragraph), [9])
        XCTAssertNil(TranslationBatch(segments: [TranslationSegment(paragraph: 0, text: "x")]).halves())
    }

    func testParserAcceptsWellFormedResponsesWithPreambleAndContinuations() throws {
        let response = "Here is the translation:\n[1] 안녕\n[2]: 세계\n이어지는 줄\n［3］ 끝"
        XCTAssertEqual(try TranslationResponseParser.parse(response, expectedCount: 3).get(), ["안녕", "세계\n이어지는 줄", "끝"])
        XCTAssertEqual(try TranslationResponseParser.parse("[1] 하나 [2] 둘", expectedCount: 2).get(), ["하나", "둘"])
        XCTAssertEqual(try TranslationResponseParser.parse("  그냥 번역  ", expectedCount: 1).get(), ["그냥 번역"])
    }

    func testParserPreservesEllipsesAfterMarkers() throws {
        XCTAssertEqual(try TranslationResponseParser.parse("[1]...wait", expectedCount: 1).get(), ["...wait"])
        XCTAssertEqual(try TranslationResponseParser.parse("[1]. wait", expectedCount: 1).get(), ["wait"])
        XCTAssertEqual(try TranslationResponseParser.parse("[1]:안녕", expectedCount: 1).get(), ["안녕"])
    }

    func testValidatorRejectsMissingDuplicateOutOfOrderAndExtraMarkers() {
        func error(_ response: String, _ count: Int) -> TranslationResponseError? {
            if case let .failure(error) = TranslationResponseParser.parse(response, expectedCount: count) { return error }
            return nil
        }
        XCTAssertEqual(error("[1] a\n[3] c", 3), .missingMarker(2))
        XCTAssertEqual(error("[1] a\n[2] b", 3), .missingMarker(3))
        XCTAssertEqual(error("[1] a\n[1] again\n[2] b", 2), .duplicateMarker(1))
        XCTAssertEqual(error("[2] b\n[1] a", 2), .outOfOrder(expected: 1, found: 2))
        XCTAssertEqual(error("[1] a\n[2] b\n[3] c", 2), .unexpectedMarker(3))
        XCTAssertEqual(error("[1] a\n[2]   ", 2), .emptySegment(2))
        XCTAssertEqual(error("no markers at all", 2), .noMarkers)
        XCTAssertEqual(error("", 1), .noMarkers)
        XCTAssertNil(TranslationResponseParser.validate([1, 2, 3], expectedCount: 3))
    }

    func testInlineMarkersAreAllValidated() {
        func error(_ response: String, _ count: Int) -> TranslationResponseError? {
            if case let .failure(error) = TranslationResponseParser.parse(response, expectedCount: count) { return error }
            return nil
        }
        XCTAssertEqual(error("[1] A [3] B [2] C", 3), .outOfOrder(expected: 2, found: 3))
        XCTAssertEqual(error("[1] A [3] B [2] C", 2), .unexpectedMarker(3))
        XCTAssertEqual(error("[1] A [1] B\n[2] C", 2), .duplicateMarker(1))
        XCTAssertEqual(TranslationResponseParser.markedLines("[1] A [2] B\n이어짐 [3] C").map(\.marker), [1, 2, 3])
        XCTAssertEqual(try TranslationResponseParser.parse("[1] A [2] B\n이어짐 [3] C", expectedCount: 3).get(), ["A", "B\n이어짐", "C"])
        XCTAssertEqual(try TranslationResponseParser.parse("[1] note[2] here", expectedCount: 1).get(), ["note[2] here"])
    }

    func testSourceBracketNumbersCannotPassForMarkers() {
        let segments = TranslationBatcher.segments(fromParagraphs: ["See note [3] and ［4］ but [x] stays."], maxCharacters: 1_000)
        XCTAssertEqual(segments.map(\.text), ["See note (3) and (4) but [x] stays."])
        XCTAssertEqual(TranslationBatch(segments: segments).markedText, "[1] See note (3) and (4) but [x] stays.")
    }

    func testGlossaryDedupesCapsAndRendersRelevantEntries() {
        var glossary = TranslationGlossary(entries: [
            TranslationGlossaryEntry(source: "Harry", target: "해리"),
            TranslationGlossaryEntry(source: "  harry ", target: "해리 포터"),
            TranslationGlossaryEntry(source: "Hogwarts", target: "호그와트", note: "school"),
            TranslationGlossaryEntry(source: "", target: "빈 항목"),
        ])
        XCTAssertEqual(glossary.entries.map(\.target), ["해리 포터", "호그와트"])
        XCTAssertEqual(glossary.upsert(TranslationGlossaryEntry(source: "HARRY", target: "해리")), .updated)
        XCTAssertEqual(glossary.upsert(TranslationGlossaryEntry(source: "Ron", target: "론")), .added)
        XCTAssertEqual(glossary.upsert(TranslationGlossaryEntry(source: "Ron", target: "")), .invalid)
        XCTAssertEqual(glossary.promptBlock(for: "Ron went to Hogwarts."),
                       "Glossary (always translate these terms exactly as given):\n- Hogwarts => 호그와트 (school)\n- Ron => 론")
        XCTAssertEqual(glossary.promptBlock(for: "Nobody here"), "")
        glossary.remove(source: "ron")
        XCTAssertEqual(glossary.entries.count, 2)

        var full = TranslationGlossary(entries: (0..<100).map { TranslationGlossaryEntry(source: "term\($0)", target: "용어\($0)") })
        XCTAssertEqual(full.entries.count, TranslationGlossary.maxEntries)
        XCTAssertEqual(full.upsert(TranslationGlossaryEntry(source: "another", target: "또")), .limitReached)
        XCTAssertEqual(full.upsert(TranslationGlossaryEntry(source: "term0", target: "새 용어")), .updated)
    }

    func testDecodedGlossaryFieldsAndPromptMatchDirectInitialization() throws {
        let limit = TranslationGlossaryEntry.maxFieldLength
        let source = "Source\nterm\u{000B}" + String(repeating: "s", count: limit)
        let target = "Target\rterm\u{000C}" + String(repeating: "t", count: limit)
        let note = "Note\r\ntext\t" + String(repeating: "n", count: limit)
        let data = try JSONSerialization.data(withJSONObject: ["entries": [
            ["source": source, "target": target, "note": note],
            ["source": "\r\n\t", "target": "Ignored"],
        ]])
        let decoded = try JSONDecoder().decode(TranslationGlossary.self, from: data)
        let direct = TranslationGlossary(entries: [
            TranslationGlossaryEntry(source: source, target: target, note: note),
            TranslationGlossaryEntry(source: "\r\n\t", target: "Ignored"),
        ])
        XCTAssertEqual(decoded, direct)
        XCTAssertEqual(decoded.entries.count, 1)
        let entry = try XCTUnwrap(decoded.entries.first)
        let fields = [entry.source, entry.target, try XCTUnwrap(entry.note)]
        for (field, prefix) in zip(fields, ["Source term ", "Target term ", "Note text "]) {
            XCTAssertEqual(field.count, limit)
            XCTAssertTrue(field.hasPrefix(prefix))
            XCTAssertFalse(field.contains(where: \.isNewline))
        }

        let fixedInstructions = TranslationPrompt.instructions(targetLanguage: "Korean", glossaryBlock: "")
        let instructions = TranslationPrompt.instructions(targetLanguage: "Korean", glossaryBlock: decoded.promptBlock())
        XCTAssertEqual(decoded.promptBlock(), direct.promptBlock())
        XCTAssertEqual(instructions, fixedInstructions + "\n\n---\n\n" + direct.promptBlock())
    }

    func testGlossaryFingerprintTracksContentNotOrder() throws {
        let a = TranslationGlossary(entries: [TranslationGlossaryEntry(source: "A", target: "에이"), TranslationGlossaryEntry(source: "B", target: "비")])
        let b = TranslationGlossary(entries: [TranslationGlossaryEntry(source: "B", target: "비"), TranslationGlossaryEntry(source: "A", target: "에이")])
        let c = TranslationGlossary(entries: [TranslationGlossaryEntry(source: "A", target: "에이"), TranslationGlossaryEntry(source: "B", target: "비이")])
        XCTAssertEqual(a.fingerprint, b.fingerprint)
        XCTAssertNotEqual(a.fingerprint, c.fingerprint)
        XCTAssertEqual(TranslationGlossary().fingerprint, "")
        let decoded = try JSONDecoder().decode(TranslationGlossary.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(decoded, a)
    }

    func testInstructionsCarryLanguageRulesAndGlossary() {
        let text = TranslationPrompt.instructions(targetLanguage: "Korean", glossaryBlock: "Glossary:\n- A => 에이")
        XCTAssertTrue(text.contains("into Korean"))
        XCTAssertTrue(text.contains("[1], [2]"))
        XCTAssertTrue(text.hasSuffix("- A => 에이"))
    }

    private actor CallLog {
        private(set) var sizes: [Int] = []
        func record(_ size: Int) { sizes.append(size) }
    }

    private func segments(_ count: Int) -> [TranslationSegment] {
        (0..<count).map { TranslationSegment(paragraph: $0, text: "p\($0)") }
    }

    private static func answer(_ batch: TranslationBatch) -> String {
        batch.segments.enumerated().map { "[\($0.offset + 1)] T\($0.element.text)" }.joined(separator: "\n")
    }

    func testExecutorAcceptsValidResponse() async throws {
        let batch = TranslationBatch(segments: segments(3))
        let result = try await TranslationBatchExecutor().run(batch) { Self.answer($0) }
        XCTAssertEqual(result.translations.count, 3)
        XCTAssertEqual(result.translations[TranslationSegment.ID(paragraph: 2, part: 0)], "Tp2")
        XCTAssertTrue(result.failed.isEmpty)
    }

    func testExecutorRetriesThenSplitsBatchesThatKeepFailingValidation() async throws {
        let log = CallLog()
        let batch = TranslationBatch(segments: segments(4))
        let result = try await TranslationBatchExecutor(attemptsPerBatch: 2).run(batch) { batch in
            await log.record(batch.segments.count)
            guard batch.segments.count > 1 else { return Self.answer(batch) }
            return Self.answer(TranslationBatch(segments: Array(batch.segments.dropLast())))
        }
        XCTAssertEqual(result.translations.count, 4)
        XCTAssertTrue(result.failed.isEmpty)
        let sizes = await log.sizes
        XCTAssertEqual(sizes, [4, 4, 2, 2, 1, 1, 2, 2, 1, 1])
    }

    func testExecutorReportsSegmentsThatFailAloneAndTreatsThrowsAsFailedAttempts() async throws {
        struct Flaky: Error {}
        let batch = TranslationBatch(segments: segments(2))
        let result = try await TranslationBatchExecutor(attemptsPerBatch: 1).run(batch) { batch in
            if batch.segments.contains(where: { $0.paragraph == 1 }) { throw Flaky() }
            return Self.answer(batch)
        }
        XCTAssertEqual(result.translations.keys.map(\.paragraph), [0])
        XCTAssertEqual(result.failed.map(\.paragraph), [1])
    }

    func testExecutorStopsOnAbort() async {
        let log = CallLog()
        do {
            _ = try await TranslationBatchExecutor().run(TranslationBatch(segments: segments(4))) { batch in
                await log.record(batch.segments.count)
                throw TranslationAbort("unsupported language")
            }
            XCTFail("Abort must propagate")
        } catch {
            XCTAssertEqual(error as? TranslationAbort, TranslationAbort("unsupported language"))
        }
        let sizes = await log.sizes
        XCTAssertEqual(sizes, [4])
    }

    func testSHA256MatchesReferenceVectors() {
        XCTAssertEqual(AIHash.sha256Hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(AIHash.sha256Hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(AIHash.sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(AIHash.sha256Hex(String(repeating: "a", count: 1_000)),
                       "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
        XCTAssertEqual(AIHash.sha256Hex("한국어 번역"), "9733ab2df4ddebd7d6b2de260cf635216b3728d8a9ef88896315ff697cf32a0e")
    }

    func testCacheKeysAreStableAndSeparateEveryField() {
        let key = TranslationCacheKey.make(text: "Hello", targetLanguage: "ko", engine: .foundationModels, glossaryFingerprint: "g")
        XCTAssertEqual(key, TranslationCacheKey.make(text: "Hello", targetLanguage: "ko", engine: .foundationModels, glossaryFingerprint: "g"))
        XCTAssertEqual(key.count, 64)
        XCTAssertNotEqual(key, TranslationCacheKey.make(text: "Hello", targetLanguage: "ja", engine: .foundationModels, glossaryFingerprint: "g"))
        XCTAssertNotEqual(key, TranslationCacheKey.make(text: "Hello", targetLanguage: "ko", engine: .appleTranslation, glossaryFingerprint: "g"))
        XCTAssertNotEqual(key, TranslationCacheKey.make(text: "Hello", targetLanguage: "ko", engine: .foundationModels, glossaryFingerprint: ""))
        XCTAssertNotEqual(AIHash.key(["ab", "c"]), AIHash.key(["a", "bc"]))
        let file = TranslationCacheKey.bookFileName(bookID: "0F4C")
        XCTAssertTrue(file.hasSuffix(".json"))
        XCTAssertFalse(file.contains("0F4C"))
    }

    func testRepeatedParagraphsShareOneCacheHit() {
        let paragraphs = ["\"Yes.\"", "He nodded.", "\"Yes.\"", "\"Yes.\""]
        let keys = Dictionary(uniqueKeysWithValues: paragraphs.indices.map { index in
            (index, TranslationCacheKey.make(text: paragraphs[index], targetLanguage: "ko", engine: .appleTranslation, glossaryFingerprint: ""))
        })
        let lookup = TranslationCacheLookup(keysByIndex: keys)
        XCTAssertEqual(lookup.keys.count, 2)
        XCTAssertEqual(lookup.indicesByKey[keys[0]!], [0, 2, 3])
        let found = lookup.translations(from: [keys[0]!: "\"응.\"", "unrelated": "x"])
        XCTAssertEqual(found, [0: "\"응.\"", 2: "\"응.\"", 3: "\"응.\""])
        XCTAssertTrue(TranslationCacheLookup(keysByIndex: [:]).keys.isEmpty)
    }

    func testCacheFileRoundTripsAndDiscardsOtherVersionsAndDamage() throws {
        var cache = TranslationCacheFile()
        cache.store("안녕", for: "k1", at: Date(timeIntervalSince1970: 100))
        cache.store("세계", for: "k2", at: Date(timeIntervalSince1970: 200))
        let data = try cache.encoded()
        let decoded = TranslationCacheFile.decode(data)
        XCTAssertEqual(decoded, cache)
        XCTAssertEqual(decoded.translation(for: "k2"), "세계")
        XCTAssertEqual(decoded.version, TranslationCacheFile.currentVersion)

        let future = Data(#"{"version":2,"entries":{"k1":{"translation":"x","storedAt":1}}}"#.utf8)
        XCTAssertEqual(TranslationCacheFile.decode(future).entries.count, 0)
        XCTAssertEqual(TranslationCacheFile.decode(Data("not json".utf8)).entries.count, 0)

        cache.store("새", for: "k3", at: Date(timeIntervalSince1970: 300))
        cache.prune(maxEntries: 2)
        XCTAssertEqual(Set(cache.entries.keys), ["k2", "k3"])
    }

    func testCacheIgnoresBlankTranslations() {
        var cache = TranslationCacheFile()
        let storedAt = Date(timeIntervalSince1970: 100)
        for translation in ["", "   \n"] {
            cache.store(translation, for: "k", at: storedAt)
            XCTAssertNil(cache.entries["k"])
        }

        let data = Data("""
        {"version":1,"entries":{
          "k":{"translation":"","storedAt":100},
          "valid":{"translation":"안녕","storedAt":100}
        }}
        """.utf8)
        let decoded = TranslationCacheFile.decode(data)
        XCTAssertNil(decoded.translation(for: "k"))
        XCTAssertEqual(decoded.translation(for: "valid"), "안녕")
    }
}
