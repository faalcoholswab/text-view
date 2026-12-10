import ReaderCore
import XCTest

final class ImportFormatResolutionTests: XCTestCase {
    func testKnownFilenameSuffixTakesPrecedenceOverDeclaredType() throws {
        let hint = ImportFormatResolution.hint(for: "book.PDF") {
            XCTFail("A supported filename already resolved the type")
            return "epub"
        }
        let format = try ImportFormatResolution.resolve(displayName: "book.PDF", hint: hint, archive: nil, expected: nil)
        XCTAssertEqual(format.name, "pdf")
        XCTAssertEqual(format.format, .pdf)
        XCTAssertFalse(format.inferred)
    }

    func testDeclaredTypeInfersSuffixForAnExtensionlessFile() throws {
        let hint = ImportFormatResolution.hint(for: "book") { "txt" }
        let format = try ImportFormatResolution.resolve(displayName: "book", hint: hint, archive: nil, expected: nil)
        XCTAssertEqual(format.name, "txt")
        XCTAssertEqual(format.format, .plainText)
        XCTAssertTrue(format.inferred)
    }

    func testConfirmedZIPContentOverridesMisleadingNameWithoutDuplicatingSuffix() throws {
        let hint = ImportFormatResolution.hint(for: "book.cbz") { nil }
        for (archive, expectedFormat, suffix) in [
            (ImportFormatResolution.ArchiveKind.epub, BookFormat.epub, "epub"),
            (.docx, .docx, "docx"),
        ] {
            let format = try ImportFormatResolution.resolve(
                displayName: "book.cbz", hint: hint, archive: archive, expected: nil
            )
            XCTAssertEqual(format.format, expectedFormat)
            XCTAssertEqual(format.name, suffix)
            XCTAssertFalse(format.inferred)
        }
    }

    func testArchiveAliasIsPreservedOnlyForTheDetectedContainer() throws {
        let hint = ImportFormatResolution.hint(for: "book.rar") { nil }
        let matching = try ImportFormatResolution.resolve(displayName: "book.rar", hint: hint, archive: .rar, expected: nil)
        let mismatching = try ImportFormatResolution.resolve(
            displayName: "book.rar", hint: hint, archive: .sevenZip, expected: nil
        )
        XCTAssertEqual(matching.name, "rar")
        XCTAssertEqual(mismatching.name, "cb7")
        XCTAssertEqual(mismatching.format, .comicArchive)
        XCTAssertFalse(mismatching.inferred)
    }

    func testLegacyMarkdownReplacementKeepsItsPlainTextFormat() throws {
        let hint = ImportFormatResolution.hint(for: "book.md") { nil }
        let original = try ImportFormatResolution.resolve(displayName: "book.md", hint: hint, archive: nil, expected: nil)
        let replacement = try ImportFormatResolution.resolve(
            displayName: "book.md", hint: hint, archive: nil, expected: .plainText
        )
        XCTAssertEqual(original.format, .markdown)
        XCTAssertEqual(replacement.format, .plainText)
        XCTAssertEqual(replacement.name, "md")
    }

    func testUnresolvedAndMismatchingFormatsKeepDistinctErrors() {
        XCTAssertThrowsError(try ImportFormatResolution.resolve(
            displayName: "book", hint: nil, archive: nil, expected: nil
        )) { XCTAssertEqual($0 as? ImportFormatResolution.Failure, .unknownType) }
        XCTAssertThrowsError(try ImportFormatResolution.resolve(
            displayName: "book.exe", hint: nil, archive: nil, expected: nil
        )) { XCTAssertEqual($0 as? ImportFormatResolution.Failure, .unsupported) }
        let hint = ImportFormatResolution.hint(for: "book.pdf") { nil }
        XCTAssertThrowsError(try ImportFormatResolution.resolve(
            displayName: "book.pdf", hint: hint, archive: nil, expected: .epub
        )) { XCTAssertEqual($0 as? ImportFormatResolution.Failure, .formatMismatch(expected: .epub)) }
    }
}
