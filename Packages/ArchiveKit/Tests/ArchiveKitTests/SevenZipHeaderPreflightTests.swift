@testable import ArchiveKit
import CZlib
import Foundation
import XCTest

final class SevenZipHeaderPreflightTests: XCTestCase {
    func testPlainDirectoryCountAfterMainStreamsIsBounded() throws {
        // One Copy pack stream and folder precede FilesInfo. File counts use the
        // variable-length 7z integer encoding, not a scan for the 0x05 marker.
        let main: [UInt8] = [0x01, 0x04, 0x06, 0, 1, 0x09, 3, 0, 0x07, 0x0b, 1, 0,
                             1, 1, 0, 0x0c, 3, 0, 0, 0x05]
        try validate(make(next: main + [0x80, 0x80, 0, 0], prefix: Data([1, 2, 3])), count: 128)
        XCTAssertThrowsError(try validate(make(next: main + [0x80, 0x81, 0, 0], prefix: Data([1, 2, 3])), count: 128)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 128))
        }
    }

    func testVerifiesStartAndNextHeaderCRCsAndOffsetBounds() throws {
        let good = make(next: [1, 5, 0, 0, 0])
        try validate(good)
        for offset in [8, 32] {
            var damaged = good
            damaged[offset] ^= 0x01
            assertCorrupted(damaged)
        }
        assertCorrupted(Data(good.dropLast()))
        assertCorrupted(make(next: [1, 5, 0, 0, 0], offset: .max))
    }

    func testRejectsOversizedRawNextHeader() {
        let next = [UInt8](repeating: 0, count: 65_602)
        let limits = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: .max, maxIndexNameBytes: 1)
        XCTAssertThrowsError(try SevenZipHeaderPreflight.validate(source: Source(bytes: make(next: next)), limits: limits)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .indexNameByteLimitExceeded(limit: 65_601))
        }
    }

    func testEncodedHeaderChecksPackedAndExpandedBudgets() throws {
        let storedChunk = Data([1, 0, 4, 1, 5, 0, 0, 0, 0])
        let descriptor = encoded(packed: [UInt8(storedChunk.count)], unpacked: [5])
        try validate(make(next: descriptor, prefix: storedChunk), count: 0)
        let fourMiB = 4 * 1_024 * 1_024
        let tooMuchPacked = encoded(packed: [0xe0, 1, 0, 64], unpacked: [64])
        XCTAssertThrowsError(try validate(make(next: tooMuchPacked, prefix: Data(count: fourMiB + 1)))) {
            XCTAssertEqual($0 as? ArchiveOpenError, .indexNameByteLimitExceeded(limit: UInt64(fourMiB)))
        }
        let tooMuchExpanded = encoded(packed: [32], unpacked: [0xe1, 1, 0, 0])
        XCTAssertThrowsError(try validate(make(next: tooMuchExpanded, prefix: Data(count: 32)))) {
            XCTAssertEqual($0 as? ArchiveOpenError, .indexNameByteLimitExceeded(limit: 16 * 1_024 * 1_024))
        }
    }

    func testCapturePreservesValidatedHeaderBytesAcrossAnInPlaceRewrite() throws {
        let payload = Data([7, 8, 9])
        let packed = Data([1, 0, 4, 1, 5, 0, 0, 0, 0])
        let prefix = payload + packed + Data([10, 11])
        let next = encoded(packed: [UInt8(packed.count)], unpacked: [5], packOffset: UInt8(payload.count))
        let original = make(next: next, prefix: prefix) + Data([12])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try ZipFile(url: url)
        let capture = try SevenZipHeaderPreflight.capture(source: file, limits: .comicBook)

        let packedStart = 32 + payload.count
        let nextStart = 32 + prefix.count
        let ranges = [0..<32, packedStart..<(packedStart + packed.count), nextStart..<(nextStart + next.count)]
        XCTAssertEqual(capture.ranges.map(\.offset), ranges.map { UInt64($0.lowerBound) })
        XCTAssertEqual(capture.ranges.map(\.bytes), ranges.map { Array(original[$0]) })

        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        try writer.write(contentsOf: Data(repeating: 0xfe, count: original.count + 1))
        var expected = Data(repeating: 0xfe, count: original.count)
        for range in ranges { expected.replaceSubrange(range, with: original[range]) }
        XCTAssertEqual(capture.byteCount, UInt64(original.count))
        for range in [0..<expected.count, 31..<(packedStart + 2), (packedStart + 1)..<(nextStart + 1)] {
            XCTAssertEqual(try capture.read(at: UInt64(range.lowerBound), count: range.count), expected.subdata(in: range))
        }
        XCTAssertEqual(try capture.read(at: capture.byteCount, count: 0), Data())
        XCTAssertThrowsError(try capture.read(at: capture.byteCount, count: 1))
    }

    func testCapturePreservesErrorsFromGapReads() throws {
        let bytes = make(next: [1, 5, 0, 0, 0], prefix: Data(count: 2))
        let source = Source(bytes: bytes) { offset in
            if offset == 32 { throw CancellationError() }
            if offset == 33 { throw ArchiveOpenError.unreadableFile }
        }
        let capture = try SevenZipHeaderPreflight.capture(source: source, limits: .comicBook)
        XCTAssertThrowsError(try capture.read(at: 31, count: 2)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try capture.read(at: 33, count: 2)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .unreadableFile)
        }
    }

    func testCompressedDirectoryChecksDecodedFileCount() throws {
        // Two empty files named page-01.png and page-02.png. Both coders use
        // the same range-coded bytes and a 4 KiB dictionary.
        let chunk: [UInt8] = [
            0x00, 0x00, 0x81, 0x7a, 0x94, 0x9d, 0xf2, 0xbd, 0xa8, 0x65, 0x77, 0x8d,
            0xe0, 0x54, 0xb1, 0xa8, 0x64, 0xe9, 0xe7, 0x5a, 0x71, 0xf0, 0x0b, 0xfe,
            0xe0, 0xd9, 0x39, 0xad, 0xa7, 0x32, 0xd7, 0xac, 0xc4, 0x8d, 0x99, 0xc3,
            0x6c, 0xf7, 0x14, 0xa4, 0x4c, 0x00, 0x00
        ]
        let lzma: [UInt8] = [0x23, 3, 1, 1, 5, 0x5d, 0, 0x10, 0, 0]
        let lzma2: [UInt8] = [0x21, 0x21, 1, 0]
        let packet: [UInt8] = [0xe0, 0, 61, 0, UInt8(chunk.count - 1), 0x5d] + chunk + [0]
        let withEndMarker = Array(chunk.prefix(39)) + [0xaa, 0x7d, 0x53, 0xff, 0xff, 0xfd, 0x06, 0x54, 0]
        for (coder, payload) in [(lzma, chunk), (lzma, withEndMarker), (lzma2, packet)] {
            // The folder CRC covers all 62 decoded bytes, including the names after FilesInfo.
            let next = encoded(packed: [UInt8(payload.count)], unpacked: [62], coder: coder,
                               folderDigest: [0x0a, 1, 0xc6, 0x06, 0x39, 0xe4])
            let archive = make(next: next, prefix: Data(payload))
            try validate(archive, count: 2)
            XCTAssertThrowsError(try validate(archive, count: 1)) {
                XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 1))
            }
            let short = encoded(packed: [UInt8(payload.count)], unpacked: [61], coder: coder)
            assertCorrupted(make(next: short, prefix: Data(payload)))
        }
    }

    func testCopyEncodedHeaderStillChecksFileCount() throws {
        let raw = Data([1, 5, 2, 0, 0])
        let next: [UInt8] = [0x17, 6, 0, 1, 9, 5, 0, 7, 0x0b, 1, 0, 1, 1, 0, 0x0c, 5, 0, 0]
        try validate(make(next: next, prefix: raw), count: 2)
        XCTAssertThrowsError(try validate(make(next: next, prefix: raw), count: 1)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 1))
        }
    }

    func testCopyEncodedHeaderChecksEachDeclaredPayloadCRC() throws {
        let raw = Data([1, 5, 0, 0, 0])
        let checksum = crc(raw)
        let packDigest = [UInt8]([0x0a, 1] + littleEndian(checksum))
        let folderDigest = [UInt8]([0x0a, 0, 0x80] + littleEndian(checksum))
        let badFolderDigest = [UInt8]([0x0a, 0, 0x80] + littleEndian(checksum ^ 1))

        func descriptor(pack: [UInt8] = [], folder: [UInt8] = []) -> [UInt8] {
            [0x17, 6, 0, 1, 9, 5] + pack + [0, 7, 0x0b, 1, 0, 1, 1, 0, 0x0c, 5] + folder + [0, 0]
        }

        // Change the file count to another allowed value without changing the descriptor CRC.
        var modified = raw
        modified[2] = 1
        for next in [descriptor(pack: packDigest), descriptor(folder: folderDigest)] {
            try validate(make(next: next, prefix: raw))
            assertCorrupted(make(next: next, prefix: modified))
        }
        try validate(make(next: descriptor(pack: packDigest, folder: [0x0a, 0, 0]), prefix: raw))
        assertCorrupted(make(next: descriptor(pack: packDigest, folder: badFolderDigest), prefix: raw))
    }

    private func encoded(packed: [UInt8], unpacked: [UInt8], packOffset: UInt8 = 0, coder: [UInt8] = [0x21, 0x21, 1, 0],
                         folderDigest: [UInt8] = []) -> [UInt8] {
        let packInfo: [UInt8] = [0x17, 6, packOffset, 1, 9] + packed + [0]
        let unpackInfo: [UInt8] = [7, 0x0b, 1, 0, 1] + coder + [0x0c] + unpacked
        return packInfo + unpackInfo + folderDigest + [0, 0]
    }

    private func validate(_ bytes: Data, count: UInt64 = 20_000) throws {
        let limits = ArchiveOpenLimits(maxEntryCount: count, maxTotalUncompressedBytes: .max, maxIndexNameBytes: 16 * 1_024 * 1_024)
        try SevenZipHeaderPreflight.validate(source: Source(bytes: bytes), limits: limits)
    }

    private func assertCorrupted(_ bytes: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try validate(bytes), file: file, line: line) {
            XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive, file: file, line: line)
        }
    }

    private func make(next: [UInt8], prefix: Data = Data(), offset: UInt64? = nil) -> Data {
        var start = Data()
        start += littleEndian(offset ?? UInt64(prefix.count))
        start += littleEndian(UInt64(next.count))
        start += littleEndian(crc(Data(next)))
        return Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c, 0, 4]) +
            littleEndian(crc(start)) + start + prefix + Data(next)
    }

    private func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private func crc(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
    }

    private struct Source: RandomAccessByteSource {
        let bytes: Data
        var checkRead: @Sendable (UInt64) throws -> Void = { _ in }
        var byteCount: UInt64 { UInt64(bytes.count) }
        func read(at offset: UInt64, count: Int) throws -> Data {
            try checkRead(offset)
            return bytes.subdata(in: Int(offset)..<(Int(offset) + count))
        }
    }
}
