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

    func testLargeDirectoryUsesBoundedReadsAndPreservesEntries() throws {
        let paths = (0..<1_500).map { String(format: "folder%03d/image%05d.jpg", $0 / 100, $0) }
        let fixtures = paths.map { ZipFixture.Entry($0, Data([42])) }
        let bytes = try ZipFixture.make(fixtures)
        let directoryStart = fixtures.reduce(0) { $0 + localRecordLength($1) }
        let directoryEnd = bytes.count - 22
        let source = RecordingSource(bytes)

        let reader = try ZipArchiveReader(source: source, limits: .comicBook)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), paths)
        XCTAssertTrue(entries.allSatisfy { $0.kind == .file && reader.declaredSize(id: $0.id) == 1 })
        XCTAssertLessThanOrEqual(source.reads.count, 10)
        XCTAssertEqual(source.reads.first, directoryEnd..<bytes.count)
        let directoryReads = source.reads.dropFirst()
        XCTAssertTrue(directoryReads.allSatisfy {
            $0.lowerBound >= directoryStart && $0.upperBound <= directoryEnd && $0.count <= 64 * 1_024
        })
        XCTAssertEqual(directoryReads.reduce(0) { $0 + $1.count }, directoryEnd - directoryStart)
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

    func testRejectedZIP32AndZIP64DirectoriesCapFollowUpReads() throws {
        let first = ZipFixture.Entry("p.jpg", Data([42]))
        let budget = Int(UInt16.max)
        let policies: [(ArchiveOpenLimits, ArchiveOpenError)] = [
            (.init(maxEntryCount: 1, maxTotalUncompressedBytes: .max), .entryCountLimitExceeded(limit: 1)),
            (.init(maxEntryCount: .max, maxTotalUncompressedBytes: 2), .totalUncompressedLimitExceeded(limit: 2)),
            (.init(maxEntryCount: .max, maxTotalUncompressedBytes: .max, maxEntryBytes: 1), .entryTooLarge(limit: 1)),
            (.init(maxEntryCount: .max, maxTotalUncompressedBytes: .max, maxPathBytes: 5), .pathByteLimitExceeded(limit: 5)),
        ]
        let declaredCounts: [UInt16?] = [nil, 1]
        for zip64 in [false, true] {
            var rejected = ZipFixture.Entry("over-limit.jpg", Data([1, 2]))
            rejected.zip64 = zip64
            let inspectedLength = 2 * 46 + first.name.count + rejected.name.count + (zip64 ? 28 : 0)
            for suffixSize in (budget - 1)...(budget + 1) {
                let padding = paddedEntry(centralLength: suffixSize)
                let entries = [first, rejected, padding, .init("last.jpg")]
                let directoryStart = entries.reduce(0) { $0 + localRecordLength($1) } + (zip64 ? 20 : 0)
                let followUpStart = directoryStart + inspectedLength
                for declaredCount in declaredCounts {
                    let bytes = try ZipFixture.make(entries, zip64: zip64, declaredCount: declaredCount)
                    let directoryEnd = bytes.count - (zip64 ? 98 : 22)
                    for (limits, error) in policies {
                        let source = ArchivePropertySource(bytes, watching: followUpStart..<directoryEnd)
                        let clue = "ZIP64=\(zip64) suffix=\(suffixSize) reported=\(String(describing: declaredCount)) \(error)"
                        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits), clue) {
                            XCTAssertEqual($0 as? ArchiveOpenError, error, clue)
                        }
                        let followUpBytes = source.watchedBytes
                        XCTAssertGreaterThan(followUpBytes, 0, clue)
                        XCTAssertLessThanOrEqual(followUpBytes, budget, clue)
                    }
                }
            }
        }
    }

    func testRejectedDirectoryChargesPrefetchedCommentBytes() throws {
        let first = ZipFixture.Entry("p.jpg")
        let entries = [first] + (0..<100).map { ZipFixture.Entry("page\($0).jpg") }
        let directoryStart = entries.reduce(0) { $0 + localRecordLength($1) }
        let followUpStart = directoryStart + 46 + first.name.count
        let commentCount = 65_000
        var bytes = try ZipFixture.make(entries)
        bytes.setPropertyLE(UInt16(commentCount), at: directoryStart + 32)
        bytes.insert(contentsOf: Data(count: commentCount), at: followUpStart)
        let directoryEnd = bytes.count - 22
        bytes.setPropertyLE(UInt32(directoryEnd - directoryStart), at: directoryEnd + 12)
        let source = ArchivePropertySource(bytes, watching: followUpStart..<directoryEnd)
        let limits = ArchiveOpenLimits(maxEntryCount: 0, maxTotalUncompressedBytes: .max)

        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 0))
        }
        XCTAssertLessThanOrEqual(source.watchedBytes, Int(UInt16.max))
    }

    func testRejectedCommentCandidatesStillDistinguishValidAndInvalidFraming() throws {
        let page = ZipFixture.Entry("page.jpg", Data([42]))
        let first = ZipFixture.Entry("decoy.jpg")
        let rejected = ZipFixture.Entry("over-limit.jpg")
        let last = ZipFixture.Entry("last.jpg")
        let inspectedLength = 2 * 46 + first.name.count + rejected.name.count
        let lastLength = 46 + last.name.count
        let limits = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: .max)
        let budget = Int(UInt16.max)
        for zip64 in [false, true] {
            let commentStart = try ZipFixture.make([page], zip64: zip64).count
            let endRecordsLength = zip64 ? 98 : 22
            for commentLength in [512, budget] {
                let padding = paddedEntry(centralLength: commentLength - endRecordsLength - inspectedLength - lastLength)
                let entries = [first, rejected, padding, last]
                let localLength = entries.reduce(0) { $0 + localRecordLength($1) }
                let decoy = try ZipFixture.make(entries, zip64: zip64)
                var comment = Data(decoy.dropFirst(localLength))
                let directoryLength = comment.count - endRecordsLength
                if zip64 {
                    comment.setPropertyLE(UInt64(commentStart), at: directoryLength + 48)
                    comment.setPropertyLE(UInt64(commentStart + directoryLength), at: directoryLength + 64)
                } else {
                    comment.setPropertyLE(UInt32(commentStart), at: directoryLength + 16)
                }
                let followUpRange = (commentStart + inspectedLength)..<(commentStart + directoryLength)
                for malformed in [false, true] {
                    var candidate = comment
                    if malformed { candidate[directoryLength - lastLength] = 0 }
                    let bytes = try ZipFixture.make([page], zip64: zip64, comment: candidate)
                    let source = ArchivePropertySource(bytes, watching: followUpRange)
                    let clue = "ZIP64=\(zip64) comment=\(commentLength) malformed=\(malformed)"
                    if malformed {
                        let reader = try ZipArchiveReader(source: source, limits: limits)
                        XCTAssertEqual(try reader.listEntries().map(\.path), ["page.jpg"], clue)
                    } else {
                        XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: limits), clue) {
                            XCTAssertEqual($0 as? ArchiveOpenError, .entryCountLimitExceeded(limit: 1), clue)
                        }
                    }
                    let eocdSearchBytes = malformed ? followUpRange.count : 0
                    let followUpBytes = source.watchedBytes - eocdSearchBytes
                    XCTAssertGreaterThan(followUpBytes, 0, clue)
                    XCTAssertLessThanOrEqual(followUpBytes, budget, clue)
                }
            }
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

    func testLargeStoredEntryUsesBoundedReadsAndChecksTheLastChunk() throws {
        let stride = 512 * 1_024
        let page = ZipFixture.Entry("page.jpg", Data(repeating: 42, count: 2 * stride + 17))
        let start = 30 + page.name.count
        let end = start + page.plain.count
        var bytes = try ZipFixture.make([page])
        let source = RecordingSource(bytes)
        let reader = try ZipArchiveReader(source: source, limits: .comicBook)
        let id = try XCTUnwrap(reader.listEntries().first?.id)
        let readsBefore = source.reads.count

        XCTAssertEqual(try reader.readEntry(id: id, maxOutputBytes: UInt64(page.plain.count)), page.plain)
        let payloadReads = source.reads.dropFirst(readsBefore).filter { $0.overlaps(start..<end) }
        XCTAssertEqual(payloadReads, [
            start..<(start + stride), (start + stride)..<(start + 2 * stride), (start + 2 * stride)..<end,
        ])

        bytes[end - 1] ^= 1
        let corrupt = try ZipArchiveReader(source: RecordingSource(bytes), limits: .comicBook)
        let corruptID = try XCTUnwrap(corrupt.listEntries().first?.id)
        XCTAssertThrowsError(try corrupt.readEntry(id: corruptID, maxOutputBytes: UInt64(page.plain.count))) {
            XCTAssertEqual($0 as? ArchiveReadError, .checksumMismatch)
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
        30 + entry.name.count + entry.plain.count
    }

    private func paddedEntry(centralLength: Int) -> ZipFixture.Entry {
        var entry = ZipFixture.Entry("padding.bin")
        let extraPayloadLength = centralLength - 46 - entry.name.count - 4
        entry.centralExtra = propertyLE(UInt16(0xCAFE)) + propertyLE(UInt16(extraPayloadLength))
            + Data(count: extraPayloadLength)
        return entry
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
