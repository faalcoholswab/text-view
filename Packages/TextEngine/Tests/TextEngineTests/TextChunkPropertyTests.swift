import Foundation
import XCTest
@testable import TextEngine

final class TextChunkPropertyTests: XCTestCase {
    func testMixedUnicodeSearchMatchesSingleChunkAcrossByteSplits() async throws {
        try await withMixedUnicodeFiles { url, encoding, text, label in
            let sample = String(text.dropFirst(12).drop(while: \.isWhitespace).prefix(4))
            for (query, limit) in [(sample, 500), ("ssfi", 1)] {
                let reference = try await TextSearchEngine.search(
                    fileURL: url, query: query, encodingOverride: encoding, maxResults: limit, chunkSize: 1 << 20
                )
                XCTAssertFalse(reference.matches.isEmpty, label)
                for size in 1...11 {
                    let result = try await TextSearchEngine.search(
                        fileURL: url, query: query, encodingOverride: encoding, maxResults: limit, chunkSize: size
                    )
                    XCTAssertEqual(result, reference, "\(label), query \(query.debugDescription), chunk \(size)")
                }
            }
        }
    }

    func testMixedUnicodeTraversalPreservesTextInBothDirections() async throws {
        try await withMixedUnicodeFiles { url, encoding, text, label in
            for size in 1...11 {
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: encoding, chunkSize: size)
                let context = "\(label), chunk \(size)"
                var current = try await loader.chunk(at: 0)
                var forward = current.text
                while let next = try await loader.chunk(after: current) {
                    guard next.byteRange.upperBound > current.byteRange.upperBound else {
                        return XCTFail("Forward traversal stalled: \(context)")
                    }
                    forward += next.text
                    current = next
                }
                XCTAssertEqual(Array(forward.utf8), Array(text.utf8), context)

                var backward = current.text
                while let previous = try await loader.chunk(before: current) {
                    guard previous.byteRange.lowerBound < current.byteRange.lowerBound else {
                        return XCTFail("Backward traversal stalled: \(context)")
                    }
                    backward = previous.text + backward
                    current = previous
                }
                await loader.close()
                XCTAssertEqual(Array(backward.utf8), Array(text.utf8), context)
            }
        }
    }

    private func withMixedUnicodeFiles(
        _ check: (URL, TextEncodingKind, String, String) async throws -> Void
    ) async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        let alphabet = ["가", "각", "漢", "😀", "\r\n", "\n", "\r", "\u{2028}", "e\u{301}", "\u{1100}\u{1161}", "ßﬁ", "A"]
        let encodings: [(TextEncodingKind, String.Encoding)] = [
            (.utf8, .utf8), (.utf16LE, .utf16LittleEndian), (.utf16BE, .utf16BigEndian)
        ]
        for seed in UInt64(0)..<8 {
            var rng = PropertySeed(seed)
            let text = (0..<5).map { _ in alphabet.shuffled(using: &rng).joined() }.joined()
            for (encoding, format) in encodings {
                for bom in [false, true] {
                    let source = (bom ? "\u{FEFF}" : "") + text
                    try XCTUnwrap(source.data(using: format)).write(to: url)
                    try await check(url, encoding, text, "\(rng), \(encoding), BOM \(bom)")
                }
            }
        }
    }

    func testSmallUnicodeFilesHaveGapFreeScalarAlignedTraversalAndOffsets() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        for scalars in propertyWords(["A", "한", "😀"], through: 2) {
            for chunkSize in 1...5 {
                let bytes = Array(scalars.joined().utf8)
                let end = UInt64(bytes.count)
                try Data(bytes).write(to: url)
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: chunkSize)
                let label = "scalars \(scalars), chunk \(chunkSize)"
                var boundary: UInt64 = 0
                var starts: [UInt64] = []
                var offsets: [UInt64] = []
                for scalar in scalars {
                    starts.append(boundary)
                    offsets += Array(repeating: boundary, count: scalar.utf16.count)
                    boundary += UInt64(scalar.utf8.count)
                }
                var actual: [UInt64] = []
                var decoded = ""
                var next: TextChunk? = try await loader.chunk(at: 0)
                var cursor: UInt64 = 0
                for _ in 0...scalars.count {
                    guard let chunk = next else { break }
                    XCTAssertEqual(chunk.byteRange.lowerBound, cursor, label)
                    let range = Int(chunk.byteRange.lowerBound)..<Int(chunk.byteRange.upperBound)
                    actual += try chunk.utf16ByteOffsets(sourceBytes: Array(bytes[range]))
                    decoded += chunk.text
                    cursor = chunk.byteRange.upperBound
                    next = try await loader.chunk(after: chunk)
                }
                XCTAssertNil(next, label)
                XCTAssertEqual(actual, offsets, label)
                XCTAssertEqual(Array(decoded.utf8), bytes, label)
                XCTAssertEqual(cursor, end, label)
                var before = end
                for _ in 0..<scalars.count where before > 0 {
                    let result = try await loader.chunk(endingAt: before)
                    let chunk = try XCTUnwrap(result, label)
                    XCTAssertEqual(chunk.byteRange.upperBound, before, label)
                    XCTAssertTrue(starts.contains(chunk.byteRange.lowerBound), label)
                    XCTAssertEqual(Array(chunk.text.utf8), Array(bytes[Int(chunk.byteRange.lowerBound)..<Int(before)]), label)
                    before = chunk.byteRange.lowerBound
                }
                XCTAssertEqual(before, 0, label)
                for offset in 0..<end {
                    let chunk = try await loader.chunk(at: offset)
                    XCTAssertEqual(chunk.byteRange.lowerBound, starts.last { $0 <= offset }, label)
                }
                await loader.close()
            }
        }
    }

    func testExactAndBackwardColdCP949ReadsAgreeWithKnownPairPhase() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        for trial in 0..<16 {
            var rng = PropertySeed(0x9490 + UInt64(trial))
            try await propertyCheck(rng) {
                let prefix = rng.pick(["", "!"])
                let (pair, scalar) = rng.pick([([UInt8(0xB0), 0xA1], "가"), ([0xC7, 0xD1], "한")])
                let count = 65_536 + rng.int(16...48)
                try (Data(prefix.utf8) + Data(Array(repeating: pair, count: count).joined())).write(to: url)
                let origin = UInt64(prefix.utf8.count)
                let size = rng.int(2...15)
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .cp949, chunkSize: size)
                let end = origin + UInt64(2 * (count - rng.int(0...7)))
                let exact = try await loader.chunk(endingAt: end)
                let length = UInt64(size / 2 * 2)
                XCTAssertEqual(exact?.byteRange, (end - length)..<end, "\(rng)")
                XCTAssertEqual(exact?.text, String(repeating: scalar, count: size / 2), "\(rng)")
                await loader.close()

                let cold = try FileTextChunkLoader(fileURL: url, encodingOverride: .cp949, chunkSize: size)
                let seek = try await cold.chunk(at: end)
                let previous = try await cold.chunk(before: seek)
                let floor = seek.byteRange.lowerBound - (seek.byteRange.lowerBound - origin) % 2
                XCTAssertEqual(previous?.byteRange, (floor - length)..<floor, "\(rng)")
                XCTAssertEqual(previous?.text, String(repeating: scalar, count: size / 2), "\(rng)")
                await cold.close()
            }
        }
    }

    func testBackwardLegacyCheckpointIOStaysLocalAfterEndScan() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        let block = UInt64(FileTextChunkLoader.defaultChunkSize)
        for trial in 0..<3 {
            var rng = PropertySeed(0xB165 + UInt64(trial))
            try await propertyCheck(rng) {
                let size = block * UInt64(rng.int(262...278))
                try Data(repeating: 0xA4, count: Int(size)).write(to: url)
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .big5, chunkSize: Int(block))
                let tail = try await loader.chunk(endingAt: size)
                XCTAssertEqual(tail?.byteRange, (size - block)..<size, "\(rng)")
                let prior = await loader.bytesRead
                var end = block * UInt64(rng.int(6...15))
                for _ in 0..<4 {
                    let chunk = try await loader.chunk(endingAt: end)
                    XCTAssertEqual(chunk?.byteRange, (end - block)..<end, "\(rng)")
                    end -= block
                }
                let used = await loader.bytesRead - prior
                XCTAssertLessThanOrEqual(used, 16 * block, "\(rng)")
                await loader.close()
            }
        }
    }

    func testSameSizeReplacementsNeverAcceptOldSnapshotCursors() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        let cache = TextChunkCache()
        for trial in 0..<24 {
            var rng = PropertySeed(0xFA17 + UInt64(trial))
            try await propertyCheck(rng) {
                let scalar = rng.pick(["é", "한", "😀"])
                let count = rng.int(2...8)
                let size = scalar.utf8.count
                let oldText = String(repeating: "A", count: count * size)
                let newText = String(repeating: scalar, count: count)
                let chunkSize = rng.int(1...(size - 1))
                try Data(oldText.utf8).write(to: url, options: .atomic)
                let old = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: chunkSize, cache: cache)
                let oldChunk = try await old.chunk(at: 0)
                try Data(newText.utf8).write(to: url, options: .atomic)
                let new = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: chunkSize, cache: cache)
                let chunk = try await new.chunk(at: 0)
                XCTAssertEqual(chunk.byteRange, 0..<UInt64(size), "\(rng)")
                XCTAssertEqual(chunk.text, scalar, "\(rng)")
                do {
                    _ = try await new.chunk(after: oldChunk)
                    XCTFail("\(rng): accepted stale forward cursor")
                } catch TextLoadingError.readFailed {}
                do {
                    _ = try await new.chunk(before: oldChunk)
                    XCTFail("\(rng): accepted stale backward cursor")
                } catch TextLoadingError.readFailed {}
                let stillOld = try await old.chunk(after: oldChunk)
                XCTAssertEqual(stillOld?.text, String(repeating: "A", count: chunkSize), "\(rng)")
                await old.close()
                await new.close()
            }
        }
    }

    func testLRUAgainstEveryFiveOperationTraceAtThreeBudgets() {
        enum Op: CaseIterable { case putA, putB, readA, readB, removeA, clear }
        let a = URL(fileURLWithPath: "/property-a")
        let b = URL(fileURLWithPath: "/property-b")
        let keys = [a, b].map {
            TextChunkCache.Key(snapshotID: UUID(), url: $0, encoding: .utf8, span: .exact(0..<1))
        }
        let chunk = TextChunk(byteRange: 0..<1, text: "a", encoding: .utf8, lineStarts: [])
        for budget in 0...2 {
            for trace in propertyWords(Op.allCases, through: 5) {
                let cache = TextChunkCache(byteBudget: budget)
                var resident: [Int] = []
                for op in trace {
                    switch op {
                    case .putA, .putB:
                        let i = op == .putA ? 0 : 1
                        cache.insert(chunk, for: keys[i])
                        resident = Array((resident.filter { $0 != i } + [i]).suffix(budget))
                    case .readA, .readB:
                        let i = op == .readA ? 0 : 1
                        let found = resident.contains(i)
                        XCTAssertEqual(cache.chunk(for: keys[i]), found ? chunk : nil, "budget \(budget), \(trace)")
                        if found { resident = resident.filter { $0 != i } + [i] }
                    case .removeA:
                        cache.removeAll(forFile: a)
                        resident.removeAll { $0 == 0 }
                    case .clear:
                        cache.removeAll()
                        resident.removeAll()
                    }
                    XCTAssertEqual(cache.currentCost, resident.count, "budget \(budget), \(trace)")
                }
            }
        }
    }
}
