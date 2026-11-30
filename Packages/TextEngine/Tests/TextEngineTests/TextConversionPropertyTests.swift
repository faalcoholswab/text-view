import Foundation
import XCTest
@testable import TextEngine

final class TextConversionPropertyTests: XCTestCase {
    func testReplacementCountFollowsMalformedUnitsNotIdenticalLookingScalars() async throws {
        let directory = try propertyDirectory()
        let source = directory.appendingPathComponent("source")
        let output = directory.appendingPathComponent("output")
        struct Sample {
            let encoding: TextEncodingKind
            let bom: [UInt8]
            let literal: [UInt8]?
            let invalid: [UInt8]
            let separator: [UInt8]
            let separatorText: String
        }
        let samples: [Sample] = [
            .init(encoding: .utf8, bom: [0xEF, 0xBB, 0xBF], literal: [0xEF, 0xBF, 0xBD],
                  invalid: [0xF0, 0x90, 0x80], separator: [0x41], separatorText: "A"),
            .init(encoding: .utf16LE, bom: [0xFF, 0xFE], literal: [0xFD, 0xFF],
                  invalid: [0, 0xD8], separator: [0x41, 0], separatorText: "A"),
            .init(encoding: .utf16BE, bom: [0xFE, 0xFF], literal: [0xFF, 0xFD],
                  invalid: [0xDC, 0], separator: [0, 0x41], separatorText: "A"),
            .init(encoding: .utf32BE, bom: [0, 0, 0xFE, 0xFF], literal: [0, 0, 0xFF, 0xFD],
                  invalid: [0, 0, 0xD8, 0], separator: [0, 0, 0, 0x41], separatorText: "A"),
            .init(encoding: .windows1252, bom: [], literal: nil,
                  invalid: [0x81], separator: [0x80], separatorText: "€"),
        ]
        for sample in samples {
            for word in propertyWords(sample.literal == nil ? [true] : [false, true], through: 2) {
                let bytes = sample.bom + word.flatMap { ($0 ? sample.invalid : sample.literal!) + sample.separator }
                let text = word.map { _ in "\u{FFFD}" + sample.separatorText }.joined()
                try Data(bytes).write(to: source)
                for size in 1...5 {
                    let result = try await TextUTF8Converter.convert(
                        sourceURL: source, encoding: sample.encoding, destinationURL: output, chunkSize: size
                    )
                    let label = "\(sample.encoding) malformed flags \(word) chunk \(size)"
                    XCTAssertEqual(result.replacementCount, word.filter { $0 }.count, label)
                    XCTAssertEqual(try Data(contentsOf: output), Data(text.utf8), label)
                }
            }
        }
    }

    func testOffsetMapRoundTripRejectsOversizedSpansInAnyPosition() throws {
        let source = try propertyDirectory().appendingPathComponent("source")
        let lastAllowed = TextOffsetMap.spacing + 3
        try Data(repeating: 0x41, count: Int(lastAllowed * 3 + 1)).write(to: source)
        let gaps = [UInt64(1), lastAllowed - 1, lastAllowed, lastAllowed + 1, 1 << 63]
        for span in gaps {
            for placement in 0...2 {
                var widths: [UInt64] = [2, 2, 2]
                widths[placement] = span
                let offsets = widths.reduce(into: [UInt64(0)]) { $0.append($0.last! + $1) }
                let end = offsets.last!
                let map = TextOffsetMap(sourceByteCount: end, utf8ByteCount: end,
                                        sourceOffsets: offsets, utf8Offsets: offsets)
                let decoded = TextOffsetMap(decoding: map.encoded())
                let label = "span \(span) at checkpoint \(placement)"
                let remapper = TextOffsetRemapper(map: map, sourceFileURL: source, encoding: .windows1252)
                if span <= lastAllowed {
                    XCTAssertEqual(decoded, map, label)
                    XCTAssertEqual(try remapper.utf8Offset(forSourceOffset: offsets[placement] + span / 2),
                                   offsets[placement] + span / 2, label)
                } else {
                    XCTAssertNil(decoded, label)
                    let interior = offsets[placement] + 1
                    XCTAssertThrowsError(try remapper.utf8Offset(forSourceOffset: interior), label) {
                        XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged, label)
                    }
                    XCTAssertThrowsError(try remapper.sourceOffset(forUTF8Offset: interior), label) {
                        XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged, label)
                    }
                }
            }
        }
    }

    func testLeadingFEFFAndBidirectionalRemapsFollowScalarBoundaries() async throws {
        let directory = try propertyDirectory()
        let source = directory.appendingPathComponent("source")
        let output = directory.appendingPathComponent("output")
        let signature = Data([0xEF, 0xBB, 0xBF])
        for trial in 0..<32 {
            var rng = PropertySeed(0xC040 + UInt64(trial))
            try await propertyCheck(rng) {
                let wide = rng.pick([false, true])
                let little = rng.pick([false, true])
                let encoding: TextEncodingKind = wide ? (little ? .utf32LE : .utf32BE) : (little ? .utf16LE : .utf16BE)
                let wire: String.Encoding = wide ? (little ? .utf32LittleEndian : .utf32BigEndian)
                    : (little ? .utf16LittleEndian : .utf16BigEndian)
                let bom = try XCTUnwrap("\u{FEFF}".data(using: wire), "\(rng)")
                let leading = rng.int(0...3)
                let scalars = Array(repeating: "\u{FEFF}", count: leading)
                    + (0..<rng.int(1...20)).map { _ in rng.pick(["A", "한", "😀", "\u{0301}", "\u{FFFD}"]) }
                let parts = try scalars.map { try XCTUnwrap($0.data(using: wire), "\(rng)") }
                try (bom + parts.reduce(into: Data(), { $0 += $1 })).write(to: source)
                let result = try await TextUTF8Converter.convert(
                    sourceURL: source, encoding: encoding, destinationURL: output, chunkSize: rng.int(1...13)
                )
                let utf8BOM = leading == 0 ? 0 : signature.count
                XCTAssertEqual(try Data(contentsOf: output),
                               (leading == 0 ? Data() : signature) + Data(scalars.joined().utf8), "\(rng)")
                XCTAssertEqual(result.replacementCount, 0, "\(rng)")
                let remapper = TextOffsetRemapper(map: result.offsetMap, sourceFileURL: source, encoding: encoding)
                var s = UInt64(bom.count)
                var u = UInt64(utf8BOM)
                var forward = Array(repeating: u, count: bom.count)
                var reverse = Array(repeating: s, count: utf8BOM)
                for (scalar, bytes) in zip(scalars, parts) {
                    forward += Array(repeating: u, count: bytes.count)
                    reverse += Array(repeating: s, count: scalar.utf8.count)
                    s += UInt64(bytes.count)
                    u += UInt64(scalar.utf8.count)
                }
                forward += [u, u]
                reverse += [s, s]
                let sQueries = (0...s + 1).reversed()
                XCTAssertEqual(try remapper.utf8Offsets(forSourceOffsets: Array(sQueries)), Array(forward.reversed()), "\(rng)")
                XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: Array(0...u + 1)), reverse, "\(rng)")
                let loader = try FileTextChunkLoader(fileURL: output, encodingOverride: .utf8, chunkSize: 1)
                let reloaded = try await loader.chunk(at: 0)
                await loader.close()
                XCTAssertEqual(reloaded.byteRange.lowerBound, UInt64(utf8BOM), "\(rng)")
                XCTAssertEqual(Array(reloaded.text.utf8), Array(scalars[0].utf8), "\(rng)")
            }
        }
    }

    func testSnapshotHashAndBytesComeFromTheSameOpenFile() async throws {
        let directory = try propertyDirectory()
        let source = directory.appendingPathComponent("source")
        let output = directory.appendingPathComponent("output")
        for trial in 0..<16 {
            var rng = PropertySeed(0x5A90 + UInt64(trial))
            try await propertyCheck(rng) {
                let alphabet = ["A", "한", "€", "😀"]
                let scalars = (0..<rng.int(1...64)).map { _ in rng.pick(alphabet) }
                let original = scalars.joined()
                let replacement = scalars.map { $0 == "😀" ? "😁" : "B" }.joined()
                let bom = Data([0xFF, 0xFE])
                let bytes = bom + (try XCTUnwrap(original.data(using: .utf16LittleEndian), "\(rng)"))
                let other = bom + (try XCTUnwrap(replacement.data(using: .utf16LittleEndian), "\(rng)"))
                try bytes.write(to: source, options: .atomic)
                let loader = try FileTextChunkLoader(fileURL: source, encodingOverride: .utf16LE, chunkSize: rng.int(1...9))
                try other.write(to: source, options: .atomic)
                let result = try await TextUTF8Converter.write(loader, to: output)
                await loader.close()
                XCTAssertEqual(result.sourceByteCount, UInt64(bytes.count), "\(rng)")
                XCTAssertEqual(result.sourceSHA256, TextSHA256.hexDigest(of: bytes), "\(rng)")
                XCTAssertNotEqual(result.sourceSHA256, TextSHA256.hexDigest(of: other), "\(rng)")
                XCTAssertEqual(try Data(contentsOf: output), Data(original.utf8), "\(rng)")
            }
        }
    }

    func testOffsetMapsCannotBeSwappedBetweenEqualLengthConversions() async throws {
        let directory = try propertyDirectory()
        let url = directory.appendingPathComponent("source")
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("backups"))
        for trial in 0..<8 {
            var rng = PropertySeed(0xA94 + UInt64(trial))
            try await propertyCheck(rng) {
                let mark = rng.pick([UInt8(0x80), 0x82, 0x83])
                let pivot = Int(TextOffsetMap.spacing)
                let count = pivot + rng.int(5...21)
                var a = [UInt8](repeating: 0x41, count: count)
                let left = rng.int((pivot - 12)...(pivot - 1))
                let right = rng.int(pivot...(count - 1))
                a[left] = mark
                var b = a
                b.swapAt(left, right)
                let first = "first-\(trial)"
                let second = "second-\(trial)"
                for (id, bytes) in [(first, a), (second, b)] {
                    try Data(bytes).write(to: url)
                    _ = try await TextUTF8Converter.prepareConversion(
                        of: url, bookID: id, encoding: .windows1252, originalPreferredEncodingID: nil,
                        store: store, chunkSize: rng.int(31...150)
                    )
                }
                let original = try Data(contentsOf: store.mapURL(for: first))
                let foreign = try Data(contentsOf: store.mapURL(for: second))
                XCTAssertNotEqual(original, foreign, "\(rng)")
                let expected = UInt64(pivot + (mark == 0x83 ? 1 : 2))
                XCTAssertEqual(try store.verifiedRemapper(bookID: first).utf8Offset(forSourceOffset: UInt64(pivot)),
                               expected, "\(rng)")
                try foreign.write(to: store.mapURL(for: first), options: .atomic)
                XCTAssertEqual(store.backupState(bookID: first), .damaged, "\(rng)")
                XCTAssertThrowsError(try store.verifiedRemapper(bookID: first), "\(rng)") {
                    XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged, "\(rng)")
                }
                try original.write(to: store.mapURL(for: first), options: .atomic)
                let info = store.infoURL(for: first)
                var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: info)) as? [String: Any], "\(rng)")
                legacy.removeValue(forKey: "offsetMapSHA256")
                try JSONSerialization.data(withJSONObject: legacy).write(to: info)
                XCTAssertEqual(store.backupState(bookID: first), .intact, "\(rng)")
                XCTAssertEqual(try store.verifiedRemapper(bookID: first).utf8Offset(forSourceOffset: UInt64(pivot)),
                               expected, "\(rng)")
            }
        }
    }

    func testConversionAndRestoreRefuseSameLengthEditsWithoutOverwritingThem() async throws {
        let directory = try propertyDirectory()
        let url = directory.appendingPathComponent("book.txt")
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("backups"))
        for trial in 0..<12 {
            var rng = PropertySeed(0xC017 + UInt64(trial))
            try await propertyCheck(rng) {
                let book = "book-\(trial)"
                let length = rng.int(2...20)
                let bytes = Data([0x80] + (1..<length).map { _ in UInt8(rng.int(0x41...0x5A)) })
                var sourceEdit = bytes
                sourceEdit[rng.int(0...(length - 1))] ^= 1
                try bytes.write(to: url, options: .atomic)
                let prepared = try await TextUTF8Converter.prepareConversion(
                    of: url, bookID: book, encoding: .windows1252, originalPreferredEncodingID: nil,
                    store: store, chunkSize: rng.int(1...12)
                )
                try sourceEdit.write(to: url, options: .atomic)
                XCTAssertThrowsError(try TextUTF8Converter.commit(prepared, replacing: url), "\(rng)") {
                    XCTAssertEqual($0 as? TextUTF8ConversionError, .sourceChanged, "\(rng)")
                }
                XCTAssertEqual(try Data(contentsOf: url), sourceEdit, "\(rng)")
                XCTAssertEqual(try Data(contentsOf: store.backupURL(for: book)), bytes, "\(rng)")
                try bytes.write(to: url, options: .atomic)
                try TextUTF8Converter.commit(prepared, replacing: url)
                let converted = Data("€".utf8) + bytes.dropFirst()
                XCTAssertEqual(try Data(contentsOf: url), converted, "\(rng)")
                var edited = converted
                edited[rng.int(3...(converted.count - 1))] ^= 1
                try edited.write(to: url, options: .atomic)
                let restore = try TextUTF8Converter.prepareRestore(bookID: book, store: store)
                XCTAssertThrowsError(try TextUTF8Converter.commit(restore, replacing: url), "\(rng)") {
                    XCTAssertEqual($0 as? TextUTF8ConversionError, .sourceChanged, "\(rng)")
                }
                XCTAssertEqual(try Data(contentsOf: url), edited, "\(rng)")
                XCTAssertEqual(try Data(contentsOf: store.backupURL(for: book)), bytes, "\(rng)")
            }
        }
    }
}
