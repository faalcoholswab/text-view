import XCTest
@testable import TextEngine

final class SearchSignatureTests: XCTestCase {
    private func write(_ text: String, encoding: String.Encoding = .utf8) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try XCTUnwrap(text.data(using: encoding)).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func signature(_ url: URL, query: String = "없는검색어입니다") async throws -> SearchSignature? {
        try await TextSearchEngine.search(fileURL: url, query: query, recordsSignature: true).signature
    }

    func testNeverHidesAMatchTheEngineFinds() async throws {
        var random = SystemRandomNumberGenerator()
        let alphabet = Array("가각나다라마바사용이 aAbBeEéÉ。中文字かがカガ\u{0301}\u{1100}\u{1161}\u{11A8}ßİΣςσ\n")
            .map(String.init) + ["\u{0065}\u{0301}", "ﬁ", "👨‍👩‍👧"]
        for _ in 0..<150 {
            let text = (0..<Int.random(in: 1...400, using: &random)).map { _ in alphabet.randomElement(using: &random)! }.joined()
            let url = try write(text)
            guard let recorded = try await signature(url) else { continue }
            for _ in 0..<40 {
                let query = (0..<Int.random(in: 1...6, using: &random)).map { _ in alphabet.randomElement(using: &random)! }.joined()
                let found = try await TextSearchEngine.search(fileURL: url, query: query, maxResults: 1)
                guard !found.matches.isEmpty else { continue }
                XCTAssertTrue(
                    recorded.mayContain(TextSearchEngine.signatureScalars(for: query)),
                    "missed \(query.unicodeScalars.map(\.value)) in \(text.unicodeScalars.map(\.value))"
                )
            }
        }
    }

    func testPDFSignatureNeverHidesAMatch() throws {
        var random = SystemRandomNumberGenerator()
        let alphabet = Array("가각용이ｶﾞガ Ａa　éE中\n").map(String.init)
        for _ in 0..<200 {
            let pages = (0..<3).map { _ in
                (0..<Int.random(in: 0...80, using: &random)).map { _ in alphabet.randomElement(using: &random)! }.joined()
            }
            var builder: SearchSignature.Builder? = SearchSignature.Builder()
            let recorder = try PDFSearchMatcher(query: "없는검색어입니다")
            for page in pages { _ = try recorder.matches(in: page, maxResults: 500, recordingInto: &builder) }
            let recorded = try XCTUnwrap(builder).finish()
            for _ in 0..<40 {
                let query = (0..<Int.random(in: 1...5, using: &random)).map { _ in alphabet.randomElement(using: &random)! }.joined()
                let matcher = try PDFSearchMatcher(query: query)
                if try pages.contains(where: { try !matcher.matches(in: $0).ranges.isEmpty }) {
                    XCTAssertTrue(recorded.mayContain(matcher.signatureScalars), query)
                }
            }
        }
    }

    func testRejectsAbsentWordsAndSurvivesStorage() async throws {
        let url = try write(String(repeating: "소년은 오래된 등대를 바라보았다. ", count: 200))
        let first = try await signature(url)
        let recorded = try XCTUnwrap(first)
        let stored = try XCTUnwrap(SearchSignature(data: recorded.data))
        XCTAssertEqual(stored, recorded)
        XCTAssertTrue(stored.mayContain(TextSearchEngine.signatureScalars(for: "등대를")))
        XCTAssertFalse(stored.mayContain(TextSearchEngine.signatureScalars(for: "고양이")))
        XCTAssertEqual(stored.data.count, SearchSignature.minimumBits / 8)
        XCTAssertNil(SearchSignature(data: recorded.data.dropLast()))
        XCTAssertNil(SearchSignature(data: Data()))
    }

    func testIncompleteScansRecordNothing() async throws {
        let url = try write("등대 등대 등대")
        let capped = try await TextSearchEngine.search(fileURL: url, query: "등대", maxResults: 2, recordsSignature: true)
        XCTAssertNil(capped.signature)
        let combining = try write("a" + String(repeating: "\u{0301}", count: 8) + " 고양이")
        let skipped = try await signature(combining, query: "b")
        XCTAssertNil(skipped)
    }

    func testUTF16RunsMatchTextAndQuery() {
        var builder = SearchSignature.Builder()
        builder.append(utf16Of: "소년은 등대로 갔다")
        builder.endSection()
        let recorded = builder.finish()
        XCTAssertTrue(recorded.mayContain(SearchSignature.scalars(inUTF16Of: "등대")))
        XCTAssertFalse(recorded.mayContain(SearchSignature.scalars(inUTF16Of: "고양이")))
    }
}
