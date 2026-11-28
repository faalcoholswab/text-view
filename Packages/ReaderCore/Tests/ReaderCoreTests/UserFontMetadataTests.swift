import Foundation
import ReaderCore
import XCTest

final class UserFontMetadataTests: XCTestCase {
    func testRecognizesAllFourSignaturesAndCaseInsensitiveExtensions() throws {
        let inputs: [(Data, String, UserFontFormat)] = [
            (Data([0, 1, 0, 0]), "Roman.TTF", .trueType),
            (Data("true".utf8), "Roman.ttf", .trueType),
            (Data("OTTO".utf8), "Roman.otF", .openType),
            (Data("ttcf".utf8), "Roman.TtC", .trueTypeCollection),
        ]
        for (signature, name, format) in inputs {
            XCTAssertEqual(try UserFontMetadata.validate(data: signature + Data(repeating: 0, count: 8), fileName: name), format)
        }
    }

    func testOTFWithTrueTypeOutlinesReturnsDeclaredOpenTypeFormat() throws {
        let data = Data([0, 1, 0, 0]) + Data(repeating: 0, count: 8)
        XCTAssertEqual(try UserFontMetadata.validate(data: data, fileName: "Roman.otf"), .openType)
    }

    func testRejectsInvalidMagicAndWrongExtensions() {
        let collection = Data("ttcf".utf8)
        let cases: [(Data, String, UserFontMetadata.ValidationError)] = [
            (Data("wOFF".utf8), "bad.ttf", .invalidMagic),
            (collection, "bad.bin", .unsupportedExtension),
            (collection, "missing-extension", .unsupportedExtension),
            (collection, "mismatch.ttf", .extensionMismatch(expected: .trueTypeCollection)),
            (Data("OTTO".utf8), "mismatch.ttc", .extensionMismatch(expected: .openType)),
            (Data("true".utf8), "mismatch.otf", .extensionMismatch(expected: .trueType)),
            (Data([0, 1, 0, 0]), "mismatch.ttc", .extensionMismatch(expected: .trueType)),
        ]
        for (header, name, expected) in cases {
            XCTAssertThrowsError(try UserFontMetadata.validate(header: header, fileName: name, sizeBytes: 32)) {
                XCTAssertEqual($0 as? UserFontMetadata.ValidationError, expected)
            }
        }
    }

    func testRejectsTruncatedAndOversizeFilesAndAcceptsExactSizeLimit() throws {
        let header = Data([0, 1, 0, 0])
        for short in [Data(), Data([0, 1, 0]), header, header + Data(repeating: 0, count: 7)] {
            XCTAssertThrowsError(try UserFontMetadata.validate(data: short, fileName: "short.ttf")) {
                XCTAssertEqual($0 as? UserFontMetadata.ValidationError, .fileTooShort)
            }
        }
        XCTAssertThrowsError(try UserFontMetadata.validate(header: header.prefix(3), fileName: "short.ttf", sizeBytes: 20)) {
            XCTAssertEqual($0 as? UserFontMetadata.ValidationError, .fileTooShort)
        }
        let limit = 33_554_432
        XCTAssertEqual(try UserFontMetadata.validate(header: header, fileName: "max.ttf", sizeBytes: limit), .trueType)
        XCTAssertThrowsError(try UserFontMetadata.validate(header: header, fileName: "big.ttf", sizeBytes: limit + 1)) {
            XCTAssertEqual($0 as? UserFontMetadata.ValidationError, .fileTooLarge)
        }
    }

    func testRecordRoundTripsAllFacesAndMetadata() throws {
        let record = UserFontRecord(
            displayName: "Example", fileName: "stored.ttc", postScriptNames: ["Example-Regular", "Example-Bold"],
            format: .trueTypeCollection, sizeBytes: 68, importedAt: Date(timeIntervalSinceReferenceDate: 123.125)
        )
        XCTAssertEqual(try JSONDecoder().decode(UserFontRecord.self, from: JSONEncoder().encode(record)), record)
    }
}
