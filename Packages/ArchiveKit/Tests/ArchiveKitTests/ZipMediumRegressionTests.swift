import ArchiveKit
import Foundation
import XCTest

final class ZipMediumRegressionTests: XCTestCase {
    func testRejectsOverlappingLocalRecords() throws {
        for (innerName, outerName) in [
            ("inner.txt", "outer.txt"), ("._inner.txt", "outer.txt"), ("inner.txt", "._outer.txt"),
        ] {
            let inner = ZipFixture.Entry(innerName, Data([42]))
            let innerLength = 30 + inner.name.count + inner.plain.count
            let innerLocal = try ZipFixture.make([inner]).prefix(innerLength)
            let outer = ZipFixture.Entry(outerName, Data(innerLocal))
            let nestedOffset = innerLength + 30 + outer.name.count
            let directoryOffset = nestedOffset + innerLength
            var bytes = try ZipFixture.make([inner, outer])
            // The first central entry points into the second entry's stored payload.
            bytes.writeLittleEndian(UInt32(nestedOffset), at: directoryOffset + 42)

            let reader = try ZipArchiveReader(source: ByteSource(bytes), limits: .comicBook)
            let entries = try reader.listEntries()
            if innerName == "inner.txt" {
                let nested = try XCTUnwrap(entries.first { $0.path == innerName })
                XCTAssertThrowsError(try reader.readEntry(id: nested.id, maxOutputBytes: 1)) {
                    XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry)
                }
            }
            if outerName == "outer.txt" {
                let file = try XCTUnwrap(entries.first { $0.path == outerName })
                XCTAssertThrowsError(try reader.readEntry(id: file.id, maxOutputBytes: UInt64(innerLength))) {
                    XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry)
                }
            }

            bytes.writeLittleEndian(UInt32(innerLength), at: directoryOffset + 42)
            XCTAssertThrowsError(try ZipArchiveReader(source: ByteSource(bytes), limits: .comicBook)) {
                XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
            }
        }
    }

    func testSkipsInvalidEndRecordsInsideComment() throws {
        let page = ZipFixture.Entry("page.txt", Data([42]))
        let pageZIP = try ZipFixture.make([page])
        let commentOffset = pageZIP.count
        let localLength = 30 + page.name.count + page.plain.count
        let emptyEnd = try ZipFixture.make([])
        var fakeDirectoryAndEnd = Data(repeating: 0, count: 46) + emptyEnd
        fakeDirectoryAndEnd.writeLittleEndian(UInt16(1), at: 46 + 8)
        fakeDirectoryAndEnd.writeLittleEndian(UInt16(1), at: 46 + 10)
        fakeDirectoryAndEnd.writeLittleEndian(UInt32(46), at: 46 + 12)
        fakeDirectoryAndEnd.writeLittleEndian(UInt32(commentOffset), at: 46 + 16)

        var malformedExtra = page
        malformedExtra.centralExtra = Data(repeating: 0, count: 3)
        let malformedZIP = try ZipFixture.make([malformedExtra])
        var malformedDirectory = Data(malformedZIP.dropFirst(localLength))
        malformedDirectory.writeLittleEndian(UInt32(commentOffset), at: malformedDirectory.count - 6)

        var missingZIP64 = Data(pageZIP.dropFirst(localLength))
        missingZIP64.writeLittleEndian(UInt32.max, at: 42)
        missingZIP64.writeLittleEndian(UInt32(commentOffset), at: missingZIP64.count - 6)

        for comment in [emptyEnd, fakeDirectoryAndEnd, malformedDirectory, missingZIP64] {
            let bytes = try ZipFixture.make([page], comment: comment)
            let reader = try ZipArchiveReader(source: ByteSource(bytes), limits: .comicBook)
            XCTAssertEqual(try reader.listEntries().map(\.path), ["page.txt"])
        }

        let pathLimit = ArchiveOpenLimits.comicBook.maxPathBytes
        let oversized = ZipFixture.Entry(String(repeating: "a", count: Int(pathLimit) + 1))
        var oversizedWithMalformedExtra = oversized
        oversizedWithMalformedExtra.centralExtra = malformedExtra.centralExtra
        var malformedAfterUnsupportedExtra = malformedExtra
        malformedAfterUnsupportedExtra.centralExtra = ZipFixture.asiUnix(mode: 0o120000) + malformedExtra.centralExtra
        for candidateEntries in [[oversizedWithMalformedExtra], [oversized, malformedExtra],
                                 [malformedAfterUnsupportedExtra]] {
            let candidateLocalLength = candidateEntries.reduce(0) { $0 + 30 + $1.name.count + $1.plain.count }
            let candidate = try ZipFixture.make(candidateEntries)
            var comment = Data(candidate.dropFirst(candidateLocalLength))
            comment.writeLittleEndian(UInt32(commentOffset), at: comment.count - 6)
            let bytes = try ZipFixture.make([page], comment: comment)
            let reader = try ZipArchiveReader(source: ByteSource(bytes), limits: .comicBook)
            XCTAssertEqual(try reader.listEntries().map(\.path), ["page.txt"])
        }

        let oversizedSource = ByteSource(try ZipFixture.make([oversized]))
        XCTAssertThrowsError(try ZipArchiveReader(source: oversizedSource, limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .pathByteLimitExceeded(limit: pathLimit))
        }

        let shortReadZIP = try ZipFixture.make([page], comment: malformedDirectory)
        let shortRead = ByteSource(shortReadZIP, shortReadAt: commentOffset + 46)
        XCTAssertThrowsError(try ZipArchiveReader(source: shortRead, limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
        }

        let unsafePath = "../unsafe"
        let unsafe = ZipFixture.Entry(unsafePath)
        let unsafeZIP = try ZipFixture.make([unsafe])
        var unsafeDirectoryAndEnd = Data(unsafeZIP.dropFirst(30 + unsafe.name.count))
        unsafeDirectoryAndEnd.writeLittleEndian(UInt32(commentOffset), at: unsafeDirectoryAndEnd.count - 6)
        let bytes = try ZipFixture.make([page], comment: unsafeDirectoryAndEnd)
        XCTAssertThrowsError(try ZipArchiveReader(source: ByteSource(bytes), limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .unsafePath(unsafePath))
        }

        for declaredCount in [UInt16(0), 1, 3] {
            let source = ByteSource(try ZipFixture.make([.init("p.jpg"), .init("._p.jpg")],
                                                       declaredCount: declaredCount, comment: emptyEnd))
            let tooFew = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 10)
            XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: tooFew)) {
                XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 1))
            }
            let enough = ArchiveOpenLimits(maxEntryCount: 2, maxTotalUncompressedBytes: 10)
            XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: enough)) {
                XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
            }
        }

        let wrongCountZip = try ZipFixture.make([page], declaredCount: 0)
        var wrongCountDirectoryAndEnd = Data(wrongCountZip.dropFirst(localLength))
        wrongCountDirectoryAndEnd.writeLittleEndian(UInt32(commentOffset), at: wrongCountDirectoryAndEnd.count - 6)
        let commented = try ZipFixture.make([page], comment: wrongCountDirectoryAndEnd)
        XCTAssertThrowsError(try ZipArchiveReader(source: ByteSource(commented), limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
        }
    }

    func testReadsZIP64DescriptorsWithOffsetOnlyZIP64Extra() throws {
        for descriptor in [ZipFixture.Descriptor.signed, .unsigned] {
            var page = ZipFixture.Entry("page.txt", Data([42]))
            page.descriptor = descriptor
            page.centralExtra = Data([1, 0, 8, 0]) + Data(repeating: 0, count: 8)
            let next = ZipFixture.Entry("next.txt")
            let sizesOffset = 30 + page.name.count + page.plain.count + (descriptor == .signed ? 8 : 4)
            let directoryOffset = sizesOffset + 8 + 30 + next.name.count
            var classic = try ZipFixture.make([page, next])
            classic.writeLittleEndian(UInt16(45), at: 4)
            classic.writeLittleEndian(UInt16(45), at: directoryOffset + 6)
            classic.writeLittleEndian(UInt32.max, at: directoryOffset + 42)

            var wide = classic
            wide.replaceSubrange(sizesOffset..<(sizesOffset + 8), with: Data(repeating: 0, count: 16))
            wide.writeLittleEndian(UInt64(1), at: sizesOffset)
            wide.writeLittleEndian(UInt64(1), at: sizesOffset + 8)
            let nextCentralOffset = directoryOffset + 8 + 46 + page.name.count + page.centralExtra.count
            wide.writeLittleEndian(UInt32(sizesOffset + 16), at: nextCentralOffset + 42)
            wide.writeLittleEndian(UInt32(directoryOffset + 8), at: wide.count - 6)

            for (bytes, nextOffset) in [(classic, sizesOffset + 8), (wide, sizesOffset + 16)] {
                let source = ByteSource(bytes, counting: nextOffset..<(nextOffset + 30 + next.name.count))
                let reader = try ZipArchiveReader(source: source, limits: .comicBook)
                let file = try XCTUnwrap(reader.listEntries().first)
                XCTAssertEqual(try reader.readEntry(id: file.id, maxOutputBytes: 1), page.plain)
                XCTAssertEqual(source.countedBytes, 0)
            }
        }
    }

    @MainActor
    func testRejectsCanonicallyEquivalentGreekPathsInReaderAndWriter() async throws {
        let first = "\u{03B1}\u{0345}\u{0301}.txt"
        let second = "\u{03B1}\u{0301}\u{0345}.txt"
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(Array(first.utf8), Array(second.utf8))
        var firstEntry = ZipFixture.Entry(first)
        var secondEntry = ZipFixture.Entry(second)
        firstEntry.flags = 0x0800
        secondEntry.flags = 0x0800
        let source = ByteSource(try ZipFixture.make([firstEntry, secondEntry]))
        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .duplicatePath(second))
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        let writer = try ZipArchiveWriter(destinationURL: url)
        try await writer.addData(Data(), path: first, compression: .stored)
        do {
            try await writer.addData(Data(), path: second, compression: .stored)
            XCTFail("Writer accepted canonically equivalent paths")
        } catch {
            XCTAssertEqual(error as? ArchiveOpenError, .duplicatePath(second))
        }
        await writer.cancel()
    }

    func testRejectsConflictingOrUnsafeLocalUnicodePaths() throws {
        let cases: [(central: String?, local: String, validCRC: Bool, shouldRead: Bool)] = [
            ("one.txt", "two.txt", true, false),
            (nil, "../two.txt", true, false),
            (nil, "two.txt", true, true),
            ("one.txt", "one.txt", true, true),
            ("one.txt", "two.txt", false, true),
        ]
        for (central, local, validCRC, shouldRead) in cases {
            var page = ZipFixture.Entry("raw.txt", Data([42]))
            if let central {
                page.centralExtra = ZipFixture.unicodePath(central, original: page.name)
            }
            page.localExtra = ZipFixture.unicodePath(local, original: page.name, validCRC: validCRC)
            let source = ByteSource(try ZipFixture.make([page]))
            let reader = try ZipArchiveReader(source: source, limits: .comicBook)
            let file = try XCTUnwrap(reader.listEntries().first)
            XCTAssertEqual(file.path, central ?? "raw.txt")
            if shouldRead {
                XCTAssertEqual(try reader.readEntry(id: file.id, maxOutputBytes: 1), page.plain)
            } else {
                XCTAssertThrowsError(try reader.readEntry(id: file.id, maxOutputBytes: 1)) {
                    XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry)
                }
            }
        }

        var page = ZipFixture.Entry("page.txt", Data([42]))
        let oversizedName = String(repeating: "a", count: Int(ArchiveOpenLimits.comicBook.maxPathBytes) + 1)
        page.localExtra = ZipFixture.unicodePath(oversizedName, original: page.name)
        let oversizedSource = ByteSource(try ZipFixture.make([page]))
        let oversized = try ZipArchiveReader(source: oversizedSource, limits: .comicBook)
        let oversizedFile = try XCTUnwrap(oversized.listEntries().first)
        XCTAssertThrowsError(try oversized.readEntry(id: oversizedFile.id, maxOutputBytes: 1)) {
            XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry)
        }

        page.localExtra[page.localExtra.count - 1] = 0xff
        let invalidSource = ByteSource(try ZipFixture.make([page]))
        let invalid = try ZipArchiveReader(source: invalidSource, limits: .comicBook)
        let file = try XCTUnwrap(invalid.listEntries().first)
        XCTAssertEqual(file.path, "page.txt")
        XCTAssertEqual(try invalid.readEntry(id: file.id, maxOutputBytes: 1), page.plain)
    }

    func testCompressedInputLimitRejectsBeforeReadingPayload() throws {
        let limit = 64 * 1_024
        let emptyBlock: [UInt8] = [0, 0, 0, 0xff, 0xff]
        var prefix = Data()
        for _ in 0..<(limit / emptyBlock.count + 1) { prefix.append(contentsOf: emptyBlock) }
        let finalEmptyBlock = Data([1, 0, 0, 0xff, 0xff])
        let longEmptyStream = prefix + finalEmptyBlock
        var empty = ZipFixture.Entry("empty.txt", method: 8)
        empty.compressed = longEmptyStream
        let start = 30 + empty.name.count
        let source = ByteSource(try ZipFixture.make([empty]), counting: start..<(start + longEmptyStream.count))
        let reader = try ZipArchiveReader(source: source, limits: .comicBook)
        let file = try XCTUnwrap(reader.listEntries().first)
        XCTAssertThrowsError(try reader.readEntry(id: file.id, maxOutputBytes: 0)) {
            XCTAssertEqual($0 as? ArchiveReadError, .entryTooLarge(limit: UInt64(limit)))
        }
        XCTAssertEqual(source.countedBytes, 0)

        empty.compressed = finalEmptyBlock
        let ordinary = try ZipArchiveReader(source: ByteSource(try ZipFixture.make([empty])), limits: .comicBook)
        let ordinaryFile = try XCTUnwrap(ordinary.listEntries().first)
        XCTAssertEqual(try ordinary.readEntry(id: ordinaryFile.id, maxOutputBytes: 0), Data())

        var nonempty = ZipFixture.Entry("page.txt", Data([42]), method: 8)
        let longStream = prefix + Data([1, 1, 0, 0xfe, 0xff, 42])
        nonempty.compressed = longStream
        let payloadStart = 30 + nonempty.name.count
        let nonemptySource = ByteSource(try ZipFixture.make([nonempty]),
                                        counting: payloadStart..<(payloadStart + longStream.count))
        let compatible = try ZipArchiveReader(source: nonemptySource, limits: .comicBook)
        let compatibleFile = try XCTUnwrap(compatible.listEntries().first)
        XCTAssertEqual(try compatible.readEntry(id: compatibleFile.id, maxOutputBytes: 1), nonempty.plain)
        XCTAssertEqual(nonemptySource.countedBytes, longStream.count)
    }
}

private final class ByteSource: RandomAccessByteSource, @unchecked Sendable {
    private let bytes: Data
    private let countedRange: Range<Int>
    private let shortReadAt: Int?
    private let lock = NSLock()
    private var count = 0

    init(_ bytes: Data, counting range: Range<Int> = 0..<0, shortReadAt: Int? = nil) {
        self.bytes = bytes
        countedRange = range
        self.shortReadAt = shortReadAt
    }

    var byteCount: UInt64 { UInt64(bytes.count) }
    var countedBytes: Int { lock.withLock { count } }

    func read(at offset: UInt64, count: Int) throws -> Data {
        let range = Int(offset)..<(Int(offset) + count)
        lock.withLock { self.count += range.clamped(to: countedRange).count }
        if range.lowerBound == shortReadAt { return bytes[range].dropLast() }
        return bytes[range]
    }
}

private extension Data {
    mutating func writeLittleEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { bytes in
            replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }
}
