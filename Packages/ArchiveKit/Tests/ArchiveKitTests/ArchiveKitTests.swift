import ArchiveKit
import Foundation
import XCTest

final class ArchiveKitTests: XCTestCase {
    private let limits = ArchiveOpenLimits(maxEntryCount: 10, maxTotalUncompressedBytes: 100)

    func testListPreservesKindsAndStableIDsEvenWhenPathsRepeat() throws {
        let first = ArchiveEntry(path: "images/1.jpg", kind: .file)
        let second = ArchiveEntry(path: first.path, kind: .file)
        let directory = ArchiveEntry(path: "images", kind: .directory)
        let archive: any ArchiveReading = try InMemoryArchive(entries: [
            .init(entry: first, bytes: Data([1])),
            .init(entry: second, bytes: Data([2])),
            .init(entry: directory),
        ], limits: limits)

        XCTAssertEqual(try archive.listEntries(), [first, second, directory])
        XCTAssertEqual(try archive.listEntries().map(\.id), [first.id, second.id, directory.id])
        XCTAssertEqual(try archive.readEntry(id: first.id, maxOutputBytes: 1), Data([1]))
        XCTAssertEqual(try archive.readEntry(id: second.id, maxOutputBytes: 1), Data([2]))
    }

    func testImagePagesFilterAndSortNumericNames() throws {
        let cover = ArchiveEntry(path: "volume/page1.png", kind: .file)
        let archive: any ArchiveReading = try InMemoryArchive(entries: [
            .init(entry: .init(path: "volume/page10.jpg", kind: .file)),
            .init(entry: .init(path: "volume/page2.JPG", kind: .file)),
            .init(entry: cover),
            .init(entry: .init(path: cover.path, kind: .file)),
            .init(entry: .init(path: "volume/info.txt", kind: .file)),
            .init(entry: .init(path: "volume/page0.jpg", kind: .directory)),
            .init(entry: .init(path: "volume/page3.jpg", kind: .other)),
        ], limits: limits)

        XCTAssertEqual(try archive.imagePages().map(\.path), [
            "volume/page1.png", "volume/page1.png", "volume/page2.JPG", "volume/page10.jpg",
        ])
        XCTAssertEqual(try archive.firstImagePage()?.id, cover.id)
    }

    func testReadEnforcesOutputCapAndRejectsMissingOrNonFileIDs() throws {
        let page = ArchiveEntry(path: "images/1.jpg", kind: .file)
        let directory = ArchiveEntry(path: "images", kind: .directory)
        let missing = ArchiveEntry.ID()
        let archive: any ArchiveReading = try InMemoryArchive(entries: [
            .init(entry: page, bytes: Data([1, 2])),
            .init(entry: directory),
        ], limits: limits)
        XCTAssertEqual(try archive.readEntry(id: page.id, maxOutputBytes: 2), Data([1, 2]))
        XCTAssertThrowsError(try archive.readEntry(id: page.id, maxOutputBytes: 1)) { error in
            XCTAssertEqual(error as? ArchiveReadError, .outputLimitExceeded(limit: 1))
        }
        XCTAssertThrowsError(try archive.readEntry(id: missing, maxOutputBytes: 2)) { error in
            XCTAssertEqual(error as? ArchiveReadError, .entryNotFound(missing))
        }
        XCTAssertThrowsError(try archive.readEntry(id: directory.id, maxOutputBytes: 2)) { error in
            XCTAssertEqual(error as? ArchiveReadError, .entryIsNotFile(directory.id))
        }
    }

    func testStreamingComicConsumesEveryMemberOnceEvenAfterAReadableOrOversizedPage() throws {
        var result = StreamingComicValidation.noPages
        var consumed: [String] = []
        var probed: [String] = []
        func member(_ path: String, size: UInt64, decodable: Bool = false, corrupt: Bool = false) throws {
            func consumeToEOF() throws {
                consumed.append(path)
                if corrupt { throw ArchiveReadError.checksumMismatch }
            }
            try result.consume(ArchiveEntry(path: path, kind: .file), size: size, maxPageBytes: 4) {
                try consumeToEOF()
                probed.append(path)
                return decodable
            } drain: {
                try consumeToEOF()
            }
        }
        try member("notes.txt", size: 8)
        XCTAssertEqual(result, .noPages)
        try member("01.jpg", size: 1)
        XCTAssertEqual(result, .unreadablePages)
        try member("02.PNG", size: 4, decodable: true)
        try member("03.gif", size: 2)
        XCTAssertEqual(result, .readable)
        try member("04.webp", size: 5)
        try member("05.jpg", size: 3, decodable: true)
        XCTAssertEqual(result, .pageTooLarge)
        XCTAssertThrowsError(try member("tail.txt", size: 1, corrupt: true)) {
            XCTAssertEqual($0 as? ArchiveReadError, .checksumMismatch)
        }
        XCTAssertEqual(consumed, ["notes.txt", "01.jpg", "02.PNG", "03.gif", "04.webp", "05.jpg", "tail.txt"])
        XCTAssertEqual(probed, ["01.jpg", "02.PNG"])
    }

    func testOpenRejectsUnsafePathsAndLinks() {
        for path in ["/outside.png", "../outside.png", "images/../outside.png", "images\\..\\outside.png",
                     "C:/outside.png", "/\u{301}outside.png"] {
            let entry = ArchiveEntry(path: path, kind: .file)
            XCTAssertThrowsError(try InMemoryArchive(entries: [.init(entry: entry)], limits: limits), path) { error in
                XCTAssertEqual(error as? ArchiveOpenError, .unsafePath(path))
            }
        }
        let linkKinds: [ArchiveEntry.Kind] = [.symlink, .hardlink]
        for kind in linkKinds {
            let entry = ArchiveEntry(path: "images/outside.png", kind: kind)
            XCTAssertThrowsError(try InMemoryArchive(entries: [.init(entry: entry)], limits: limits)) { error in
                XCTAssertEqual(error as? ArchiveOpenError, .disallowedLink(entry.path))
            }
        }
    }

    func testOpenEnforcesEntryCountAndCumulativeUncompressedBytes() throws {
        let entries: [InMemoryArchive.Record] = [
            .init(entry: .init(path: "1.jpg", kind: .file), bytes: Data([1, 2])),
            .init(entry: .init(path: "2.jpg", kind: .file), bytes: Data([3, 4])),
        ]
        let exact = ArchiveOpenLimits(maxEntryCount: 2, maxTotalUncompressedBytes: 4)
        XCTAssertEqual(try InMemoryArchive(entries: entries, limits: exact).listEntries().count, 2)
        let tooFew = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 4)
        XCTAssertThrowsError(try InMemoryArchive(entries: entries, limits: tooFew)) { error in
            XCTAssertEqual(error as? ArchiveOpenError, .entryCountLimitExceeded(limit: 1))
        }
        let tooSmall = ArchiveOpenLimits(maxEntryCount: 2, maxTotalUncompressedBytes: 3)
        XCTAssertThrowsError(try InMemoryArchive(entries: entries, limits: tooSmall)) { error in
            XCTAssertEqual(error as? ArchiveOpenError, .totalUncompressedLimitExceeded(limit: 3))
        }
    }
}
