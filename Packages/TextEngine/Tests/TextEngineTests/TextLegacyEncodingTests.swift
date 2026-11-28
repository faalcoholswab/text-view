import Foundation
import XCTest
@testable import TextEngine

final class TextLegacyEncodingTests: XCTestCase {
    func testScoreChoosesTheLanguageInsteadOfFirstStructurallyValidEncoding() throws {
        let samples: [(TextEncodingKind, String, String)] = [
            (.cp949, "한글 소설을 읽고 있습니다. 제1장 새로운 이야기",
             "c7 d1 b1 db 20 bc d2 bc b3 c0 bb 20 c0 d0 b0 ed 20 c0 d6 bd c0 b4 cf b4 d9 2e 20 c1 a6 31 c0 e5 20 bb f5 b7 ce bf ee 20 c0 cc be df b1 e2"),
            (.shiftJIS, "第1章 日本語の物語です。ソフトウェアを読みます。",
             "91 e6 31 8f cd 20 93 fa 96 7b 8c ea 82 cc 95 a8 8c ea 82 c5 82 b7 81 42 83 5c 83 74 83 67 83 45 83 46 83 41 82 f0 93 c7 82 dd 82 dc 82 b7 81 42"),
            (.eucJP, "第1章 日本語の物語です。ソフトウェアを読みます。",
             "c2 e8 31 be cf 20 c6 fc cb dc b8 ec a4 ce ca aa b8 ec a4 c7 a4 b9 a1 a3 a5 bd a5 d5 a5 c8 a5 a6 a5 a7 a5 a2 a4 f2 c6 c9 a4 df a4 de a4 b9 a1 a3"),
            (.gb18030, "第一章 在这里读简体中文小说，这个故事发生在中国。😀",
             "b5 da d2 bb d5 c2 20 d4 da d5 e2 c0 ef b6 c1 bc f2 cc e5 d6 d0 ce c4 d0 a1 cb b5 a3 ac d5 e2 b8 f6 b9 ca ca c2 b7 a2 c9 fa d4 da d6 d0 b9 fa a1 a3 94 39 fc 36"),
            (.big5, "第一章 在這裡讀繁體中文小說，這個故事發生在臺灣。",
             "b2 c4 a4 40 b3 b9 20 a6 62 b3 6f b8 cc c5 aa c1 63 c5 e9 a4 a4 a4 e5 a4 70 bb a1 a1 41 b3 6f ad d3 ac 47 a8 c6 b5 6f a5 cd a6 62 bb 4f c6 57 a1 43"),
            (.windows1252, "“It’s déjà vu,” said René. The café featured a €5 menu.",
             "93 49 74 92 73 20 64 e9 6a e0 20 76 75 2c 94 20 73 61 69 64 20 52 65 6e e9 2e 20 54 68 65 20 63 61 66 e9 20 66 65 61 74 75 72 65 64 20 61 20 80 35 20 6d 65 6e 75 2e")
        ]
        for (encoding, text, hex) in samples {
            let bytes = hex.split(separator: " ").map { UInt8($0, radix: 16)! }
            var probe = TextEncodingProbe()
            let detection = try XCTUnwrap(probe.append(bytes, isAtEnd: true))
            XCTAssertEqual(detection.encoding, encoding)
            XCTAssertEqual(detection.basis, .heuristic)
            XCTAssertEqual(try TextDecoder.decode(bytes[...], as: detection.encoding), text)
        }
    }

    func testStoredEncodingIdentifiersRemainUnchanged() {
        let stored = ["utf8", "utf16LE", "utf16BE", "utf32LE", "utf32BE", "cp949"]
        XCTAssertEqual(stored.map(TextEncodingKind.init(rawValue:)), [.utf8, .utf16LE, .utf16BE, .utf32LE, .utf32BE, .cp949])
    }

    func testCleanShortKoreanTitlesAndMixedLinesKeepCP949() async throws {
        let samples: [(String, [UInt8])] = [
            ("제1화 밤", [0xC1, 0xA6, 0x31, 0xC8, 0xAD, 0x20, 0xB9, 0xE3]),
            ("Night: 푸른 밤", Array("Night: ".utf8) + [0xC7, 0xAA, 0xB8, 0xA5, 0x20, 0xB9, 0xE3]),
            ("눈", [0xB4, 0xAB]),
            ("제2장 봄", [0xC1, 0xA6, 0x32, 0xC0, 0xE5, 0x20, 0xBA, 0xBD]),
            ("달빛 아래", [0xB4, 0xDE, 0xBA, 0xFB, 0x20, 0xBE, 0xC6, 0xB7, 0xA1]),
            ("EP 12 첫눈", Array("EP 12 ".utf8) + [0xC3, 0xB9, 0xB4, 0xAB]),
            ("끝", [0xB3, 0xA1]),
            ("숨", [0xBC, 0xFB]),
            ("붉은 달", [0xBA, 0xD3, 0xC0, 0xBA, 0x20, 0xB4, 0xDE]),
            ("끝없는 길", [0xB3, 0xA1, 0xBE, 0xF8, 0xB4, 0xC2, 0x20, 0xB1, 0xE6]),
            ("2장 밤의 끝", [0x32, 0xC0, 0xE5, 0x20, 0xB9, 0xE3, 0xC0, 0xC7, 0x20, 0xB3, 0xA1]),
            ("Prologue 밤", Array("Prologue ".utf8) + [0xB9, 0xE3]),
        ]
        for (text, bytes) in samples {
            let url = try waveFile(bytes)
            defer { try? FileManager.default.removeItem(at: url) }
            let loader = try FileTextChunkLoader(fileURL: url)
            let detection = await loader.detection
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(detection.encoding, .cp949, text)
            XCTAssertEqual(detection.basis, .heuristic, text)
            XCTAssertEqual(chunk.text, text)
            await loader.close()
        }
    }

    func testShortChineseAndJapaneseTitlesStillDetectWhenCP949AlsoDecodes() async throws {
        let samples: [(TextEncodingKind, String, [UInt8])] = [
            (.gb18030, "你好，世界", [0xC4, 0xE3, 0xBA, 0xC3, 0xA3, 0xAC, 0xCA, 0xC0, 0xBD, 0xE7]),
            (.big5, "繁體中文", [0xC1, 0x63, 0xC5, 0xE9, 0xA4, 0xA4, 0xA4, 0xE5]),
            (.shiftJIS, "こんにちは", [0x82, 0xB1, 0x82, 0xF1, 0x82, 0xC9, 0x82, 0xBF, 0x82, 0xCD]),
        ]
        for (encoding, text, bytes) in samples {
            let url = try waveFile(bytes)
            defer { try? FileManager.default.removeItem(at: url) }
            let loader = try FileTextChunkLoader(fileURL: url)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.encoding, encoding, text)
            XCTAssertEqual(chunk.text, text)
            await loader.close()
        }
    }

    func testShortChineseTitlesOutscoreUnnaturalKoreanOrHalfwidthKana() throws {
        let samples: [(TextEncodingKind, String, [UInt8])] = [
            (.gb18030, "北京大学", [0xB1, 0xB1, 0xBE, 0xA9, 0xB4, 0xF3, 0xD1, 0xA7]),
            (.gb18030, "第一章", [0xB5, 0xDA, 0xD2, 0xBB, 0xD5, 0xC2]),
            (.big5, "中秋快樂", [0xA4, 0xA4, 0xAC, 0xEE, 0xA7, 0xD6, 0xBC, 0xD6]),
        ]
        for (encoding, text, bytes) in samples {
            var probe = TextEncodingProbe()
            let detection = try XCTUnwrap(probe.append(bytes, isAtEnd: true))
            XCTAssertEqual(detection.encoding, encoding, text)
            XCTAssertEqual(try TextDecoder.decode(bytes[...], as: detection.encoding), text)
        }
    }

    func testShiftJISASCIIOverlappingTrailAndCheckpointSeek() async throws {
        // 83 5C is ソ, not a lead followed by a backslash. 8A BF is 漢 and
        // its two high bytes also exercise a long run with ambiguous phase.
        var bytes: [UInt8] = [0x83, 0x5C, 0x5C, 0x0A]
        bytes += Array(repeating: [UInt8(0x8A), 0xBF], count: 150_000).flatMap { $0 }
        let url = try waveFile(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        let tiny = try FileTextChunkLoader(fileURL: url, encodingOverride: .shiftJIS, chunkSize: 1)
        let overlap = try await tiny.chunk(at: 1)
        let standalone = try await tiny.chunk(at: 2)
        XCTAssertEqual(overlap.byteRange, 0..<2)
        XCTAssertEqual(overlap.text, "ソ")
        XCTAssertEqual(standalone.text, "\\")
        await tiny.close()

        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .shiftJIS, chunkSize: 4096)
        let cold = try await loader.chunk(at: 262_145)
        XCTAssertEqual(cold.byteRange.lowerBound, 262_144)
        XCTAssertEqual(cold.text, String(repeating: "漢", count: 2048))
        let checkpoint = cold.byteRange.upperBound
        let before = await loader.bytesRead
        let near = try await loader.chunk(at: checkpoint + 1)
        let after = await loader.bytesRead
        XCTAssertEqual(near.byteRange.lowerBound, checkpoint)
        XCTAssertLessThanOrEqual(after - before, 4098 + 4099)
        let backward = try await loader.chunk(before: near)
        XCTAssertEqual(backward?.byteRange, cold.byteRange)
        await loader.close()
    }

    func testThreeAndFourByteUnitsAndBig5TrailsHaveExactSourceOffsets() async throws {
        let sequences: [(TextEncodingKind, [UInt8], String, [UInt64])] = [
            (.eucJP, [0x8F, 0xB0, 0xA1, 0x8E, 0xB1, 0x21], "丂ｱ!", [0, 3, 5]),
            (.gb18030, [0x94, 0x39, 0xFC, 0x36, 0x21], "😀!", [0, 0, 4]),
            (.big5, [0xA5, 0x5C, 0x21], "功!", [0, 2]),
            (.windows1252, [0x80, 0x81, 0x21], "€�!", [0, 1, 2]),
        ]
        for (encoding, bytes, text, offsets) in sequences {
            let url = try waveFile(bytes)
            defer { try? FileManager.default.removeItem(at: url) }
            let big = try FileTextChunkLoader(fileURL: url, encodingOverride: encoding)
            let whole = try await big.chunk(at: 0)
            XCTAssertEqual(whole.text, text)
            XCTAssertEqual(try whole.utf16ByteOffsets(sourceBytes: bytes), offsets)
            await big.close()

            let tiny = try FileTextChunkLoader(fileURL: url, encodingOverride: encoding, chunkSize: 1)
            for (index, offset) in offsets.enumerated() where index == 0 || offsets[index - 1] != offset {
                let next = offsets.first(where: { $0 > offset }) ?? UInt64(bytes.count)
                for byte in offset..<next {
                    let piece = try await tiny.chunk(at: byte)
                    XCTAssertEqual(piece.byteRange, offset..<next)
                }
            }
            await tiny.close()
        }
    }

    func testSearchReportsOriginalBytesAfterGB18030SurrogatePair() async throws {
        let url = try waveFile([0x94, 0x39, 0xFC, 0x36, 0x0A] + Array("chapter".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await TextSearchEngine.search(
            fileURL: url, query: "chapter", encodingOverride: .gb18030, chunkSize: 1
        )
        XCTAssertEqual(result.matches.map(\.byteOffset), [5])
        XCTAssertEqual(result.matches.map(\.lineNumber), [2])
    }
}

func waveFile(_ bytes: [UInt8]) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data(bytes).write(to: url, options: .atomic)
    return url
}
