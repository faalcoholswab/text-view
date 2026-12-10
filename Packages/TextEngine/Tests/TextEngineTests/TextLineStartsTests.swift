import Foundation
import XCTest
@testable import TextEngine

final class TextLineStartsTests: XCTestCase {
    func testUTF8MultibyteCRLFAnchorsComeFromOpenSnapshotAndSurviveCacheHit() async throws {
        let text = "한😀\r\n나\nZ\n"
        let bytes = [0xEF, 0xBB, 0xBF] + Array(text.utf8)
        let url = try temporaryFile(Data(bytes))
        let loader = try FileTextChunkLoader(fileURL: url, cache: TextChunkCache())
        try Data(repeating: 0x58, count: bytes.count).write(to: url, options: .atomic)

        let chunk = try await loader.chunk(at: 0)
        XCTAssertEqual(chunk.text, text)
        assertStarts(chunk, bytes: [3, 12, 16])
        let cached = try await loader.chunk(at: 0)
        XCTAssertEqual(cached.lineStarts, chunk.lineStarts)
    }

    func testMalformedUTF8AndCP949LeaveFollowingLFIntact() async throws {
        let cases: [(TextEncodingKind, [UInt8], String, [UInt64])] = [
            (.utf8, [0x61, 0xE2, 0x82, 0x0A, 0x62], "a\u{FFFD}\nb", [0, 4]),
            (.cp949, [0xC7, 0xD1, 0x0A, 0xC6, 0x0A, 0x8C, 0x63, 0x0A, 0x5A],
             "한\n\u{FFFD}\n똠\nZ", [0, 3, 5, 8]),
        ]
        for (encoding, bytes, expected, starts) in cases {
            let url = try temporaryFile(Data(bytes))
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: encoding)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.text, expected)
            assertStarts(chunk, bytes: starts)
        }
    }

    func testUTF16AndUTF32OnlyCountAlignedLFUnitsInBothByteOrders() async throws {
        // The first scalar contains a 0x0A byte but is not an LF.
        let text = "\u{0A41}😀\nB\n"
        let cases: [(String.Encoding, [UInt8], [UInt64])] = [
            (.utf16LittleEndian, [0xFF, 0xFE], [2, 10]),
            (.utf16BigEndian, [0xFE, 0xFF], [2, 10]),
            (.utf32LittleEndian, [0xFF, 0xFE, 0, 0], [4, 16]),
            (.utf32BigEndian, [0, 0, 0xFE, 0xFF], [4, 16]),
        ]
        for (encoding, bom, starts) in cases {
            let data = try XCTUnwrap(text.data(using: encoding))
            let url = try temporaryFile(Data(bom) + data)
            let loader = try FileTextChunkLoader(fileURL: url)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.text, text)
            assertStarts(chunk, bytes: starts)
        }
    }

    func testEmptyAndUnbrokenChunksStillHaveAnInitialAnchor() async throws {
        for text in ["", "한😀"] {
            let url = try temporaryFile(Data(text.utf8))
            let loader = try FileTextChunkLoader(fileURL: url)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.text, text)
            assertStarts(chunk, bytes: [0])
        }
    }

    func testSequentialReadsOmitLineStartsOnlyForUncachedChunks() async throws {
        let bytes = [0xEF, 0xBB, 0xBF] + Array("a\n한b\r\nc".utf8)
        let url = try temporaryFile(Data(bytes))
        let caches: [TextChunkCache?] = [nil, TextChunkCache()]
        for cache in caches {
            let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 6, cache: cache)
            let initial = try await loader.chunk(at: 0, includeLineStarts: false)
            let indexed = try await loader.chunk(at: 0)
            XCTAssertEqual(initial.byteRange, indexed.byteRange)
            XCTAssertEqual(initial.text, indexed.text)
            XCTAssertEqual(initial.lineStarts.map(\.byteOffset), cache == nil ? [] : [3, 5])
            XCTAssertEqual(indexed.lineStarts.map(\.byteOffset), [3, 5])

            let read = try await loader.chunk(after: initial, mappingOffsets: true, includeLineStarts: false)
            let next = try XCTUnwrap(read)
            XCTAssertEqual(next.chunk.byteRange, 9..<12)
            XCTAssertEqual(next.offsets, [9, 10, 11])
            XCTAssertEqual(next.chunk.lineStarts.map(\.byteOffset), cache == nil ? [] : [9, 11])

            let sourceRead = try await loader.chunkWithSourceBytes(after: initial, includeLineStarts: false)
            let source = try XCTUnwrap(sourceRead)
            XCTAssertEqual(source.chunk.byteRange, next.chunk.byteRange)
            XCTAssertEqual(Array(source.sourceBytes), Array(bytes[9...]))
            XCTAssertTrue(source.chunk.lineStarts.isEmpty)

            let indexedNext = try await loader.chunk(after: indexed)
            XCTAssertEqual(indexedNext?.lineStarts.map(\.byteOffset), [9, 11])
        }
    }

    func testEveryAnchorCanResumeItsTextAcrossMultipleChunks() async throws {
        let text = "한\n😀x\nsé\n끝\n둘\n셋"
        let bytes = Array(text.utf8)
        let url = try temporaryFile(Data(bytes))
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 8)
        var next: TextChunk? = try await loader.chunk(at: 0)
        var count = 0
        while let chunk = next {
            count += 1
            let lower = Int(chunk.byteRange.lowerBound)
            let upper = Int(chunk.byteRange.upperBound)
            let rawStarts = [lower] + (lower..<upper).filter { bytes[$0] == 0x0A && $0 + 1 < upper }.map { $0 + 1 }
            assertStarts(chunk, bytes: rawStarts.map { UInt64($0) })
            for start in chunk.lineStarts {
                XCTAssertTrue(chunk.byteRange.contains(start.byteOffset))
                let offset = Int(start.byteOffset)
                let rawInsideChunk = bytes[offset..<upper].prefix { $0 != 0x0A }
                let visible = chunk.text.utf16.dropFirst(start.utf16Offset).prefix { $0 != 0x0A }
                XCTAssertEqual(String(decoding: visible, as: UTF16.self), String(decoding: rawInsideChunk, as: UTF8.self))

                let resumed = try await loader.chunk(at: start.byteOffset)
                XCTAssertEqual(resumed.byteRange.lowerBound, start.byteOffset)
                let resumedLine = resumed.text.utf8.prefix { $0 != 0x0A }
                let rawLine = bytes[offset...].prefix { $0 != 0x0A }
                XCTAssertEqual(String(decoding: resumedLine, as: UTF8.self), String(decoding: rawLine, as: UTF8.self))
            }
            next = try await loader.chunk(after: chunk)
        }
        XCTAssertGreaterThan(count, 1)
    }

    func testStandaloneCRAndMixedBreaksProduceOneAnchorPerLine() async throws {
        let cases: [(String, [UInt8], [UInt64])] = [
            ("a\rb\rc", [], [0, 2, 4]),
            ("a\r\nb\rc\nd", [], [0, 3, 5, 7]),
            ("가\r나", [], [0, 4]),
        ]
        for (text, bom, starts) in cases {
            let url = try temporaryFile(Data(bom + Array(text.utf8)))
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.text, text)
            assertStarts(chunk, bytes: starts)
        }
        let utf16 = try XCTUnwrap("a\rb\r\nc".data(using: .utf16LittleEndian))
        let url = try temporaryFile(Data([0xFF, 0xFE]) + utf16)
        let chunk = try await FileTextChunkLoader(fileURL: url).chunk(at: 0)
        XCTAssertEqual(chunk.text, "a\rb\r\nc")
        assertStarts(chunk, bytes: [2, 6, 12])
    }

    private func assertStarts(
        _ chunk: TextChunk, bytes: [UInt64], file: StaticString = #filePath, line: UInt = #line
    ) {
        let units = Array(chunk.text.utf16)
        let breaks = units.indices.filter {
            units[$0] == 0x0A || (units[$0] == 0x0D && !($0 + 1 < units.count && units[$0 + 1] == 0x0A))
        }
        let decodedStarts = [0] + breaks.filter { $0 + 1 < units.count }.map { $0 + 1 }
        XCTAssertEqual(chunk.lineStarts.map(\.byteOffset), bytes, file: file, line: line)
        XCTAssertEqual(chunk.lineStarts.map(\.utf16Offset), decodedStarts, file: file, line: line)
    }

    private func temporaryFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}
