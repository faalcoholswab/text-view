@testable import ArchiveKit
import Foundation
import XCTest

final class ZipDirectoryPropertyTests: XCTestCase {
    func testStoredMemberIntervalsCannotOverlapEvenWhenAMemberIsHidden() throws {
        for hidden in [nil, 0, 1] as [Int?] {
            for size in 1...4 {
                let first = ZipFixture.Entry(hidden == 0 ? "._a" : "a", Data(repeating: 42, count: size))
                let firstLocal = 30 + first.name.count + size
                let embedded = try ZipFixture.make([first]).prefix(firstLocal)
                for gap in 0...3 {
                    let second = ZipFixture.Entry(hidden == 1 ? "._b" : "b", Data(count: gap) + embedded)
                    let secondHeader = 30 + second.name.count
                    let directory = firstLocal + secondHeader + second.plain.count
                    let valid = try ZipFixture.make([first, second])
                    let limits = ArchiveOpenLimits(maxEntryCount: 2, maxTotalUncompressedBytes: 100)
                    for layout in 0...2 {
                        var bytes = valid
                        if layout != 0 {
                            let offset = layout == 1 ? firstLocal + secondHeader + gap : firstLocal
                            bytes.setPropertyLE(UInt32(offset), at: directory + 42)
                        }
                        let source = ArchivePropertySource(bytes)
                        let clue = "hidden=\(String(describing: hidden)) size=\(size) gap=\(gap) layout=\(layout)"
                        if layout == 2 {
                            XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits), clue) {
                                XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive, clue)
                            }
                            continue
                        }
                        let reader = try ZipArchiveReader(source: source, limits: limits)
                        let visible = [first, second].enumerated().filter { $0.offset != hidden }.map(\.element)
                        let entries = try reader.listEntries()
                        XCTAssertEqual(entries.map(\.path), visible.map { String(decoding: $0.name, as: UTF8.self) }, clue)
                        for (entry, fixture) in zip(entries, visible) {
                            if layout == 0 {
                                XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 100), fixture.plain, clue)
                            } else {
                                XCTAssertThrowsError(try reader.readEntry(id: entry.id, maxOutputBytes: 100), clue) {
                                    XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry, clue)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testInvalidFramingInOpaqueCommentsCannotReplaceTheRealDirectory() {
        let seed: UInt64 = 0xD1AEC70
        var random = ArchivePropertyRandom(seed: seed)
        for trial in 0..<48 {
            let clue = "seed=\(seed) trial=\(trial)"
            do {
                let size = Int(random.next() % 64) + 1
                let file = ZipFixture.Entry("page-\(trial).jpg", random.bytes(size))
                let directoryStart = 30 + file.name.count + size
                let standalone = try ZipFixture.make([file])
                let prefix = random.bytes(Int(random.next() % 30))
                var decoy = Data(standalone.dropFirst(directoryStart))
                let decoyStart = standalone.count + prefix.count
                decoy.setPropertyLE(UInt32(decoyStart), at: decoy.count - 6)
                switch trial % 3 {
                case 0: decoy[0] = 0
                case 1: decoy.setPropertyLE(UInt32.max, at: 42)
                default: decoy.setPropertyLE(UInt32(1), at: decoy.count - 10)
                }
                let bytes = try ZipFixture.make([file], comment: prefix + decoy)
                let reader = try ZipArchiveReader(source: ArchivePropertySource(bytes), limits: .comicBook)
                let entries = try reader.listEntries()
                XCTAssertEqual(entries.map(\.path), ["page-\(trial).jpg"], clue)
                let entry = try XCTUnwrap(entries.first, clue)
                XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(size)), file.plain, clue)
            } catch { XCTFail("\(clue): \(error)") }
        }
    }

    func testDirectoryBudgetsCountEveryRecordRegardlessOfVisibilityOrClaimedCount() throws {
        for count in 1...4 {
            let entries = (0..<count).map { ZipFixture.Entry($0.isMultiple(of: 2) ? "p\($0)" : "._p\($0)", Data([1])) }
            for claimed in 0...5 {
                let bytes = try ZipFixture.make(entries, declaredCount: UInt16(claimed))
                for budget in 0...4 {
                    let limits = ArchiveOpenLimits(maxEntryCount: UInt64(budget), maxTotalUncompressedBytes: UInt64(count))
                    let source = ArchivePropertySource(bytes)
                    let label = "actual=\(count) claimed=\(claimed) budget=\(budget)"
                    if count > budget {
                        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits), label) {
                            XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: UInt64(budget)), label)
                        }
                    } else if claimed != count {
                        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits), label) {
                            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive, label)
                        }
                    } else {
                        XCTAssertEqual(try ZipArchiveReader(source: source, limits: limits).listEntries().count,
                                       (count + 1) / 2, label)
                    }
                }
            }
        }
    }

    func testCentralSignatureMustFrameExactlyAndDoesNotSpendAnEntrySlot() throws {
        for count in 1...3 {
            let entries = (0..<count).map { ZipFixture.Entry("p\($0)", Data([UInt8($0)])) }
            let limits = ArchiveOpenLimits(maxEntryCount: UInt64(count), maxTotalUncompressedBytes: UInt64(count))
            let plain = try ZipFixture.make(entries)
            for payloadCount in 0...4 {
                for declared in 0...4 {
                    var bytes = plain
                    let signature = propertyLE(UInt32(0x05054b50)) + propertyLE(UInt16(declared)) + Data(count: payloadCount)
                    bytes.insert(contentsOf: signature, at: plain.count - 22)
                    let directoryLength = entries.reduce(0) { $0 + 46 + $1.name.count }
                    bytes.setPropertyLE(UInt32(directoryLength + signature.count), at: bytes.count - 10)
                    let source = ArchivePropertySource(bytes)
                    let clue = "entries=\(count) signature bytes=\(payloadCount) declared=\(declared)"
                    if declared == payloadCount {
                        XCTAssertEqual(try ZipArchiveReader(source: source, limits: limits).listEntries().map(\.path),
                                       (0..<count).map { "p\($0)" }, clue)
                    } else {
                        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits), clue) {
                            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive, clue)
                        }
                    }
                }
            }
        }
    }

    func testZIP64EndRecordTakesPrecedenceWhenClassicOffsetAlsoBalances() throws {
        let classicOffset = UInt64(UInt32.max)
        for size in 1...4 {
            for count in 1...3 {
                let files = (0..<count).map { ZipFixture.Entry("page\($0)", Data(repeating: UInt8($0 + 1), count: size)) }
                let localLength = files.reduce(0) { $0 + 30 + $1.name.count + $1.plain.count }
                let directoryLength = files.reduce(0) { $0 + 46 + $1.name.count }
                let wide = try ZipFixture.make(files, zip64: true)
                var tail = Data(wide.dropFirst(localLength))
                let wideOffset = classicOffset - UInt64(76)
                tail.setPropertyLE(wideOffset, at: directoryLength + 48)
                tail.setPropertyLE(wideOffset + UInt64(directoryLength), at: directoryLength + 64)
                tail.setPropertyLE(UInt16(count), at: tail.count - 14)
                tail.setPropertyLE(UInt16(count), at: tail.count - 12)
                tail.setPropertyLE(UInt32(directoryLength), at: tail.count - 10)
                let localRecords = Data(wide.prefix(localLength))
                let classic = try ZipFixture.make(files)
                let locator = propertyLE(UInt32(0x07064b50)) + Data(repeating: 255, count: 16)
                var competingRecords = Data(tail[directoryLength..<(directoryLength + 76)])
                competingRecords.setPropertyLE(UInt64(directoryLength + competingRecords.count), at: 40)
                competingRecords.setPropertyLE(classicOffset + UInt64(directoryLength), at: 64)
                for (comment, classicPadding) in [(nil, 0), (locator, 0), (competingRecords, 76)] as [(Data?, Int)] {
                    let candidate: SparseSource
                    if let comment {
                        var classicTail = Data(classic.dropFirst(localLength))
                        let lastName = files[count - 1].name
                        classicTail.setPropertyLE(UInt16(comment.count), at: directoryLength - lastName.count - 46 + 32)
                        classicTail.insert(contentsOf: comment, at: directoryLength)
                        classicTail.setPropertyLE(UInt32(directoryLength + comment.count), at: classicTail.count - 10)
                        classicTail.setPropertyLE(UInt32.max, at: classicTail.count - 6)
                        candidate = SparseSource(head: localRecords, tail: Data(count: classicPadding) + classicTail,
                                                 tailOffset: classicOffset - UInt64(classicPadding))
                    } else {
                        candidate = SparseSource(head: localRecords, tail: tail, tailOffset: wideOffset)
                    }
                    let reader = try ZipArchiveReader(source: candidate, limits: .comicBook)
                    let entries = try reader.listEntries()
                    let clue = "size=\(size) count=\(count) opaque locator bytes=\(comment?.count ?? 0)"
                    XCTAssertEqual(entries.map(\.path), (0..<count).map { "page\($0)" }, clue)
                    for (entry, file) in zip(entries, files) {
                        XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(size)), file.plain, clue)
                    }
                }
            }
        }
    }

    func testZIP64LocalExtrasRequireCompleteSizeSlots() throws {
        for method in [UInt16(0), 8] {
            for size in 1...4 {
                let plain = Data(repeating: 42, count: size)
                let compressed = method == 0 ? plain : try ZipFixture.deflate(plain)
                for bytesInExtra in 0...16 {
                    var entry = ZipFixture.Entry("page", plain, method: method)
                    let slots = propertyLE(UInt64(plain.count)) + propertyLE(UInt64(compressed.count))
                    entry.localExtra = propertyLE(UInt16(1)) + propertyLE(UInt16(bytesInExtra)) + slots.prefix(bytesInExtra)
                    var archive = try ZipFixture.make([entry])
                    archive.setPropertyLE(UInt16(45), at: 4)
                    archive.setPropertyLE(UInt32.max, at: 18)
                    let reader = try ZipArchiveReader(source: ArchivePropertySource(archive), limits: .comicBook)
                    let file = try XCTUnwrap(reader.listEntries().first)
                    let clue = "method=\(method) size=\(size) size slots contain \(bytesInExtra) bytes"
                    if bytesInExtra == 16 {
                        XCTAssertEqual(try reader.readEntry(id: file.id, maxOutputBytes: UInt64(size)), plain, clue)
                    } else {
                        XCTAssertThrowsError(try reader.readEntry(id: file.id, maxOutputBytes: UInt64(size)), clue) {
                            XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry, clue)
                        }
                    }
                }
            }
        }
    }

    func testDescriptorWidthSignatureAndCompressionDoNotReadNextMember() {
        let seed: UInt64 = 0xDE5C
        var random = ArchivePropertyRandom(seed: seed)
        for trial in 0..<32 {
            let label = "seed=\(seed) trial=\(trial)"
            do {
                let plain = random.bytes(Int(random.next() % 20) + 1)
                let method: UInt16 = trial & 1 == 0 ? 0 : 8
                let payload = method == 0 ? plain : try ZipFixture.deflate(plain)
                let signed = trial & 2 == 0, wide = trial & 4 == 0, corrupt = trial & 8 != 0
                var file = ZipFixture.Entry("page-\(trial)", plain, method: method)
                file.descriptor = signed ? .signed : .unsigned
                file.centralExtra = Data([1, 0, 8, 0]) + Data(count: 8)
                let next = ZipFixture.Entry("adjacent")
                let slots = 30 + file.name.count + payload.count + (signed ? 8 : 4)
                let nextOffset = slots + (wide ? 16 : 8)
                let directory = nextOffset + 30 + next.name.count
                var bytes = try ZipFixture.make([file, next])
                let packed = UInt64(payload.count) + (corrupt ? 1 : 0)
                let fields = wide ? propertyLE(packed) + propertyLE(UInt64(plain.count))
                                  : propertyLE(UInt32(packed)) + propertyLE(UInt32(plain.count))
                bytes.replaceSubrange(slots..<(slots + 8), with: fields)
                bytes.setPropertyLE(UInt16(45), at: 4)
                bytes.setPropertyLE(UInt16(45), at: directory + 6)
                bytes.setPropertyLE(UInt32.max, at: directory + 42)
                bytes.setPropertyLE(UInt32(nextOffset), at: directory + 46 + file.name.count + file.centralExtra.count + 42)
                bytes.setPropertyLE(UInt32(directory), at: bytes.count - 6)
                let source = ArchivePropertySource(bytes, watching: nextOffset..<directory)
                let reader = try ZipArchiveReader(source: source, limits: .comicBook)
                let entry = try XCTUnwrap(reader.listEntries().first, label)
                let before = source.watchedBytes
                if corrupt {
                    XCTAssertThrowsError(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(plain.count)), label) {
                        XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry, label)
                    }
                } else {
                    XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(plain.count)), plain, label)
                }
                XCTAssertEqual(source.watchedBytes, before, label)
            } catch { XCTFail("\(label): \(error)") }
        }
    }

    func testCompressedInputLimitIsCheckedBeforePayloadIO() throws {
        for size in 0...4 {
            var file = ZipFixture.Entry("p", Data(repeating: 7, count: size), method: 8)
            let payload = try ZipFixture.deflate(file.plain)
            file.compressed = payload
            for cap in (payload.count - 1)...(payload.count + 1) {
                let start = 30 + file.name.count
                let source = ArchivePropertySource(try ZipFixture.make([file]), watching: start..<(start + payload.count))
                let reader = try ZipArchiveReader(source: source, limits: .comicBook, maxCompressedInputBytes: UInt64(cap))
                let entry = try XCTUnwrap(reader.listEntries().first)
                let before = source.watchedBytes
                if cap < payload.count {
                    XCTAssertThrowsError(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(size))) {
                        XCTAssertEqual($0 as? ArchiveReadError, .entryTooLarge(limit: UInt64(cap)))
                    }
                    XCTAssertEqual(source.watchedBytes, before)
                } else {
                    XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(size)), file.plain)
                    XCTAssertEqual(source.watchedBytes - before, payload.count)
                }
            }
        }
    }

    func testDefaultCompressedLimitGuardsEmptyDeflateStreamsWithoutRejectingNonemptyOnes() throws {
        let emptyBlock = Data([0, 0, 0, 255, 255])
        let cap = 64 * 1_024
        for blocks in [(cap / 5) - 1, cap / 5, (cap / 5) + 1] {
            var prefix = Data()
            for _ in 0..<blocks { prefix.append(emptyBlock) }
            for final: [UInt8] in [[], [7]] {
                var file = ZipFixture.Entry("p", Data(final), method: 8)
                let length = UInt8(final.count)
                let stream = prefix + Data([1, length, 0, ~length, 255] + final)
                file.compressed = stream
                let start = 30 + file.name.count
                let source = ArchivePropertySource(try ZipFixture.make([file]), watching: start..<(start + stream.count))
                let reader = try ZipArchiveReader(source: source, limits: .comicBook)
                let entry = try XCTUnwrap(reader.listEntries().first)
                let before = source.watchedBytes
                let label = "compressed=\(stream.count) output=\(final.count)"
                if final.isEmpty && stream.count > cap {
                    XCTAssertThrowsError(try reader.readEntry(id: entry.id, maxOutputBytes: 0), label) {
                        XCTAssertEqual($0 as? ArchiveReadError, .entryTooLarge(limit: UInt64(cap)), label)
                    }
                    XCTAssertEqual(source.watchedBytes, before, label)
                } else {
                    XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(final.count)), Data(final), label)
                    XCTAssertEqual(source.watchedBytes - before, stream.count, label)
                }
            }
        }
    }
}

private struct SparseSource: RandomAccessByteSource {
    let head: Data
    let tail: Data
    let tailOffset: UInt64
    var byteCount: UInt64 { tailOffset + UInt64(tail.count) }

    func read(at offset: UInt64, count: Int) throws -> Data {
        if offset >= tailOffset {
            let start = Int(offset - tailOffset)
            return tail.subdata(in: start..<(start + count))
        }
        if offset < UInt64(head.count), count <= head.count - Int(offset) {
            return head.subdata(in: Int(offset)..<(Int(offset) + count))
        }
        return Data(count: count)
    }
}
