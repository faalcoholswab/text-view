import Foundation
import XCTest
@testable import TextEngine

final class TextChunkLoaderTests: XCTestCase {
    func testUTF8ChunkBacksOffSplitScalarAndSeekAlignsBackward() async throws {
        let url = try temporaryFile(Array("a😀한b".utf8))
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 3)
        let first = try await loader.chunk(at: 0)
        XCTAssertEqual(first.text, "a")
        XCTAssertEqual(first.byteRange, 0..<1)
        let split = try await loader.chunk(at: 3)
        XCTAssertEqual(split.text, "😀")
        XCTAssertEqual(split.byteRange, 1..<5)
        let after = try await loader.chunk(after: first)
        XCTAssertEqual(after, split)
        let before = try await loader.chunk(before: split)
        XCTAssertEqual(before, first)
        let clamped = try await loader.chunk(at: UInt64.max)
        XCTAssertEqual(clamped.text, "b")
    }

    func testUTF16ChunkDoesNotSplitSurrogatePair() async throws {
        // UTF-16LE BOM, A, U+1F600 (D83D DE00), B.
        let url = try temporaryFile([0xFF, 0xFE, 0x41, 0, 0x3D, 0xD8, 0, 0xDE, 0x42, 0])
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 4)
        let first = try await loader.chunk(at: 0)
        XCTAssertEqual(first.byteRange, 2..<4)
        XCTAssertEqual(first.text, "A")
        let fromLowSurrogate = try await loader.chunk(at: 7)
        XCTAssertEqual(fromLowSurrogate.byteRange, 4..<8)
        XCTAssertEqual(fromLowSurrogate.text, "😀")
        let next = try await loader.chunk(after: first)
        XCTAssertEqual(next, fromLowSurrogate)
        let previous = try await loader.chunk(before: fromLowSurrogate)
        XCTAssertEqual(previous, first)
    }

    func testUTF32ChunkAlignmentAndLossyEOFTail() async throws {
        let url = try temporaryFile([0, 0, 0xFE, 0xFF, 0, 0, 0, 0x41, 0, 1, 0xF6, 0, 0, 0])
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 5)
        let first = try await loader.chunk(at: 0)
        XCTAssertEqual(first.byteRange, 4..<8)
        let second = try await loader.chunk(at: 10)
        XCTAssertEqual(second.byteRange, 8..<12)
        XCTAssertEqual(second.text, "😀")
        let tail = try await loader.chunk(after: second)
        XCTAssertEqual(tail?.byteRange, 12..<14)
        XCTAssertEqual(tail?.text, "\u{FFFD}")
    }

    func testUTF8AndUTF16MalformedEOFTailsAreLossy() async throws {
        let cases: [([UInt8], String)] = [
            ([0xEF, 0xBB, 0xBF, 0x61, 0xE2, 0x82], "a\u{FFFD}"),
            ([0xFE, 0xFF, 0, 0x41, 0xD8, 0x3D, 0], "A\u{FFFD}\u{FFFD}"),
        ]
        for (bytes, expected) in cases {
            let url = try temporaryFile(bytes)
            let loader = try FileTextChunkLoader(fileURL: url)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.byteRange.upperBound, UInt64(bytes.count))
            XCTAssertEqual(chunk.text, expected)
        }
    }

    func testEUCAndCP949DecodeIncludingUHCExtensions() async throws {
        // Python euc_kr and cp949 fixtures, respectively.
        let cases: [([UInt8], String)] = [
            ([0xC7, 0xD1, 0xB1, 0xDB, 0x20, 0xB0, 0xA1, 0xB3, 0xAA, 0xB4, 0xD9], "한글 가나다"),
            ([0x8C, 0x63, 0xC1, 0x64], "똠햏"),
        ]
        for (bytes, expected) in cases {
            let url = try temporaryFile(bytes)
            let loader = try FileTextChunkLoader(fileURL: url)
            let detection = await loader.detection
            XCTAssertEqual(detection.encoding, .cp949)
            XCTAssertEqual(detection.basis, .heuristic)
            let chunk = try await loader.chunk(at: 0)
            XCTAssertEqual(chunk.text, expected)
        }
    }

    func testCP949TreatsASCIILetterTrailsAsPartOfTheirScalar() async throws {
        let url = try temporaryFile([0x41, 0x8C, 0x63, 0xC1, 0x64, 0x5A])
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 2)
        let first = try await loader.chunk(at: 0)
        XCTAssertEqual(first.text, "A")
        XCTAssertEqual(first.byteRange, 0..<1)
        let trail = try await loader.chunk(at: 2)
        XCTAssertEqual(trail.byteRange, 1..<3)
        XCTAssertEqual(trail.text, "똠")
        let next = try await loader.chunk(after: trail)
        XCTAssertEqual(next?.byteRange, 3..<5)
        XCTAssertEqual(next?.text, "햏")
    }

    func testCP949SeekFindsBoundaryInRunWithoutASCIIAnchors() async throws {
        // Both bytes of "한" can lead, so a small window cannot infer the phase.
        let pair: [UInt8] = [0xC7, 0xD1]
        let bytes: [UInt8] = Array(repeating: pair, count: 10_000).flatMap { $0 }
        let loader = try FileTextChunkLoader(fileURL: temporaryFile(bytes), chunkSize: 7)
        let far = try await loader.chunk(at: 15_001)
        XCTAssertEqual(far.byteRange, 15_000..<15_006)
        XCTAssertEqual(far.text, "한한한")
        let back = try await loader.chunk(at: 8_203)
        XCTAssertEqual(back.byteRange.lowerBound, 8_202)
    }

    func testCP949FallbackReplacesInvalidBytesAndTruncatedLead() async throws {
        let url = try temporaryFile([0x41, 0xFF, 0xC7, 0xD1, 0x81])
        let loader = try FileTextChunkLoader(fileURL: url)
        let detection = await loader.detection
        XCTAssertEqual(detection.basis, .fallback)
        let chunk = try await loader.chunk(at: 0)
        XCTAssertEqual(chunk.text, "A\u{FFFD}한\u{FFFD}")
    }

    func testInvalidCP949PairsPreserveFollowingASCIIRegardlessOfChunkSize() async throws {
        let bytes: [UInt8] = [0xC6, 0x53, 0x5A, 0xC6, 0x7A, 0xC7, 0x41, 0xC6, 0x52]
        let url = try temporaryFile(bytes)
        for size in [1, FileTextChunkLoader.defaultChunkSize] {
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .cp949, chunkSize: size)
            let detection = await loader.detection
            XCTAssertEqual(detection.basis, .override)
            var chunk = try await loader.chunk(at: 0)
            var text = chunk.text
            while let next = try await loader.chunk(after: chunk) {
                XCTAssertEqual(next.byteRange.lowerBound, chunk.byteRange.upperBound)
                text += next.text
                chunk = next
            }
            XCTAssertEqual(chunk.byteRange.upperBound, UInt64(bytes.count))
            XCTAssertEqual(text, "\u{FFFD}SZ\u{FFFD}z\u{FFFD}A힣")
        }
    }

    func testColdCP949SeekUsesOnlyBoundedWindowAndRecoversPhase() async throws {
        // 81 FD is "괒" in CP949, while the reverse is structurally invalid.
        let repetitions = 2 * 1024 * 1024
        var bytes: [UInt8] = []
        bytes.reserveCapacity(2 * repetitions)
        for _ in 0..<repetitions { bytes.append(contentsOf: [0x81, 0xFD]) }
        let loader = try FileTextChunkLoader(fileURL: temporaryFile(bytes), chunkSize: 4096)
        let offset = UInt64(bytes.count - 8192)
        let before = await loader.bytesRead
        let chunk = try await loader.chunk(at: offset)
        let after = await loader.bytesRead
        XCTAssertEqual(chunk.byteRange, offset..<(offset + 4096))
        XCTAssertEqual(chunk.text, String(repeating: "괒", count: 2048))
        XCTAssertLessThanOrEqual(after - before, 128 * 1024 + 4096 + 3)
    }

    func testOversizedChunkRequestIsClampedOnSparseFile() async throws {
        let url = try temporaryFile([0x61])
        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        try writer.truncate(atOffset: 3 * 1024 * 1024)

        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: Int.max)
        let chunk = try await loader.chunk(at: 0)
        XCTAssertEqual(chunk.byteRange, 0..<(1024 * 1024))
        XCTAssertLessThan(chunk.byteRange.upperBound, loader.fileSize)
    }

    func testProvenSequentialCheckpointWinsOverCachedColdCP949Guess() async throws {
        // C7 D1 ("한") is valid in both phases, with no byte below 0x41 to anchor a cold seek.
        let pair: [UInt8] = [0xC7, 0xD1]
        let bytes: [UInt8] = Array(repeating: pair, count: 70_000).flatMap { $0 }
        let loader = try FileTextChunkLoader(fileURL: temporaryFile(bytes), chunkSize: 4096, cache: TextChunkCache())
        let guessed = try await loader.chunk(at: 131_072)
        XCTAssertEqual(guessed.byteRange, 131_071..<135_167)
        let cached = try await loader.chunk(at: 131_072)
        XCTAssertEqual(cached, guessed)

        let first = try await loader.chunk(at: 0)
        let second = try await loader.chunk(after: first)
        XCTAssertEqual(second?.byteRange, 4096..<8192)

        let recovered = try await loader.chunk(at: 135_168)
        XCTAssertEqual(recovered.byteRange, 135_168..<139_264)
        XCTAssertEqual(recovered.text, String(repeating: "한", count: 2048))
    }

    func testCP949ProbeUsesNearbyProvenCheckpointWithoutReadingFullWindow() async throws {
        let pair: [UInt8] = [0xC7, 0xD1]
        let bytes = Array(repeating: pair, count: 110_000).flatMap { $0 }
        let loader = try FileTextChunkLoader(fileURL: temporaryFile(bytes), encodingOverride: .cp949, chunkSize: 65_536)
        var chunk = try await loader.chunk(at: 0)
        for _ in 0..<2 {
            let next = try await loader.chunk(after: chunk)
            chunk = try XCTUnwrap(next)
        }

        let checkpoint = chunk.byteRange.upperBound
        let before = await loader.bytesRead
        let sought = try await loader.chunk(at: checkpoint + 1)
        let after = await loader.bytesRead
        XCTAssertEqual(sought.byteRange, checkpoint..<UInt64(bytes.count))
        XCTAssertEqual(sought.text, String(repeating: "한", count: (bytes.count - Int(checkpoint)) / 2))
        XCTAssertLessThanOrEqual(after - before, 4_096 + UInt64(sought.byteRange.count))
    }

    func testLargeFileTraversalIsGapFreeInBothDirections() async throws {
        let text = String(repeating: "L 한글 😀\n", count: 15_500)
        let bytes = Array(text.utf8)
        let url = try temporaryFile([0xEF, 0xBB, 0xBF] + bytes)
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 2053)
        let content = await loader.contentRange
        XCTAssertEqual(content, 3..<(3 + UInt64(bytes.count)))
        var current = try await loader.chunk(at: 0)
        var forward = [current.text]
        while let next = try await loader.chunk(after: current) {
            XCTAssertEqual(next.byteRange.lowerBound, current.byteRange.upperBound)
            current = next
            forward.append(current.text)
        }
        XCTAssertEqual(current.byteRange.upperBound, content.upperBound)
        XCTAssertEqual(forward.joined(), text)
        XCTAssertGreaterThan(forward.count, 3)

        var backward = [current.text]
        while let previous = try await loader.chunk(before: current) {
            XCTAssertEqual(previous.byteRange.upperBound, current.byteRange.lowerBound)
            current = previous
            backward.append(current.text)
        }
        XCTAssertEqual(current.byteRange.lowerBound, content.lowerBound)
        XCTAssertEqual(backward.reversed().joined(), text)
    }

    func testChunkEndingAtLineStartEndsExactlyThere() async throws {
        // BOM, then "한글\n" (7 bytes) and "😀b\n" (6 bytes); the second line starts at byte 10.
        let url = try temporaryFile([0xEF, 0xBB, 0xBF] + Array("한글\n😀b\n".utf8))
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 5)
        let found = try await loader.chunk(endingAt: 10)
        let line = try XCTUnwrap(found)
        XCTAssertEqual(line.byteRange, 6..<10)
        XCTAssertEqual(line.text, "글\n")
        let earlier = try await loader.chunk(before: line)
        XCTAssertEqual(earlier?.byteRange, 3..<6)
        XCTAssertEqual(earlier?.text, "한")
        let atStart = try await loader.chunk(endingAt: 3)
        XCTAssertNil(atStart)
        do {
            _ = try await loader.chunk(endingAt: 17)
            XCTFail("An end past EOF must be rejected")
        } catch let error as TextLoadingError {
            XCTAssertEqual(error, .readFailed)
        }
    }

    func testPreservedParagraphSeekMatchesDecodedChunks() async throws {
        let text = "한\nA\rB\r\nC\u{0085}D\u{2028}E\u{2029}F😀\r"
        let unicode: [(TextEncodingKind, String.Encoding, [UInt8])] = [
            (.utf8, .utf8, [0xEF, 0xBB, 0xBF]),
            (.utf16LE, .utf16LittleEndian, [0xFF, 0xFE]),
            (.utf16BE, .utf16BigEndian, [0xFE, 0xFF]),
            (.utf32LE, .utf32LittleEndian, [0xFF, 0xFE, 0, 0]),
            (.utf32BE, .utf32BigEndian, [0, 0, 0xFE, 0xFF]),
        ]
        var fixtures = try unicode.map { kind, encoding, bom in
            (kind, bom + Array(try XCTUnwrap(text.data(using: encoding))))
        }
        fixtures += [
            (.utf8, [0xFF, 0x0A, 0xA9, 0xE2, 0x80]),
            (.windows1252, [0x41, 0x85, 0x0A, 0x0D, 0x0A, 0x0D, 0x42]),
            (.cp949, [0x8C, 0x63, 0xC1, 0x64, 0x0D, 0x0A, 0xC7, 0x0D, 0x41, 0x81]),
        ]
        for (encoding, bytes) in fixtures {
            let url = try temporaryFile(bytes)
            for size in [1, FileTextChunkLoader.defaultChunkSize] {
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: encoding, chunkSize: size)
                let start = await loader.contentRange.lowerBound
                for position in start...loader.fileSize {
                    let previous = try await loader.chunk(endingAt: position)?.text.utf16.last
                    let begins: Bool
                    switch previous {
                    case nil, 0x0A?, 0x2029?: begins = true
                    case 0x0D?: begins = try await loader.chunk(startingAt: position)?.text.utf16.first != 0x0A
                    default: begins = false
                    }
                    let before = await loader.bytesRead
                    let seek = try await TextDisplayStream.open(loader: loader, reflow: .preserve, at: position)
                    XCTAssertEqual(seek.beginsParagraph, begins, "\(encoding), chunk size \(size), byte \(position)")
                    if encoding == .utf8 {
                        let after = await loader.bytesRead
                        XCTAssertLessThanOrEqual(after - before, 4)
                    }
                }
            }
        }
    }

    func testChunkStartingAtKeepsPhaseOfLongCP949RunWithoutLineBreaks() async throws {
        let bytes = [UInt8](repeating: 0xB0, count: 300_000)
        let url = try temporaryFile(bytes)
        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .cp949, chunkSize: 32 * 1024)
        let first = try await loader.chunk(at: 200_000)
        let following = try await loader.chunk(after: first)
        let boundary = try XCTUnwrap(following).byteRange.upperBound
        let reseek = try await loader.chunk(at: boundary)
        XCTAssertEqual(reseek.byteRange.lowerBound, boundary - 1, "A re-seek here picks the other phase")

        let found = try await loader.chunk(startingAt: boundary)
        let next = try XCTUnwrap(found)
        XCTAssertEqual(next.byteRange.lowerBound, boundary)
        XCTAssertEqual(next.text, try TextDecoder.decode(bytes[Int(boundary)..<Int(next.byteRange.upperBound)], as: .cp949))
        let atEnd = try await loader.chunk(startingAt: 300_000)
        XCTAssertNil(atEnd)
    }

    func testOverrideAndCloseInvalidateFileCache() async throws {
        let cache = TextChunkCache()
        let url = try temporaryFile([0x41, 0x42, 0x43, 0x44])
        let loader = try FileTextChunkLoader(fileURL: url, cache: cache)
        let detected = await loader.encoding
        XCTAssertEqual(detected, .utf8)
        _ = try await loader.chunk(at: 0)
        XCTAssertGreaterThan(cache.currentCost, 0)

        try await loader.setEncodingOverride(.utf16LE)
        XCTAssertEqual(cache.currentCost, 0)
        let override = await loader.detection
        XCTAssertEqual(override.basis, .override)
        let decoded = try await loader.chunk(at: 0)
        XCTAssertEqual(decoded.text, "\u{4241}\u{4443}")

        try await loader.setEncodingOverride(nil)
        XCTAssertEqual(cache.currentCost, 0)
        let redetected = await loader.encoding
        XCTAssertEqual(redetected, .utf8)
        _ = try await loader.chunk(at: 0)
        await loader.close()
        XCTAssertEqual(cache.currentCost, 0)
        do {
            _ = try await loader.chunk(at: 0)
            XCTFail("A closed handle must not be read")
        } catch let error as TextLoadingError {
            XCTAssertEqual(error, .fileUnavailable)
        }
    }

    func testReopenAfterSameSizeReplacementDoesNotReuseOldSnapshot() async throws {
        let url = try temporaryFile(Array("old".utf8))
        let cache = TextChunkCache()
        let old = try FileTextChunkLoader(fileURL: url, cache: cache)
        let oldChunk = try await old.chunk(at: 0)
        XCTAssertEqual(oldChunk.text, "old")
        try Data("new".utf8).write(to: url, options: .atomic)
        let reopened = try FileTextChunkLoader(fileURL: url, cache: cache)
        let newChunk = try await reopened.chunk(at: 0)
        XCTAssertEqual(old.fileSize, reopened.fileSize)
        XCTAssertEqual(newChunk.text, "new")
        func cost(_ chunk: TextChunk) -> Int {
            chunk.text.utf8.count + chunk.lineStarts.capacity * MemoryLayout<TextLineStart>.stride
        }
        XCTAssertEqual(cache.currentCost, cost(oldChunk) + cost(newChunk))
        await old.close()
        XCTAssertEqual(cache.currentCost, cost(newChunk))
        await reopened.close()
        XCTAssertEqual(cache.currentCost, 0)
    }

    func testForwardCacheHitDoesNotReadPayload() async throws {
        let url = try temporaryFile(Array("abcdef".utf8))
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 2, cache: TextChunkCache())
        let first = try await loader.chunk(at: 0)
        let second = try await loader.chunk(after: first)
        XCTAssertEqual(second?.text, "cd")
        let before = await loader.bytesRead
        let cached = try await loader.chunk(after: first)
        let after = await loader.bytesRead
        XCTAssertEqual(cached, second)
        XCTAssertEqual(after, before)
    }

    func testEmptyFileHasOneEmptyChunkAndNoAdjacentChunks() async throws {
        let loader = try FileTextChunkLoader(fileURL: temporaryFile([]))
        let chunk = try await loader.chunk(at: 100)
        XCTAssertEqual(chunk.byteRange, 0..<0)
        XCTAssertEqual(chunk.text, "")
        let previous = try await loader.chunk(before: chunk)
        let next = try await loader.chunk(after: chunk)
        XCTAssertNil(previous)
        XCTAssertNil(next)
    }

    func testCancelledTaskCannotReadEvenWithACachedChunk() async throws {
        let loader = try FileTextChunkLoader(fileURL: temporaryFile([0x61]), cache: TextChunkCache())
        _ = try await loader.chunk(at: 0)
        let task = Task {
            withUnsafeCurrentTask { task in
                if let task { task.cancel() }
            }
            return try await loader.chunk(at: 0)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled task must not return a chunk")
        } catch is CancellationError {}
    }

    private func temporaryFile(_ bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(bytes).write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}
