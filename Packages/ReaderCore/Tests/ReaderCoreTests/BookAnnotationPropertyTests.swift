import Foundation
import ReaderCore
import XCTest

final class BookAnnotationPropertyTests: XCTestCase {
    func testPDFQuoteSelectionSurvivesShiftOnlyWithUniqueEvidenceOnBothExtractions() throws {
        try readerPropertyCases(seed: 0x90a7_cce2, count: 100) { random, _ in
            let quote = ["quote", "인용문", "😀한"][random.int(0...2)]
            let prefix = String(repeating: "가", count: random.int(65...100))
            let suffix = String(repeating: "🙂", count: random.int(65...100))
            let filler = String(repeating: "한", count: random.int(65...100)) + quote + suffix
            let selection = prefix + quote + suffix
            let shift = String(repeating: "x", count: random.int(1...12))
            for originallyUnique in [false, true] {
                let before = originallyUnique ? filler : selection
                let original = before + selection
                let selected = NSRange(location: before.utf16.count + prefix.utf16.count, length: quote.utf16.count)
                let saved = try XCTUnwrap(PDFQuoteAnchor(quote: quote, range: selected, pageText: original, pageDigest: "old"))
                let loaded = try readerPropertyReload(saved)
                try requireReaderProperty(loaded.range(of: quote, in: original, pageDigest: "old") == selected,
                                          "unchanged extraction lost its selected occurrence")
                for copies in 0...3 {
                    let edited = shift + String(repeating: selection, count: copies) + filler
                    let relocated = NSRange(location: shift.utf16.count + prefix.utf16.count, length: quote.utf16.count)
                    try requireReaderProperty(loaded.range(of: quote, in: edited, pageDigest: "new")
                                              == (originallyUnique && copies == 1 ? relocated : nil),
                                              "unique original=\(originallyUnique), edited copies=\(copies), quote=\(quote)")
                }
            }
        }
    }
}
