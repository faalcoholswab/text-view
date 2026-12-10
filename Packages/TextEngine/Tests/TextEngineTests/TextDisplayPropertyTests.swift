import Foundation
import XCTest
@testable import TextEngine

final class TextDisplayPropertyTests: XCTestCase {
    func testReflowWindowsPartitionTextAndSourceCoordinatesWithoutOwningLayoutContext() async throws {
        let url = try propertyDirectory().appendingPathComponent("source")
        for trial in 0..<32 {
            var rng = PropertySeed(0xD15A + UInt64(trial))
            try await propertyCheck(rng) {
                let plan = rng.pick([TextReflow.Plan.preserve, .removeBreaks])
                let breaks = ["\r", "\n", "\r\n", "\u{2028}", "\u{2029}"]
                let alphabet = ["A", "한", "😀", "é"]
                var text = ""
                var units: [UInt16] = []
                var offsets: [UInt64] = []
                var starts: [UInt64] = [0]
                func appendDisplay(_ string: String, at byte: UInt64) {
                    var offset = byte
                    for scalar in string.unicodeScalars {
                        let scalarText = String(scalar)
                        units += scalarText.utf16
                        offsets += Array(repeating: offset, count: scalarText.utf16.count)
                        offset += UInt64(scalarText.utf8.count)
                    }
                }
                let count = rng.int(3...16)
                for i in 0..<count {
                    let line = (0..<rng.int(1...7)).map { _ in rng.pick(alphabet) }.joined()
                    appendDisplay(line, at: UInt64(text.utf8.count))
                    text += line
                    if i + 1 < count {
                        let separator = rng.pick(breaks)
                        let start = UInt64(text.utf8.count)
                        text += separator
                        if plan == .removeBreaks && separator != "\u{2029}" {
                            appendDisplay(" ", at: UInt64(text.utf8.count) - UInt64(separator.unicodeScalars.last!.utf8.count))
                        } else {
                            appendDisplay(separator, at: start)
                        }
                        starts.append(UInt64(text.utf8.count))
                    }
                }
                starts.append(UInt64(text.utf8.count))
                try Data(text.utf8).write(to: url)
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: rng.int(1...13))
                for (start, end) in zip(starts, starts.dropFirst()) {
                    let expected = offsets.indices.filter { (start..<end).contains(offsets[$0]) }
                    let window = try await TextDisplayWindow.read(loader: loader, reflow: plan, from: start, to: end)
                    let indexed = try await TextDisplayWindow.read(
                        loader: loader, reflow: plan, from: start, to: end, layoutPageStart: start
                    )
                    let label = "\(rng), range \(start)..<\(end), \(plan)"
                    XCTAssertEqual(window.units, expected.map { units[$0] }, label)
                    XCTAssertEqual(window.offsets, expected.map { offsets[$0] }, label)
                    XCTAssertEqual(indexed.navigableCount, expected.count, label)
                    XCTAssertEqual(Array(indexed.units.prefix(indexed.navigableCount)), window.units, label)
                    XCTAssertEqual(Array(indexed.offsets.prefix(indexed.navigableCount)), window.offsets, label)
                    XCTAssertTrue(indexed.offsets.dropFirst(indexed.navigableCount).allSatisfy { $0 >= end }, label)
                    XCTAssertFalse(indexed.navigates(end), label)
                    XCTAssertEqual(indexed.sourceByte(atCursor: indexed.navigableCount), end, label)
                    let paragraph = expected.first.map { i in
                        i == 0 || [0x0A, 0x0D, 0x2029].contains(units[i - 1])
                    }
                    XCTAssertEqual(window.beginsParagraph, paragraph, label)
                }
                await loader.close()
            }
        }
    }

    func testConversionAndOrderedDisplayRulesKeepSourceCoordinatesAcrossChunkAndWindowBoundaries() async throws {
        let directory = try propertyDirectory()
        let source = directory.appendingPathComponent("source")
        let destination = directory.appendingPathComponent("utf8")
        let tail = "\r\nABABA"
        let unicodeText = "\u{0}한😀e\u{301}" + tail
        let samples: [(TextEncodingKind, String, Data, UInt64, [UInt64])] = [
            (.utf16LE, unicodeText, Data([0xFF, 0xFE]) + (try XCTUnwrap(unicodeText.data(using: .utf16LittleEndian))),
             2, [2, 2, 4, 2, 2] + Array(repeating: 2, count: 7)),
            (.utf32BE, unicodeText, Data([0x00, 0x00, 0xFE, 0xFF]) + (try XCTUnwrap(unicodeText.data(using: .utf32BigEndian))),
             4, Array(repeating: 4, count: 12)),
            (.cp949, "한글" + tail, Data([0xC7, 0xD1, 0xB1, 0xDB]) + Data(tail.utf8),
             0, [2, 2] + Array(repeating: 1, count: 7)),
            (.shiftJIS, "日本" + tail, Data([0x93, 0xFA, 0x96, 0x7B]) + Data(tail.utf8),
             0, [2, 2] + Array(repeating: 1, count: 7)),
        ]
        let identity = TextDisplayTransform.ReplacementRule(pattern: "(?s).+", replacement: "$0", isRegex: true)
        let ordered = TextDisplayTransform.Options(replacementRules: [
            identity, .init(pattern: "ABA", replacement: "XY"), .init(pattern: "YBA", replacement: "Z!"),
        ])
        for (encoding, text, bytes, bom, widths) in samples {
            try bytes.write(to: source)
            let scalars = Array(text.unicodeScalars)
            let sourceOffsets = widths.reduce(into: [bom]) { $0.append($0.last! + $1) }
            let utf8Offsets = scalars.reduce(into: [UInt64(0)]) { $0.append($0.last! + UInt64($1.utf8.count)) }
            let end = scalars.count
            let suffix = end - 5
            for chunkSize in [1, 3, 7, 16] {
                let conversion = try await TextUTF8Converter.convert(
                    sourceURL: source, encoding: encoding, destinationURL: destination, chunkSize: chunkSize
                )
                let label = "\(encoding), chunk \(chunkSize)"
                XCTAssertEqual(try Data(contentsOf: destination), Data(text.utf8), label)
                let map = try XCTUnwrap(TextOffsetMap(decoding: conversion.offsetMap.encoded()), label)
                let remapper = TextOffsetRemapper(map: map, sourceFileURL: source, encoding: encoding)
                XCTAssertEqual(try remapper.utf8Offsets(forSourceOffsets: sourceOffsets), utf8Offsets, label)
                XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: utf8Offsets), sourceOffsets, label)

                let loader = try FileTextChunkLoader(fileURL: source, encodingOverride: encoding, chunkSize: chunkSize)
                for range in [0..<end, 0..<suffix, 1..<end, (suffix - 1)..<end] {
                    let endByte = sourceOffsets[range.upperBound]
                    let window = try await TextDisplayWindow.read(
                        loader: loader, reflow: .preserve, from: sourceOffsets[range.lowerBound], to: endByte
                    )
                    let expectedOffsets = range.flatMap { index in
                        repeatElement(sourceOffsets[index], count: scalars[index].utf16.count)
                    }
                    let untouched = window.applying(.init(replacementRules: [identity]))
                    XCTAssertEqual(untouched.offsets, expectedOffsets, label)
                    let changed = window.applying(ordered)
                    let prefix = range.lowerBound..<min(range.upperBound, suffix)
                    var expectedText = String(String.UnicodeScalarView(scalars[prefix]))
                    var changedOffsets = Array(expectedOffsets.prefix(expectedText.utf16.count))
                    if range.upperBound == end {
                        expectedText += "XZ!"
                        changedOffsets += repeatElement(sourceOffsets[suffix], count: 3)
                    }
                    XCTAssertEqual(changed.units, Array(expectedText.utf16), label)
                    let cursors = (0...changed.navigableCount).map { changed.sourceByte(atCursor: $0) }
                    XCTAssertEqual(cursors, changedOffsets + [endByte], label)
                    XCTAssertEqual(cursors, cursors.sorted(), label)
                    let converted = try remapper.utf8Offsets(forSourceOffsets: cursors)
                    XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: converted), cursors, label)
                }
                await loader.close()
            }
        }
    }

    func testPinnedCursorWinsUntilTheReaderActuallyMovesOnTheFinalPage() {
        for size in UInt64(0)...5 {
            for cursor in 0...size {
                for shown in 0...size {
                    for moved in [false, true] {
                        for finalPage in [false, true] {
                            var tracker = TextReadingPositionTracker()
                            tracker.pin(cursor)
                            tracker.request(opensAt: cursor)
                            tracker.publish(displayID: 1, awaitsLanding: true)
                            XCTAssertNil(tracker.confirmedCursor(shownStart: shown, in: 0...size))
                            let pinned = !moved && shown <= cursor
                            XCTAssertEqual(tracker.position(reportedAt: shown, displayID: 1, userMoved: moved,
                                                            finishesBook: finalPage, saved: size, fileSize: size),
                                           pinned ? cursor : (finalPage ? size : shown))
                            XCTAssertEqual(tracker.confirmedCursor(shownStart: shown, in: 0...size), pinned ? cursor : nil)
                        }
                    }
                }
            }
        }
    }
}
