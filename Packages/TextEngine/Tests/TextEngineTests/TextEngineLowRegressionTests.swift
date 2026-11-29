import Foundation
import XCTest
@testable import TextEngine

final class TextEngineLowRegressionTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testConversionCountsOnlyInsertedReplacementCharacters() async throws {
        let directory = try directory()
        let source = directory.appendingPathComponent("source.txt")
        let converted = directory.appendingPathComponent("converted.txt")
        let cases: [(TextEncodingKind, [UInt8], String, Int)] = [
            (.utf16LE, [0xFF, 0xFE, 0xFD, 0xFF], "\u{FFFD}", 0),
            (.utf16LE, [0xFF, 0xFE, 0xFD, 0xFF, 0x00, 0xD8, 0x41, 0x00, 0x7F], "\u{FFFD}\u{FFFD}A\u{FFFD}", 2),
            (.utf8, [0xEF, 0xBB, 0xBF, 0xEF, 0xBF, 0xBD, 0xF0, 0x90, 0x80], "\u{FFFD}\u{FFFD}", 1),
            (.utf32BE, [0x00, 0x00, 0xFE, 0xFF, 0x00, 0x00, 0xFF, 0xFD, 0x00, 0x00, 0xD8, 0x00], "\u{FFFD}\u{FFFD}", 1),
            (.windows1252, [0x81, 0x41], "\u{FFFD}A", 1)
        ]
        for (encoding, input, expected, replacements) in cases {
            try Data(input).write(to: source)
            let result = try await TextUTF8Converter.convert(
                sourceURL: source, encoding: encoding, destinationURL: converted, chunkSize: 1
            )
            XCTAssertEqual(try Data(contentsOf: converted), Data(expected.utf8), encoding.rawValue)
            XCTAssertEqual(result.replacementCount, replacements, encoding.rawValue)
        }
    }

    func testOversizedCheckpointSpanIsRejectedBeforeRemapping() throws {
        let maximumGap = TextOffsetMap.spacing + 3
        let largest = TextOffsetMap(
            sourceByteCount: maximumGap, utf8ByteCount: maximumGap,
            sourceOffsets: [0, maximumGap], utf8Offsets: [0, maximumGap]
        )
        XCTAssertEqual(TextOffsetMap(decoding: largest.encoded()), largest)

        let hugeGap = UInt64(1) << 63
        let huge = TextOffsetMap(sourceByteCount: hugeGap, utf8ByteCount: 1, sourceOffsets: [0, hugeGap], utf8Offsets: [0, 1])
        XCTAssertNil(TextOffsetMap(decoding: huge.encoded()))

        let gap = maximumGap + 1
        let oversized = TextOffsetMap(sourceByteCount: gap, utf8ByteCount: gap, sourceOffsets: [0, gap], utf8Offsets: [0, gap])
        XCTAssertNil(TextOffsetMap(decoding: oversized.encoded()))
        let source = try directory().appendingPathComponent("source.txt")
        try Data(repeating: 0x41, count: Int(gap)).write(to: source)
        let remapper = TextOffsetRemapper(map: oversized, sourceFileURL: source, encoding: .windows1252)
        XCTAssertThrowsError(try remapper.utf8Offset(forSourceOffset: 1)) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged)
        }
    }
}
