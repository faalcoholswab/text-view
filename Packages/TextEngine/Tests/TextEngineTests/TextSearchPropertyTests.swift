import Foundation
import XCTest
@testable import TextEngine

final class TextSearchPropertyTests: XCTestCase {
    func testSmallSearchIsGreedyNonoverlappingAcrossEveryChunkSize() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        let queries = propertyWords(["a", "b"], through: 2).dropFirst()
        for input in propertyWords(["A", "b"], through: 4) {
            try Data(input.joined().utf8).write(to: url)
            for query in queries {
                var expected: [UInt64] = []
                var i = 0
                while i + query.count <= input.count {
                    if input[i..<(i + query.count)].map({ $0.lowercased() }) == query {
                        expected.append(UInt64(i))
                        i += query.count
                    } else {
                        i += 1
                    }
                }
                for chunk in 1...max(1, input.count) {
                    let result = try await TextSearchEngine.search(
                        fileURL: url, query: query.joined(), encodingOverride: .utf8, chunkSize: chunk
                    )
                    XCTAssertEqual(result.matches.map(\.byteOffset), expected, "\(input), \(query), chunk \(chunk)")
                    XCTAssertFalse(result.isTruncated)
                }
            }
        }
    }

    func testNormalizedMatchUnitsKeepTheirOriginalByteAndLineCoordinates() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        let families: [(query: String, matching: [String], notMatching: [String])] = [
            ("가", ["가", "\u{1100}\u{1161}"], ["각", "가\u{11A8}", "\u{1100}\u{1161}\u{11A8}"]),
            ("각", ["각", "가\u{11A8}", "\u{1100}\u{1161}\u{11A8}"], ["가", "각\u{0301}"]),
            ("漢", ["漢"], ["漢\u{0301}", "一"]),
            ("ạ\u{0301}", ["A\u{0301}\u{0323}", "Ạ\u{0301}"], ["A\u{0301}", "ạ"]),
            ("σ", ["Σ", "σ", "ς"], ["σ\u{0301}", "s"]),
            ("s", ["s", "S"], ["ß", "s\u{0301}"]),
            ("ss", ["ß", "sS", "SS"], ["s", "ß\u{0301}"]),
        ]
        let malformed: [[UInt8]] = [[0xFF], [0xF0, 0x90, 0x80], [0xED, 0xA0, 0x80], [0xEF, 0xBF, 0xBD], []]
        for trial in 0..<70 {
            var rng = PropertySeed(0x5EA2 + UInt64(trial))
            try await propertyCheck(rng) {
                let f = families[trial % families.count]
                var bytes: [UInt8] = rng.pick([[], [0xEF, 0xBB, 0xBF]])
                var expected: [(UInt64, Int)] = []
                for line in 1...rng.int(3...11) {
                    if line > 1 { bytes += rng.pick([[0x0A], [0x0D], [0x0D, 0x0A], [0xE2, 0x80, 0xA8], [0xE2, 0x80, 0xA9]]) }
                    bytes += rng.pick(malformed)
                    bytes += Array(rng.pick(["|", "😀", "\u{0600}", "\u{1100}|"]).utf8)
                    let matches = rng.pick([true, false])
                    if matches { expected.append((UInt64(bytes.count), line)) }
                    bytes += Array(rng.pick(matches ? f.matching : f.notMatching).utf8)
                }
                try Data(bytes).write(to: url)
                for chunk in [1, rng.int(2...13), bytes.count + 1] {
                    let result = try await TextSearchEngine.search(
                        fileURL: url, query: f.query, encodingOverride: .utf8, chunkSize: chunk
                    )
                    XCTAssertEqual(result.matches.map(\.byteOffset), expected.map(\.0), "\(rng), chunk \(chunk)")
                    XCTAssertEqual(result.matches.map(\.lineNumber), expected.map(\.1), "\(rng), chunk \(chunk)")
                    XCTAssertFalse(result.isTruncated, "\(rng), chunk \(chunk)")
                }
            }
        }
    }

    func testSearchChecksPermissionBeforeScanningEveryChunk() async throws {
        enum Stop: Error { case denied }
        actor Gate {
            let stop: Int
            var calls = 0
            init(stop: Int) { self.stop = stop }
            func enter() throws {
                calls += 1
                if calls == stop { throw Stop.denied }
            }
        }
        final class Scans: @unchecked Sendable {
            private let lock = NSLock()
            private var scans: [Range<UInt64>] = []
            func record(_ range: Range<UInt64>) { lock.withLock { scans.append(range) } }
            func read() -> [Range<UInt64>] { lock.withLock { scans } }
        }
        let url = try propertyDirectory().appendingPathComponent("source")
        for size in 1...4 {
            for count in 1...4 {
                try Data(repeating: 0x41, count: size * count).write(to: url)
                for stop in 1...(count + 1) {
                    let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: size)
                    let gate = Gate(stop: stop)
                    let scanned = Scans()
                    let label = "chunk \(size), count \(count), stop \(stop)"
                    do {
                        _ = try await TextSearchEngine.search(
                            loader, query: "unmatched", limit: 1,
                            beforeChunk: { try await gate.enter() }, didScanChunk: { scanned.record($0) }
                        )
                        XCTAssertEqual(stop, count + 1, label)
                    } catch Stop.denied {
                        XCTAssertLessThanOrEqual(stop, count, label)
                    }
                    await loader.close()
                    let expected = (0..<min(stop - 1, count)).map { UInt64($0 * size)..<UInt64(($0 + 1) * size) }
                    XCTAssertEqual(scanned.read(), expected, label)
                    let calls = await gate.calls
                    XCTAssertEqual(calls, min(stop, count), label)
                }
            }
        }
    }
}
