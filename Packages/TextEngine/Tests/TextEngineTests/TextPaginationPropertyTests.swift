import Foundation
import XCTest
@testable import TextEngine

final class TextPaginationPropertyTests: XCTestCase {
    private struct Fitter: TextPageFitting {
        var length = 1
        func pageLength(of text: String, beginsParagraph: Bool) throws -> Int { min(length, text.utf16.count) }
    }

    func testEverySmallContiguousPartitionAndLookupWithAnExplicitContentStart() throws {
        for size in UInt64(0)...5 {
            let fingerprint = propertyFingerprint(size)
            for start in 0...size {
                let interior = start < size ? Int(size - start - 1) : 0
                for cuts in 0..<(1 << interior) {
                    var boundaries = [start]
                    for i in 0..<interior where cuts & (1 << i) != 0 { boundaries.append(start + UInt64(i) + 1) }
                    if start < size { boundaries.append(size) }
                    var index = TextPaginationIndex(fingerprint: fingerprint, fileSize: size, contentStartByteOffset: start)
                    var ranges: [Range<UInt64>] = []
                    for (lower, upper) in zip(boundaries, boundaries.dropFirst()) {
                        let before = index
                        index.append(startByteOffset: lower, endByteOffset: lower)
                        index.append(startByteOffset: lower, endByteOffset: size + 1)
                        index.append(startByteOffset: lower + 1, endByteOffset: upper)
                        XCTAssertEqual(index, before, "invalid append: \(boundaries)")
                        index.markComplete()
                        XCTAssertFalse(index.isComplete, "completed before EOF: \(boundaries)")
                        index.append(startByteOffset: lower, endByteOffset: upper)
                        ranges.append(lower..<upper)
                    }
                    index.markComplete()
                    XCTAssertTrue(index.isComplete, "\(boundaries)")
                    XCTAssertEqual(index.pages.map { $0.startByteOffset..<$0.endByteOffset }, ranges, "\(boundaries)")
                    XCTAssertEqual(TextPaginationIndex(decoding: index.encoded(), expecting: fingerprint), index, "\(boundaries)")
                    for byte in 0...(size + 1) {
                        let expected = ranges.firstIndex { $0.contains(byte) }
                            ?? (ranges.isEmpty ? nil : (byte < start ? 0 : ranges.count - 1))
                        XCTAssertEqual(index.pageIndex(forByteOffset: byte), expected, "\(boundaries), byte \(byte)")
                    }
                }
            }
        }
    }

    func testBOMOnlyCompletesAndBOMInferenceDoesNotAllowAnArbitraryPrefix() async throws {
        let directory = try propertyDirectory()
        let source = directory.appendingPathComponent("source")
        let cache = TextPaginationCache(directory: directory.appendingPathComponent("cache"))
        let signatures: [(TextEncodingKind, [UInt8])] = [
            (.utf8, [0xEF, 0xBB, 0xBF]), (.utf16LE, [0xFF, 0xFE]), (.utf16BE, [0xFE, 0xFF]),
            (.utf32LE, [0xFF, 0xFE, 0, 0]), (.utf32BE, [0, 0, 0xFE, 0xFF]),
        ]
        for (encoding, signature) in signatures {
            try Data(signature).write(to: source)
            let fp = propertyFingerprint(UInt64(signature.count), encoding: encoding)
            for chunk in 1...4 {
                let index = try await TextStreamingPaginator.paginate(
                    fileURL: source, encoding: encoding, reflow: .preserve, fingerprint: fp,
                    fitter: Fitter(), chunkSize: chunk
                )
                XCTAssertTrue(index.isComplete, "\(encoding) chunk \(chunk)")
                XCTAssertEqual(index.pageCount, 0, "\(encoding) chunk \(chunk)")
                XCTAssertEqual(index.contentStartByteOffset, UInt64(signature.count), "\(encoding) chunk \(chunk)")
                try cache.store(index)
                XCTAssertEqual(cache.load(fp), index, "\(encoding) chunk \(chunk)")
            }
        }
        for first in UInt64(0)...6 {
            let fp = propertyFingerprint(7)
            let expected = [0, 2, 3, 4].contains(first)
            var index = TextPaginationIndex(fingerprint: fp, fileSize: 7)
            var reopened = try XCTUnwrap(TextPaginationIndex(decoding: index.encoded(), expecting: fp))
            index.append(startByteOffset: first, endByteOffset: 7)
            reopened.append(startByteOffset: first, endByteOffset: 7)
            index.markComplete()
            reopened.markComplete()
            XCTAssertEqual(index, reopened, "start \(first)")
            XCTAssertEqual(index.isComplete, expected, "start \(first)")
            XCTAssertEqual(TextPaginationIndex(decoding: legacyIndex(fp, version: UInt32(TextPaginationFingerprint.formatVersion),
                                                                    start: first), expecting: fp)?.isComplete,
                           expected ? true : nil, "TPX1 start \(first)")
            let skipped = TextPaginationIndex(
                fingerprint: fp, fileSize: 7,
                pages: [.init(pageIndex: 0, startByteOffset: first, endByteOffset: 7)], isComplete: true,
                contentStartByteOffset: 0
            )
            XCTAssertEqual(TextPaginationIndex(decoding: skipped.encoded(), expecting: fp) != nil, first == 0, "TPX2 start \(first)")
        }
    }

    func testOnlyAContiguousCoverOfTheFileCanBeMarkedComplete() {
        for trial in 0..<200 {
            var rng = PropertySeed(0x6A9C + UInt64(trial))
            let size = UInt64(rng.int(1...40))
            var pages: [TextPageCheckpoint] = []
            var start: UInt64 = 0
            while start < size {
                let end = min(size, start + UInt64(rng.int(1...9)))
                pages.append(.init(pageIndex: pages.count, startByteOffset: start, endByteOffset: end))
                start = end + UInt64(rng.pick([0, 0, 0, 1]))
            }
            let covers = zip(pages, pages.dropFirst()).allSatisfy { $0.endByteOffset == $1.startByteOffset }
                && pages.last?.endByteOffset == size
            let fp = propertyFingerprint(size)
            let index = TextPaginationIndex(fingerprint: fp, fileSize: size, pages: pages, isComplete: true,
                                            contentStartByteOffset: 0)
            XCTAssertEqual(index.isComplete, covers, "\(rng)")
            if covers { XCTAssertEqual(TextPaginationIndex(decoding: index.encoded(), expecting: fp), index, "\(rng)") }
        }
    }

    func testWordBreakingChangeInvalidatesOldPaginationEvenWithOtherwiseIdenticalInputs() {
        for trial in 0..<16 {
            var rng = PropertySeed(0x68946D2 + UInt64(trial))
            var fp = propertyFingerprint(UInt64(rng.int(5...300)), identity: rng.pick(["한글 문장", "가나다 라마바", "문장"]))
            fp.typesetting.pageWidth = Double(rng.int(12...300))
            fp.typesetting.fontSize = Double(rng.int(9...28))
            fp.typesetting.fontName = rng.pick(["regular", "serif", "mono"])
            let start = UInt64(rng.int(0...1) * 3)
            var current = TextPaginationIndex(fingerprint: fp, fileSize: fp.fileSize, contentStartByteOffset: start)
            current.append(startByteOffset: start, endByteOffset: fp.fileSize)
            current.markComplete()
            XCTAssertEqual(TextPaginationIndex(decoding: current.encoded(), expecting: fp), current, "\(rng)")
            XCTAssertNil(TextPaginationIndex(decoding: legacyIndex(fp, version: 2, start: start), expecting: fp), "\(rng)")
        }
    }

    func testInterruptedPaginationRecoversAndResumesWithLinearCheckpointIO() async throws {
        enum Stop: Error { case atCheckpoint }
        let directory = try propertyDirectory()
        let url = directory.appendingPathComponent("source")
        for trial in 0..<16 {
            var rng = PropertySeed(0xC11 + UInt64(trial))
            try await propertyCheck(rng) {
                let alphabet = ["a", "한", "😀", "é", " "]
                let text = (0..<rng.int(25...55)).map { _ in rng.pick(alphabet) }
                let bom: [UInt8] = rng.pick([[], [0xEF, 0xBB, 0xBF]])
                let bytes = bom + Array(text.joined().utf8)
                let fp = propertyFingerprint(UInt64(bytes.count))
                let cache = TextPaginationCache(directory: directory.appendingPathComponent("cache-\(trial)"))
                let token = cache.publicationToken(documentID: fp.documentID)
                defer { cache.revoke(token) }
                try Data(bytes).write(to: url)
                var byte = UInt64(bom.count)
                let expected = text.map { scalar in
                    let lower = byte
                    byte += UInt64(scalar.utf8.count)
                    return lower..<byte
                }
                let stops = [rng.int(2...5), rng.int(8...12), rng.int(15...22)]
                let oldSnapshot = rng.pick([false, true])
                var checkpointNumber = 0
                var resume: TextPaginationIndex?
                for stop in stops {
                    do {
                        _ = try await TextStreamingPaginator.paginate(
                            fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fp, fitter: Fitter(),
                            chunkSize: rng.int(1...19), resumeFrom: resume, checkpoint: { prefix in
                                checkpointNumber += 1
                                XCTAssertEqual(prefix.pageCount, checkpointNumber, "\(rng)")
                                XCTAssertTrue(try cache.storeCheckpoint(prefix, token: token), "\(rng)")
                                if prefix.pageCount == stop { throw Stop.atCheckpoint }
                            }
                        )
                        XCTFail("\(rng): missing interruption at \(stop)")
                    } catch Stop.atCheckpoint {}
                    XCTAssertNil(cache.load(fp), "\(rng)")
                    resume = try XCTUnwrap(cache.loadForPagination(fp, token: token), "\(rng)")
                    XCTAssertEqual(resume?.pages.map { $0.startByteOffset..<$0.endByteOffset },
                                   Array(expected.prefix(stop)), "\(rng)")
                    if stop == stops[0], oldSnapshot {
                        try XCTUnwrap(resume, "\(rng)").encoded().write(to: cache.fileURL(for: fp), options: .atomic)
                    }
                }
                let checkpoint = try XCTUnwrap(resume, "\(rng)")
                let lastStop = stops[2]
                let cacheFile = cache.fileURL(for: fp)
                var bytesOnDisk = try Data(contentsOf: cacheFile)
                if rng.pick([true, false]) {
                    bytesOnDisk.removeLast(rng.int(1...8))
                } else {
                    bytesOnDisk[bytesOnDisk.count - rng.int(1...8)] ^= UInt8(1 << rng.int(0...7))
                }
                try bytesOnDisk.write(to: cacheFile, options: .atomic)
                let recovered = try XCTUnwrap(cache.loadForPagination(fp, token: token), "\(rng)")
                XCTAssertEqual(recovered.pages.map { $0.startByteOffset..<$0.endByteOffset },
                               Array(expected.prefix(lastStop - 1)), "\(rng)")
                XCTAssertTrue(try cache.storeCheckpoint(checkpoint, token: token), "\(rng)")
                XCTAssertEqual(cache.loadForPagination(fp, token: token), checkpoint, "\(rng)")
                let completed = try await TextStreamingPaginator.paginate(
                    fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fp,
                    fitter: Fitter(), chunkSize: rng.int(1...19), resumeFrom: checkpoint
                )
                XCTAssertEqual(completed.pages.map { $0.startByteOffset..<$0.endByteOffset }, expected, "\(rng)")
                XCTAssertTrue(completed.isComplete, "\(rng)")
                XCTAssertLessThanOrEqual(cache.checkpointIOBytes, UInt64(512 * (lastStop + 1)), "\(rng)")
                XCTAssertTrue(try cache.store(completed, token: token), "\(rng)")
                XCTAssertEqual(cache.load(fp), completed, "\(rng)")
                let late = cache.publicationToken(documentID: fp.documentID)
                defer { cache.revoke(late) }
                XCTAssertFalse(try cache.storeCheckpoint(checkpoint, token: late), "\(rng)")
            }
        }
    }

    func testFrequentCheckpointsDoNotRewriteTheWholePrefix() throws {
        let directory = try propertyDirectory()
        for count in [128, 256, 384] {
            let cache = TextPaginationCache(directory: directory.appendingPathComponent("cache-\(count)"))
            let fp = propertyFingerprint(UInt64(count + 1))
            let token = cache.publicationToken(documentID: fp.documentID)
            defer { cache.revoke(token) }
            var prefix = TextPaginationIndex(fingerprint: fp, fileSize: fp.fileSize, contentStartByteOffset: 0)
            for end in 1...count {
                prefix.append(startByteOffset: UInt64(end - 1), endByteOffset: UInt64(end))
                prefix.resumeUnits = end
                XCTAssertTrue(try cache.storeCheckpoint(prefix, token: token), "checkpoint \(end)/\(count)")
            }
            XCTAssertEqual(cache.loadForPagination(fp, token: token), prefix)
            XCTAssertLessThanOrEqual(cache.checkpointIOBytes, UInt64(512 * count), "\(count) checkpoints")
        }
    }

    private func legacyIndex(_ fp: TextPaginationFingerprint, version: UInt32, start: UInt64) -> Data {
        var bytes = Array("TPX1".utf8)
        let fields = fp.canonicalDescription.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        let description = Array("v=\(version);\(fields[1])".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
        }
        append(version)
        append(UInt32(description.count))
        bytes += description
        append(fp.fileSize)
        bytes.append(1)
        append(UInt64(1))
        append(start)
        append(fp.fileSize)
        return Data(bytes + TextSHA256.digest(of: bytes))
    }
}
