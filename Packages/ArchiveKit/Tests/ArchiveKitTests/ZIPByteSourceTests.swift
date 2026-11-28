import ArchiveKit
import Foundation
import XCTest

final class ZIPByteSourceTests: XCTestCase {
    func testOpenReadsOnlyMetadataAndEntryReadStaysInItsLocalRecord() throws {
        let first = ZipFixture.Entry("one.jpg", Data([1, 2, 3]))
        let second = ZipFixture.Entry("two.jpg", Data([4, 5, 6, 7]))
        let secondStart = localRecordLength(first)
        let directoryStart = secondStart + localRecordLength(second)

        for (zip64, comment) in [(false, Data()), (false, Data(repeating: 1, count: 67)),
                                 (true, Data(repeating: 2, count: 97))] {
            let bytes = try ZipFixture.make([first, second], zip64: zip64, comment: comment)
            let source = RecordingSource(bytes)
            let reader = try ZipArchiveReader(source: source, limits: .comicBook)
            let pages = try reader.imagePages()
            XCTAssertEqual(pages.map(\.path), ["one.jpg", "two.jpg"])
            let openReads = source.reads
            XCTAssertTrue(openReads.allSatisfy { $0.lowerBound >= directoryStart && $0.upperBound <= bytes.count })
            XCTAssertTrue(openReads.contains { $0.contains(directoryStart) })
            let eocd = bytes.count - comment.count - 22
            XCTAssertTrue(openReads.contains { $0.contains(eocd) })
            if zip64 {
                XCTAssertTrue(openReads.contains { $0.contains(eocd - 20) })
                XCTAssertTrue(openReads.contains { $0.contains(eocd - 20 - 56) })
            }

            let entry = try XCTUnwrap(pages.last)
            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 4), second.plain)
            let entryReads = source.reads.dropFirst(openReads.count)
            XCTAssertTrue(entryReads.allSatisfy { $0.lowerBound >= secondStart && $0.upperBound <= directoryStart })
            XCTAssertEqual(Set(entryReads.flatMap { $0 }), Set(secondStart..<directoryStart))
        }
    }

    func testCommentedEmptyDirectoryDoesNotReadUnreferencedLocalRecord() throws {
        let orphan = ZipFixture.Entry("orphan.jpg", Data(repeating: 42, count: 60))
        let directoryStart = localRecordLength(orphan)
        let localRecord = try ZipFixture.make([orphan]).prefix(directoryStart)

        for commentLength in [1, 67] {
            var endRecord = try ZipFixture.make([], comment: Data(repeating: 1, count: commentLength))
            // The empty directory starts at the EOCD, immediately after the unreferenced record.
            withUnsafeBytes(of: UInt32(directoryStart).littleEndian) {
                endRecord.replaceSubrange(16..<20, with: $0)
            }
            let source = RecordingSource(localRecord + endRecord, failAt: directoryStart - 1, failure: .throwing)
            let reader = try ZipArchiveReader(source: source, limits: .comicBook)
            XCTAssertEqual(try reader.listEntries(), [])
            XCTAssertTrue(source.reads.allSatisfy { $0.lowerBound >= directoryStart })
        }
    }

    func testShortReadFailsAtOpenAndDuringEntryRead() throws {
        try assertSourceFailure(.short, openError: .corruptedArchive, readError: .corruptedEntry)
    }

    func testCallerCapRejectsStoredAndDeflatedEntriesWithoutReadingTheirPayload() throws {
        for method: UInt16 in [0, 8] {
            let page = ZipFixture.Entry("page.jpg", Data(repeating: 42, count: 200_000), method: method)
            let source = RecordingSource(try ZipFixture.make([page]))
            let reader = try ZipArchiveReader(source: source, limits: .comicBook)
            let id = try XCTUnwrap(reader.listEntries().first?.id)
            let payloadStart = 30 + page.name.count
            let readsBefore = source.reads.count

            XCTAssertThrowsError(try reader.readEntry(id: id, maxOutputBytes: 80_000)) {
                XCTAssertEqual($0 as? ArchiveReadError, .outputLimitExceeded(limit: 80_000))
            }
            let payloadBytes = source.reads.dropFirst(readsBefore).reduce(0) {
                $0 + max(0, $1.upperBound - max(payloadStart, $1.lowerBound))
            }
            XCTAssertEqual(payloadBytes, 0, "ZIP method \(method)")
        }
    }

    func testThrowingSourceFailsAtOpenAndDuringEntryRead() throws {
        try assertSourceFailure(.throwing, openError: .unreadableFile, readError: .unreadableFile)
    }

    private func assertSourceFailure(
        _ failure: RecordingSource.Failure, openError: ArchiveOpenError, readError: ArchiveReadError
    ) throws {
        let page = ZipFixture.Entry("page.jpg", Data(repeating: 42, count: 70_000))
        let bytes = try ZipFixture.make([page])
        let opening: any ArchiveOpening = ArchiveOpener(
            source: RecordingSource(bytes, failAt: bytes.count - 1, failure: failure)
        )
        XCTAssertThrowsError(try opening.open(limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, openError)
        }
        let source = RecordingSource(bytes, failAt: localRecordLength(page) - 1, failure: failure)
        let reader = try ArchiveOpener(source: source).open(limits: .comicBook)
        let entry = try XCTUnwrap(reader.listEntries().first)
        XCTAssertThrowsError(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(page.plain.count))) {
            XCTAssertEqual($0 as? ArchiveReadError, readError)
        }
    }

    private func localRecordLength(_ entry: ZipFixture.Entry) -> Int {
        // These fixtures have a fixed local header, name and uncompressed payload, with no extras.
        30 + entry.name.count + entry.plain.count
    }
}

private final class RecordingSource: RandomAccessByteSource, @unchecked Sendable {
    enum Failure {
        case short, throwing
    }

    private enum ReadError: Error {
        case unavailable
    }

    private let bytes: Data
    private let failAt: Int?
    private let failure: Failure
    private let lock = NSLock()
    private var ranges: [Range<Int>] = []

    init(_ bytes: Data, failAt: Int? = nil, failure: Failure = .short) {
        self.bytes = bytes
        self.failAt = failAt
        self.failure = failure
    }

    var byteCount: UInt64 { UInt64(bytes.count) }
    var reads: [Range<Int>] { lock.withLock { ranges } }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, offset <= byteCount, UInt64(count) <= byteCount - offset else {
            throw ReadError.unavailable
        }
        let range = Int(offset)..<(Int(offset) + count)
        lock.withLock { ranges.append(range) }
        if let failAt, range.contains(failAt) {
            switch failure {
            case .short: return bytes[range].dropLast()
            case .throwing: throw ReadError.unavailable
            }
        }
        return bytes[range]
    }
}
