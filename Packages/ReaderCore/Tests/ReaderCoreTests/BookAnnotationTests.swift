import Foundation
import ReaderCore
import XCTest

final class BookAnnotationTests: XCTestCase {
    func testLegacyEPUBAnnotationDecodesFromJSONAndV1Backup() throws {
        let annotation = #"""
        {
          "id":"08D9C205-AB17-4C48-8538-32EB07DAEB1C",
          "bookID":"70AD8C5A-5769-4AA3-9A37-FDAEAA12CC44",
          "kind":"highlight",
          "anchor":{"type":"epub","chapterIndex":2,"startOffset":19,"endOffset":25},
          "selectedText":"repeat",
          "color":"yellow",
          "createdAt":"2025-01-01T00:00:00Z",
          "updatedAt":"2025-01-01T00:00:00Z"
        }
        """#
        let expected = AnnotationAnchor.epubChapter(chapterIndex: 2, startOffset: 19, endOffset: 25)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let standalone = try decoder.decode(BookAnnotation.self, from: Data(annotation.utf8))
        XCTAssertEqual(standalone.anchor, expected)
        XCTAssertEqual(standalone.selectedText, "repeat")

        let backup = """
        {"version":1,"exportedAt":"2025-01-01T00:00:00Z","books":[],"viewerSettings":{},
         "annotations":[\(annotation)]}
        """
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: Data(backup.utf8)).annotations, [standalone])
    }

    func testV1BackupRoundTripKeepsRepeatedQuoteEvidence() throws {
        let id = UUID()
        let context = EPUBQuoteContext(
            occurrence: 1, occurrenceCount: 3, fingerprint: "128:2838783664:751200803",
            prefix: "두 번째 🙂 ", suffix: " 다음 문장", contextIsUnique: true
        )
        let annotation = BookAnnotation(
            bookID: id, kind: .highlight,
            anchor: .epubChapter(chapterIndex: 2, startOffset: 64, endOffset: 70, context: context),
            selectedText: "repeat", createdAt: Date(timeIntervalSince1970: 0)
        )
        let entry = LibraryBackupSnapshot.BookEntry(
            bookID: id, title: "Novel", fileSizeBytes: 1_000,
            preferredEncodingID: nil, progress: nil, bookmarks: [], format: .epub
        )
        let backup = LibraryBackupSnapshot(books: [entry], viewerSettings: .init(), annotations: [annotation])
        let restored = try LibraryBackupSnapshot.decode(fromJSON: backup.encodedJSON())
        XCTAssertEqual(restored.annotations, [annotation])
    }

    func testPDFQuoteDoesNotReattachToOnlyRemainingCopyOfAmbiguousContext() throws {
        let block = String(repeating: "a", count: 70) + "quote" + String(repeating: "b", count: 70)
        let selected = NSRange(location: block.utf16.count + 70, length: 5)
        let original = block + block
        let saved = try XCTUnwrap(PDFQuoteAnchor(quote: "quote", range: selected, pageText: original, pageDigest: "old"))
        let restored = try JSONDecoder().decode(PDFQuoteAnchor.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.range(of: "quote", in: original, pageDigest: "old"), selected)
        XCTAssertNil(restored.range(of: "quote", in: block, pageDigest: "new"))
    }

    func testPDFQuoteReattachesByContextAfterOffsetsShift() throws {
        let first = String(repeating: "a", count: 70) + "quote" + String(repeating: "b", count: 70)
        let second = String(repeating: "x", count: 70) + "quote" + String(repeating: "y", count: 70)
        let selected = NSRange(location: first.utf16.count + 70, length: 5)
        let saved = try XCTUnwrap(PDFQuoteAnchor(
            quote: "quote", range: selected, pageText: first + second, pageDigest: "old"
        ))
        XCTAssertEqual(saved.range(of: "quote", in: second + first, pageDigest: "new"), NSRange(location: 70, length: 5))
    }

    func testOlderPDFTaggedSnippetWithoutUniquenessUsesOnlyUnchangedExtraction() throws {
        let json = #"{"occurrence":1,"prefix":"B ","suffix":"","pageDigest":"old"}"#
        let saved = try JSONDecoder().decode(PDFQuoteAnchor.self, from: Data(json.utf8))
        XCTAssertEqual(saved.range(of: "quote", in: "A quote B quote", pageDigest: "old"), NSRange(location: 10, length: 5))
        XCTAssertNil(saved.range(of: "quote", in: "B quote", pageDigest: "new"))
    }
}
