import Foundation
import XCTest
@testable import TextEngine

final class TextEncodingTests: XCTestCase {
    func testDetectsBOMsAtEverySplitPoint() {
        let cases: [(bytes: [UInt8], encoding: TextEncodingKind)] = [
            ([0xEF, 0xBB, 0xBF], .utf8),
            ([0xFF, 0xFE], .utf16LE),
            ([0xFE, 0xFF], .utf16BE),
            ([0xFF, 0xFE, 0x00, 0x00], .utf32LE),
            ([0x00, 0x00, 0xFE, 0xFF], .utf32BE),
        ]
        for fixture in cases {
            for split in 0...fixture.bytes.count {
                var detector = TextEncodingProbe()
                let detected = TextEncodingDetection(
                    encoding: fixture.encoding, bomLength: fixture.bytes.count, basis: .byteOrderMark
                )
                let first = detector.append(Array(fixture.bytes.prefix(split)), isAtEnd: false)
                if split < fixture.bytes.count || fixture.encoding == .utf16LE {
                    XCTAssertNil(first, "\(fixture.encoding) at \(split)")
                }
                XCTAssertEqual(detector.append(Array(fixture.bytes.dropFirst(split)), isAtEnd: true),
                               detected, "\(fixture.encoding) at \(split)")
            }
        }
    }

    func testUTF16LittleEndianIsIdentifiedWhenFollowingBytesRuleOutUTF32() {
        var detector = TextEncodingProbe()
        XCTAssertNil(detector.append([0xFF, 0xFE], isAtEnd: false))
        XCTAssertEqual(detector.append([0x61, 0x00], isAtEnd: false),
                       TextEncodingDetection(encoding: .utf16LE, bomLength: 2, basis: .byteOrderMark))
    }

    func testUTF8AllowsAnIncompleteTailAtTheSampleLimit() {
        let sample = [UInt8](repeating: 0x61, count: TextEncodingProbe.sampleLimit - 2) + [0xF0, 0x9F]
        var detector = TextEncodingProbe()
        XCTAssertEqual(detector.append(sample, isAtEnd: false),
                       TextEncodingDetection(encoding: .utf8, bomLength: 0, basis: .validated))
    }

    func testUTF8RejectsInvalidContinuationsAndScalarRanges() {
        let invalid: [[UInt8]] = [
            [0xE2, 0x82, 0x20], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xE2, 0x82],
        ]
        for bytes in invalid {
            var detector = TextEncodingProbe()
            XCTAssertNotEqual(detector.append(bytes, isAtEnd: true)?.encoding, .utf8)
        }
    }

    func testBOMLessUTF16UsesNULByteParityWhenUTF8Fails() {
        var littleEndian = TextEncodingProbe()
        var bigEndian = TextEncodingProbe()
        XCTAssertEqual(littleEndian.append([0x61, 0, 0x62, 0, 0xE9, 0], isAtEnd: true),
                       TextEncodingDetection(encoding: .utf16LE, bomLength: 0, basis: .heuristic))
        XCTAssertEqual(bigEndian.append([0, 0x61, 0, 0x62, 0, 0xE9], isAtEnd: true),
                       TextEncodingDetection(encoding: .utf16BE, bomLength: 0, basis: .heuristic))
    }

    func testBOMLessASCIIUTF16LEAndBEDetectedBeforeUTF8() throws {
        let samples = [
            "Hello, world!\n",
            String(repeating: "Plain ASCII UTF-16 line without BOM.\n", count: 512),
        ]
        for text in samples {
            for (encoding, expected) in [(String.Encoding.utf16LittleEndian, TextEncodingKind.utf16LE),
                                         (.utf16BigEndian, .utf16BE)] {
                var probe = TextEncodingProbe()
                let bytes = Array(try XCTUnwrap(text.data(using: encoding)))
                XCTAssertEqual(probe.append(bytes, isAtEnd: true),
                               TextEncodingDetection(encoding: expected, bomLength: 0, basis: .heuristic))
            }
        }
    }

    func testUTF8WithSparseNULWithoutUTF16ParityStaysUTF8() {
        for repeats in [1, 4, 64] {
            var probe = TextEncodingProbe()
            let bytes = Array(repeating: [UInt8]([0x61, 0x62, 0x00, 0x63, 0x64, 0x65]), count: repeats).flatMap { $0 }
            XCTAssertEqual(probe.append(bytes, isAtEnd: true),
                           TextEncodingDetection(encoding: .utf8, bomLength: 0, basis: .validated))
        }
    }

    func testBOMLessUTF16WithNonASCIIAndKoreanIsDetected() throws {
        let samples = [
            "Plain line with café\nsecond line\n",
            "Title: 한글 UTF-16 test\nLine 1\nLine 2\n",
        ]
        for text in samples {
            for (encoding, expected) in [(String.Encoding.utf16LittleEndian, TextEncodingKind.utf16LE),
                                         (.utf16BigEndian, .utf16BE)] {
                var probe = TextEncodingProbe()
                let bytes = Array(try XCTUnwrap(text.data(using: encoding)))
                XCTAssertEqual(probe.append(bytes, isAtEnd: true),
                               TextEncodingDetection(encoding: expected, bomLength: 0, basis: .heuristic))
            }
        }
    }

    func testScalarCutByTheSampleLimitIsStillUTF8() {
        var probe = TextEncodingProbe()
        var bytes = Array(repeating: [UInt8]([0x61, 0x62]), count: TextEncodingProbe.sampleLimit / 2 - 1).flatMap { $0 }
        bytes += [0x61, 0xE9, 0x80, 0x80]
        XCTAssertEqual(probe.append(bytes, isAtEnd: false),
                       TextEncodingDetection(encoding: .utf8, bomLength: 0, basis: .validated))
    }

    func testOverrideWinsButBOMLengthIsStillDetected() {
        var detector = TextEncodingProbe(encodingOverride: .utf16BE)
        XCTAssertNil(detector.append([0xFF, 0xFE], isAtEnd: false))
        XCTAssertEqual(detector.append([0x00, 0x00], isAtEnd: false),
                       TextEncodingDetection(encoding: .utf16BE, bomLength: 4, basis: .override))
    }

    func testAmbiguousBOMPrefersTheExplicitEncodingAtEverySplit() {
        let bytes: [UInt8] = [0xFF, 0xFE, 0x00, 0x00]
        let cases: [(TextEncodingKind?, TextEncodingDetection)] = [
            (.utf16LE, .init(encoding: .utf16LE, bomLength: 2, basis: .override)),
            (.utf32LE, .init(encoding: .utf32LE, bomLength: 4, basis: .override)),
            (nil, .init(encoding: .utf32LE, bomLength: 4, basis: .byteOrderMark)),
        ]
        for (override, expected) in cases {
            for split in 0...bytes.count {
                var detector = TextEncodingProbe(encodingOverride: override)
                _ = detector.append(Array(bytes.prefix(split)), isAtEnd: false)
                XCTAssertEqual(detector.append(Array(bytes.dropFirst(split)), isAtEnd: true), expected)
            }
        }
    }
}
