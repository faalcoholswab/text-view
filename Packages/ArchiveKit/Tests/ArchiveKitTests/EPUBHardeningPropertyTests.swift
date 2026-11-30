@testable import ArchiveKit
import Foundation
import XCTest

final class EPUBHardeningPropertyTests: XCTestCase {
    func testReservedMembersNeverResolveAsChaptersOrResources() throws {
        let cases = [
            ("META-INF/reserved.xhtml", "META-INF/reserved.xhtml"), ("Meta-Inf/plain.xhtml", "Meta-Inf/plain.xhtml"),
            ("META-INF/\u{301}secret.xhtml", "META-INF/%CC%81secret.xhtml"), ("mimetype", "mimetype"),
        ]
        for (path, href) in cases {
            let extra = path == "mimetype" ? [] : [EPUBFixture.File(path, "<p>hidden</p>")]
            let files = EPUBFixture.minimalBook(
                manifest: "<item id='safe' href='a.xhtml' media-type='application/xhtml+xml'/>" +
                    "<item id='hidden' href='../\(href)' media-type='application/xhtml+xml'/>",
                spine: "<itemref idref='hidden'/><itemref idref='safe'/>", extra: [.init("OEBPS/a.xhtml", "<p>safe</p>")] + extra
            )
            let book = try openEPUB(files)
            XCTAssertEqual(book.chapters.map(\.path), ["OEBPS/a.xhtml"], href)
            XCTAssertThrowsError(try book.resource(atPath: path), href) {
                XCTAssertEqual($0 as? EPUBError, .unsafeResourcePath(path))
            }
        }
    }

    func testOnlyCompleteRecordsForExistingObfuscatedFontsPassPreflight() throws {
        let files = EPUBFixture.minimalBook(
            manifest: "<item id='safe' href='a.xhtml' media-type='application/xhtml+xml'/>",
            spine: "<itemref idref='safe'/>",
            extra: [.init("OEBPS/a.xhtml", "<p>A</p>"), .init("OEBPS/a.otf", data: Data(count: 16))]
        )
        for target in [nil, "OEBPS/a.otf", "OEBPS/missing.otf", "OEBPS/a.xhtml"] as [String?] {
            for algorithm in [nil, "http://www.idpf.org/2008/embedding", "urn:unsupported"] as [String?] {
                for wellFormed in [false, true] {
                    let method = algorithm.map { "<EncryptionMethod Algorithm='\($0)'/>" } ?? ""
                    let reference = target.map { "<CipherData><CipherReference URI='\($0)'/></CipherData>" } ?? ""
                    let record = "<encryption><EncryptedData>\(method)\(reference)</EncryptedData>"
                    let xml = record + (wellFormed ? "</encryption>" : "")
                    let input = files + [.init("META-INF/encryption.xml", xml)]
                    let label = "target=\(target ?? "none") algorithm=\(algorithm ?? "none") closed=\(wellFormed)"
                    if wellFormed && target == "OEBPS/a.otf" && algorithm == "http://www.idpf.org/2008/embedding" {
                        let book = try openEPUB(input)
                        XCTAssertEqual(book.chapters.map(\.path), ["OEBPS/a.xhtml"], label)
                        assertEPUBError(try book.resource(atPath: "OEBPS/a.otf"), .unsafeResourcePath("OEBPS/a.otf"))
                    } else {
                        XCTAssertThrowsError(try openEPUB(input), label) { XCTAssertEqual($0 as? EPUBError, .drmProtected, label) }
                    }
                }
            }
        }
    }

    func testDroppedAttributesAndLongTextStillSpendTheirTreeBudgets() throws {
        for attributeCase in [false, true] {
            let counts = attributeCase ? 254...260 : 0...8
            for count in counts {
                for cap in counts {
                    let attrs = (0..<count).map { "a\($0)='v'" }.joined(separator: " ")
                    let text = String(repeating: "a", count: count)
                    let budget = MarkupElement.Budget(maxNodes: 20, maxAttributes: attributeCase ? cap : 20,
                                                     maxTextBytes: attributeCase ? 20 : cap)
                    let markup = attributeCase ? "<node \(attrs)/>" : "<node>\(text)</node>"
                    let label = "count=\(count) cap=\(cap) attributes=\(attributeCase)"
                    if count <= cap {
                        XCTAssertNoThrow(try MarkupElement.parse(Data(markup.utf8), budget: budget), label)
                    } else {
                        XCTAssertThrowsError(try MarkupElement.parse(Data(markup.utf8), budget: budget), label) {
                            XCTAssertTrue($0 is MarkupElement.BudgetExceeded, label)
                        }
                    }
                }
            }
        }
    }
}
