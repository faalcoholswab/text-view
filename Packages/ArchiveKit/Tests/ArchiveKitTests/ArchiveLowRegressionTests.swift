import ArchiveKit
import CZlib
import Foundation
import XCTest

final class ArchiveLowRegressionTests: XCTestCase {
    func testFindsZIP64LocatorWhenClassicOffsetsAlsoBalance() throws {
        let page = ZipFixture.Entry("a", Data([42]))
        let localLength = 30 + page.name.count + page.plain.count
        let directorySize = 46 + page.name.count
        let zip64 = try ZipFixture.make([page], zip64: true)
        let classicOffset = UInt64(UInt32.max)
        let wideOffset = classicOffset - 76
        var wideTail = Data(zip64.dropFirst(localLength))
        wideTail.writeLittleEndian(wideOffset, at: directorySize + 48)
        wideTail.writeLittleEndian(wideOffset + UInt64(directorySize), at: directorySize + 56 + 8)
        wideTail.writeLittleEndian(UInt16(1), at: wideTail.count - 14)
        wideTail.writeLittleEndian(UInt16(1), at: wideTail.count - 12)
        wideTail.writeLittleEndian(UInt32(directorySize), at: wideTail.count - 10)

        let classic = try ZipFixture.make([page])
        func classicTail(comment: Data) -> Data {
            var tail = Data(classic.dropFirst(localLength))
            tail.insert(contentsOf: comment, at: directorySize)
            tail.writeLittleEndian(UInt16(comment.count), at: 32)
            tail.writeLittleEndian(UInt32(directorySize + comment.count), at: tail.count - 10)
            tail.writeLittleEndian(UInt32.max, at: tail.count - 6)
            return tail
        }

        // A classic central-entry comment may itself end with locator-shaped bytes.
        let locator = littleEndian(UInt32(0x07064b50)) + Data(repeating: 0xff, count: 16)
        // These ZIP64 records frame correctly but place the directory in zero padding.
        var falseZIP64 = Data(wideTail[directorySize..<(directorySize + 76)])
        falseZIP64.writeLittleEndian(UInt64(directorySize + falseZIP64.count), at: 40)
        falseZIP64.writeLittleEndian(wideOffset, at: 48)
        falseZIP64.writeLittleEndian(classicOffset + UInt64(directorySize), at: 56 + 8)
        let paddedClassic = Data(repeating: 0, count: falseZIP64.count) + classicTail(comment: falseZIP64)

        for (offset, tail) in [(wideOffset, wideTail), (classicOffset, classicTail(comment: locator)),
                               (wideOffset, paddedClassic)] {
            let source = SparseZipSource(local: Data(zip64.prefix(localLength)), tailOffset: offset, tail: tail)
            let reader = try ZipArchiveReader(source: source, limits: .comicBook)
            let entries = try reader.listEntries()
            XCTAssertEqual(entries.map(\.path), ["a"])
            let entry = try XCTUnwrap(entries.first)
            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 1), page.plain)
        }
    }

    func testLocalZIP64RequiresBothSizeSlots() throws {
        let page = ZipFixture.Entry("page.txt", Data([42]), method: 8)
        let compressed = try ZipFixture.deflate(page.plain)
        let compressedSize = littleEndian(UInt64(compressed.count))

        func archive(with sizes: Data) throws -> ZipArchiveReader {
            var entry = page
            entry.compressed = compressed
            entry.localExtra = littleEndian(UInt16(1)) + littleEndian(UInt16(sizes.count)) + sizes
            var bytes = try ZipFixture.make([entry])
            bytes.writeLittleEndian(UInt16(45), at: 4)
            bytes.writeLittleEndian(UInt32.max, at: 18)
            return try ZipArchiveReader(source: ByteSource(bytes: bytes), limits: .comicBook)
        }

        let malformed = try archive(with: compressedSize)
        let malformedEntry = try XCTUnwrap(malformed.listEntries().first)
        XCTAssertThrowsError(try malformed.readEntry(id: malformedEntry.id, maxOutputBytes: 1)) {
            XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry)
        }

        let complete = try archive(with: littleEndian(UInt64(page.plain.count)) + compressedSize)
        let entry = try XCTUnwrap(complete.listEntries().first)
        XCTAssertEqual(try complete.readEntry(id: entry.id, maxOutputBytes: 1), page.plain)
    }

    func testCentralDirectorySignatureIsOptionalAndDoesNotCountAsEntry() throws {
        let page = ZipFixture.Entry("a", Data([42]))
        var bytes = try ZipFixture.make([page])
        let signatureOffset = bytes.count - 22
        let signature = littleEndian(UInt32(0x05054b50)) + littleEndian(UInt16(3)) + Data([1, 2, 3])
        bytes.insert(contentsOf: signature, at: signatureOffset)
        bytes.writeLittleEndian(UInt32(46 + page.name.count + signature.count), at: bytes.count - 10)

        let limits = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 1)
        let reader = try ZipArchiveReader(source: ByteSource(bytes: bytes), limits: limits)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), ["a"])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 1), page.plain)

        bytes.writeLittleEndian(UInt16(4), at: signatureOffset + 4)
        XCTAssertThrowsError(try ZipArchiveReader(source: ByteSource(bytes: bytes), limits: limits)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
        }
    }

    func testWholeSourceRejectsZIPTooShortForEndRecord() throws {
        let text = Data("PK00".utf8)
        XCTAssertEqual(ArchiveFormatDetector.detect(prefix: text), .zip)
        XCTAssertNil(try ArchiveFormatDetector.detect(source: ByteSource(bytes: text)))
        let emptyZip = try ZipFixture.make([])
        XCTAssertEqual(try ArchiveFormatDetector.detect(source: ByteSource(bytes: emptyZip)), .zip)
    }

    func testEncodedSevenZipHeaderChecksSubstreamCRC() throws {
        let decoded = Data([0x01, 0x00])
        let checksum = crc(decoded)

        func archive(substreamCRC: UInt32) -> Data {
            let size = UInt8(decoded.count)
            let next = Data([0x17, 6, 0, 1, 9, size, 0, 7, 0x0b, 1, 0, 1, 1, 0, 0x0c, size, 0, 8, 0x0a, 1]) +
                littleEndian(substreamCRC) + Data([0, 0])
            let fields = littleEndian(UInt64(decoded.count)) + littleEndian(UInt64(next.count)) + littleEndian(crc(next))
            let signature = Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c, 0, 4])
            return signature + littleEndian(crc(fields)) + fields + decoded + next
        }

        try SevenZipHeaderPreflight.validate(source: ByteSource(bytes: archive(substreamCRC: checksum)), limits: .comicBook)
        let stale = ByteSource(bytes: archive(substreamCRC: checksum ^ 1))
        XCTAssertThrowsError(try SevenZipHeaderPreflight.validate(source: stale, limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
        }
    }

    func testEPUBClassificationRejectsConflictingStoredMimetype() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let container = ZipFixture.Entry("META-INF/container.xml", Data("<container/>".utf8))
        let epub = Data("application/epub+zip".utf8)
        let storedMarker = ZipFixture.Entry("mimetype", epub)
        let conflictingMarker = ZipFixture.Entry("mimetype", Data("application/zip".utf8))
        let longerConflict = ZipFixture.Entry("mimetype", Data("application/octet-stream".utf8))
        let parameterizedConflict = ZipFixture.Entry("mimetype", Data("text/plain; charset=utf-8".utf8))
        let parameterizedEPUB = ZipFixture.Entry("mimetype", Data("application/epub+zip; charset=utf-8".utf8))
        let compressedMarker = ZipFixture.Entry("mimetype", epub, method: 8)
        let nestedMarker = ZipFixture.Entry("OEBPS/mimetype", conflictingMarker.plain)
        var staleMarker = storedMarker
        staleMarker.declaredCRC = crc(staleMarker.plain) ^ 1
        var staleConflict = conflictingMarker
        staleConflict.declaredCRC = crc(staleConflict.plain) ^ 1
        let cases: [([ZipFixture.Entry], Bool)] = [
            ([container, conflictingMarker], false),
            ([container, longerConflict], false),
            ([container, parameterizedConflict], false),
            ([container, parameterizedEPUB], true),
            ([container, storedMarker], true),
            ([container, staleMarker], true),
            ([container, staleConflict], true),
            ([container, compressedMarker], true),
            ([container, nestedMarker], true),
            ([container, .init("mimetype")], true),
            ([container], true),
            ([storedMarker], true),
            ([staleMarker], false),
        ]
        for (entries, expected) in cases {
            try ZipFixture.make(entries).write(to: url)
            XCTAssertEqual(try ArchiveFormatDetector.isEPUB(fileURL: url), expected)
        }
    }

    private func crc(_ bytes: Data) -> UInt32 {
        bytes.withUnsafeBytes { raw in
            UInt32(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)))
        }
    }
}

private struct ByteSource: RandomAccessByteSource {
    let bytes: Data
    var byteCount: UInt64 { UInt64(bytes.count) }

    func read(at offset: UInt64, count: Int) throws -> Data {
        let start = Int(offset)
        return bytes.subdata(in: start..<(start + count))
    }
}

private struct SparseZipSource: RandomAccessByteSource {
    let local: Data
    let tailOffset: UInt64
    let tail: Data
    var byteCount: UInt64 { tailOffset + UInt64(tail.count) }

    func read(at offset: UInt64, count: Int) throws -> Data {
        if offset >= tailOffset {
            let start = Int(offset - tailOffset)
            return tail.subdata(in: start..<(start + count))
        }
        guard offset <= UInt64(local.count), UInt64(count) <= UInt64(local.count) - offset else {
            throw ArchiveOpenError.unreadableFile
        }
        let start = Int(offset)
        return local.subdata(in: start..<(start + count))
    }
}

private func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}

private extension Data {
    mutating func writeLittleEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        let bytes = littleEndian(value)
        replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }
}
