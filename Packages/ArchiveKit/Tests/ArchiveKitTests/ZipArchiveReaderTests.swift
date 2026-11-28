import ArchiveKit
import Foundation
import XCTest

final class ZipArchiveReaderTests: XCTestCase {
    private let unlimited = ArchiveOpenLimits(maxEntryCount: .max, maxTotalUncompressedBytes: .max)

    func testIndexBudgetsBoundRawNamesComponentsAndUnicodeOverrides() throws {
        let limits = ArchiveOpenLimits(maxEntryCount: 4, maxTotalUncompressedBytes: 0,
                                       maxPathBytes: 10, maxPathComponents: 2, maxIndexNameBytes: 15)
        assertOpenError(try ZipFixture.make([.init("12345678901")]),
                        .pathByteLimitExceeded(limit: 10), limits: limits)
        assertOpenError(try ZipFixture.make([.init("a/b/c")]),
                        .pathComponentLimitExceeded(limit: 2), limits: limits)
        let ignored = ZipFixture.Entry("._12345678")
        let exact = try ZipFixture.make([ignored, .init("a/bb/")])
        XCTAssertEqual(try open(exact, limits: limits).listEntries().map(\.path), ["a/bb/"])
        assertOpenError(try ZipFixture.make([ignored, .init("a/bbb/")]),
                        .indexNameByteLimitExceeded(limit: 15), limits: limits)

        var alias = ZipFixture.Entry("legacy")
        alias.centralExtra = ZipFixture.unicodePath("12345678901", original: alias.name)
        assertOpenError(try ZipFixture.make([alias]), .pathByteLimitExceeded(limit: 10), limits: limits)
        alias.centralExtra = ZipFixture.unicodePath("x/y/z", original: alias.name)
        assertOpenError(try ZipFixture.make([alias]), .pathComponentLimitExceeded(limit: 2), limits: limits)
        alias.centralExtra = ZipFixture.unicodePath("1234567890", original: alias.name)
        assertOpenError(try ZipFixture.make([alias]), .indexNameByteLimitExceeded(limit: 15), limits: limits)
    }

    func testComicListsVisibleEntriesAndReadsStoreAndDeflate() throws {
        let deflated = Data(repeating: 42, count: 2_000)
        let archive = try ZipFixture.make([
            .init("vol10/1.jpg", Data([10])),
            .init("vol2/"), .init("vol2/10.jpg", Data([1, 0])),
            .init("vol2/2.JPG", deflated, method: 8), .init("vol2/1.webp", Data([1])),
            .init("vol2/.DS_Store"), .init("vol2/._1.webp"),
            .init("__MACOSX/"), .init("__MACOSX/anything.png"),
            .init("notes.txt"),
        ])
        let reader = try ZipArchiveFile(fileURL: fixtureURL(archive)).open(limits: .comicBook)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), [
            "vol10/1.jpg", "vol2/", "vol2/10.jpg", "vol2/2.JPG", "vol2/1.webp", "notes.txt",
        ])
        XCTAssertEqual(try reader.listEntries().map(\.id), entries.map(\.id))
        XCTAssertEqual(entries[1].kind, .directory)
        XCTAssertEqual(try reader.imagePages().map(\.path), ["vol2/1.webp", "vol2/2.JPG", "vol2/10.jpg", "vol10/1.jpg"])
        XCTAssertEqual(try reader.readEntry(id: entries[2].id, maxOutputBytes: 2), Data([1, 0]))
        XCTAssertEqual(try reader.readEntry(id: entries[3].id, maxOutputBytes: 2_000), deflated)
        XCTAssertThrowsError(try reader.readEntry(id: entries[1].id, maxOutputBytes: .max)) {
            XCTAssertEqual($0 as? ArchiveReadError, .entryIsNotFile(entries[1].id))
        }
        let missing = ArchiveEntry.ID()
        XCTAssertThrowsError(try reader.readEntry(id: missing, maxOutputBytes: .max)) {
            XCTAssertEqual($0 as? ArchiveReadError, .entryNotFound(missing))
        }
    }

    func testEmptyArchivesAndEmptyFiles() throws {
        XCTAssertEqual(try open(ZipFixture.make([])).listEntries(), [])
        let reader = try open(ZipFixture.make([.init("a"), .init("b", method: 8)]))
        for entry in try reader.listEntries() {
            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 0), Data())
        }
    }

    func testDataDescriptorsWithAndWithoutSignature() throws {
        var store = ZipFixture.Entry("a.jpg", Data([1, 2, 3]))
        store.descriptor = .unsigned
        var deflated = ZipFixture.Entry("b.jpg", Data(repeating: 4, count: 145_000), method: 8)
        deflated.descriptor = .signed
        let reader = try open(ZipFixture.make([store, deflated]))
        let entries = try reader.listEntries()
        XCTAssertEqual(try reader.readEntry(id: entries[0].id, maxOutputBytes: 3), store.plain)
        XCTAssertEqual(try reader.readEntry(id: entries[1].id, maxOutputBytes: 145_000), deflated.plain)
    }

    func testZip64CentralDirectoryAndWideDescriptor() throws {
        var stored = ZipFixture.Entry("a.jpg", Data([9]))
        stored.zip64 = true
        var deflated = ZipFixture.Entry("b.jpg", Data([1, 2]), method: 8)
        deflated.zip64 = true
        deflated.descriptor = .signed
        let reader = try open(ZipFixture.make([stored, deflated], zip64: true))
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(try reader.readEntry(id: entries[0].id, maxOutputBytes: 1), stored.plain)
        XCTAssertEqual(try reader.readEntry(id: entries[1].id, maxOutputBytes: 2), deflated.plain)
    }

    func testEOCDWithMaximumComment() throws {
        var comment = Data(repeating: 1, count: 65_535)
        comment.replaceSubrange(50_000..<50_004, with: [0x50, 0x4b, 0x05, 0x06])
        let reader = try open(ZipFixture.make([.init("a.jpg")], comment: comment))
        XCTAssertEqual(try reader.listEntries().map(\.path), ["a.jpg"])
    }

    func testNonZipUnreadableAndTruncatedFilesHaveTypedErrors() throws {
        assertOpenError(Data("not a ZIP file".utf8), .notZipArchive)
        let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try ZipArchiveReader(fileURL: absent, limits: unlimited)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .unreadableFile)
        }
        let archive = try ZipFixture.make([.init("a.jpg")])
        assertOpenError(Data(archive.dropLast()), .corruptedArchive)
        var brokenCentral = archive
        brokenCentral[35] = 0
        assertOpenError(brokenCentral, .corruptedArchive)
    }

    func testRejectsSymbolicLinkToZipArchive() throws {
        let target = try fixtureURL(ZipFixture.make([.init("page.jpg")]))
        let link = target.deletingLastPathComponent().appendingPathComponent("linked.cbz")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try ZipArchiveReader(fileURL: link, limits: unlimited)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .unreadableFile)
        }
    }

    func testRejectsMultiDiskArchivesAndInconsistentCounts() throws {
        assertOpenError(try ZipFixture.make([], disk: 1), .unsupportedArchive)
        var split = ZipFixture.Entry("a.jpg")
        split.disk = 1
        assertOpenError(try ZipFixture.make([split]), .unsupportedArchive)
        let entries: [ZipFixture.Entry] = [.init("a"), .init("b")]
        for forged: UInt16 in [0, 1, 3] {
            assertOpenError(try ZipFixture.make(entries, declaredCount: forged), .corruptedArchive)
        }
        assertOpenError(try ZipFixture.make(entries, zip64: true, declaredCount: 3), .corruptedArchive)
    }

    func testChecksumsAreVerifiedForBothMethods() throws {
        for method: UInt16 in [0, 8] {
            var entry = ZipFixture.Entry("page.jpg", Data([1, 2, 3]), method: method)
            entry.declaredCRC = 0
            try assertReadError(entry, .checksumMismatch)
        }
    }

    func testInvalidTruncatedAndOverlongDeflateSpans() throws {
        var entry = ZipFixture.Entry("page.jpg", Data(repeating: 1, count: 90_000), method: 8)
        let compressed = try ZipFixture.deflate(entry.plain)
        for span in [Data([0xff, 0xff, 0xff]), Data(compressed.dropLast()), compressed + Data([0x00])] {
            entry.compressed = span
            try assertReadError(entry, .corruptedEntry)
        }
        entry.compressed = compressed
        entry.declaredCompressedSize = UInt64(compressed.count + 1)
        try assertReadError(entry, .corruptedEntry)
        entry.declaredCompressedSize = nil
        entry.declaredSize = UInt64(entry.plain.count + 1)
        try assertReadError(entry, .corruptedEntry)
    }

    func testValidatesLocalHeaderOnlyWhenReading() throws {
        var wrongName = ZipFixture.Entry("page.jpg", Data([1, 2]))
        wrongName.localName = Array("evil.jpg".utf8)
        var wrongFlags = ZipFixture.Entry("page.jpg", Data([1, 2]))
        wrongFlags.localFlags = 0x0800
        var wrongMethod = ZipFixture.Entry("page.jpg", Data([1, 2]))
        wrongMethod.localMethod = 8
        var wrongCRC = ZipFixture.Entry("page.jpg", Data([1, 2]))
        wrongCRC.localCRC = 0
        var wrongSize = ZipFixture.Entry("page.jpg", Data([1, 2]))
        wrongSize.localSize = 1
        for entry in [wrongName, wrongFlags, wrongMethod, wrongCRC, wrongSize] {
            try assertReadError(entry, .corruptedEntry)
        }
    }

    func testEncryptedEntriesRejectedExceptIgnoredMetadata() throws {
        var encrypted = ZipFixture.Entry("page.jpg")
        for flag: UInt16 in [1, 0x0040] {
            encrypted.flags = flag
            assertOpenError(try ZipFixture.make([encrypted]), .encryptedArchive)
        }
        assertOpenError(try ZipFixture.make([.init("page.jpg", method: 99)]), .encryptedArchive)
        encrypted.name = Array("._page.jpg".utf8)
        XCTAssertEqual(try open(ZipFixture.make([encrypted])).listEntries(), [])
    }

    func testUnsupportedCompressionMethodFailsOnRead() throws {
        try assertReadError(.init("page.jpg", method: 12), .unsupportedCompressionMethod(12))
    }

    func testZipSlipRejectedEvenOnAnIgnoredPathOrUnicodeAlias() throws {
        for path in ["", "/a", "/\u{301}a", "../a", "a/../b", "a/./b", "./a", "a\\b",
                     "a\0b", "C:a", "C:/a", "a:stream", "a//b", "__MACOSX/../._a"] {
            assertOpenError(try ZipFixture.make([.init(path)]), .unsafePath(path))
        }
        var entry = ZipFixture.Entry("safe.jpg")
        entry.centralExtra = ZipFixture.unicodePath("../via-extra.jpg", original: entry.name)
        assertOpenError(try ZipFixture.make([entry]), .unsafePath("../via-extra.jpg"))
        entry.name = Array("../via-raw.jpg".utf8)
        entry.centralExtra = ZipFixture.unicodePath("safe.jpg", original: entry.name)
        assertOpenError(try ZipFixture.make([entry]), .unsafePath("../via-raw.jpg"))
    }

    func testUnixLinksAndSpecialFilesRejectedBeforeMetadataFiltering() throws {
        for host: UInt8 in [3, 19] {
            var entry = ZipFixture.Entry("__MACOSX/._symlink")
            entry.host = host
            entry.attributes = 0xa1ff << 16
            assertOpenError(try ZipFixture.make([entry]), .disallowedLink("__MACOSX/._symlink"))
        }
        for mode: UInt32 in [0x1000, 0x2000, 0x6000, 0xc000] {
            var entry = ZipFixture.Entry("special")
            entry.attributes = mode << 16
            assertOpenError(try ZipFixture.make([entry]), .unsupportedEntryType("special"))
        }
        var directory = ZipFixture.Entry("unix-dir")
        directory.attributes = 0x41ed << 16
        XCTAssertEqual(try open(ZipFixture.make([directory])).listEntries().first?.kind, .directory)
    }

    func testRejectsASiUnixExtraFieldInBothHeaderLocations() throws {
        var entry = ZipFixture.Entry("page.jpg", Data([1]))
        entry.attributes = 0x81a4 << 16 // The central attributes describe a regular file.
        let characterDevice = ZipFixture.asiUnix(mode: 0x21a4)
        entry.centralExtra = characterDevice
        assertOpenError(try ZipFixture.make([entry]), .unsupportedEntryExtraField(0x756e))
        entry.centralExtra = Data()
        entry.localExtra = characterDevice
        try assertReadError(entry, .unsupportedEntryExtraField(0x756e))
    }

    func testRejectsExactFoldedAndFileDirectoryCollisions() throws {
        for (first, second) in [("P.jpg", "P.jpg"), ("P.jpg", "p.JPG"), ("Strasse", "Straße"),
                                ("Café", "CAFE\u{301}"), ("folder", "FOLDER/")] {
            assertOpenError(try ZipFixture.make([.init(first), .init(second)]), .duplicatePath(second))
        }
        assertOpenError(try ZipFixture.make([.init("FOLDER/p.jpg"), .init("folder"), .init("folder-p")]),
                        .duplicatePath("folder"))
    }

    func testFilenameDecodingUsesUTF8UnicodeExtraAndLosslessLegacyBytes() throws {
        var flagged = ZipFixture.Entry("그림.png")
        flagged.flags = 0x0800
        flagged.centralExtra = ZipFixture.unicodePath("not-authoritative.png", original: flagged.name)
        var legacy = ZipFixture.Entry("legacy")
        legacy.name = [0x82, 0x2e, 0x6a, 0x70, 0x67]
        var override = ZipFixture.Entry("original.jpg")
        override.centralExtra = ZipFixture.unicodePath("表紙.jpg", original: override.name)
        var invalidCRC = ZipFixture.Entry("unchanged.jpg")
        invalidCRC.centralExtra = ZipFixture.unicodePath("../wrong", original: invalidCRC.name, validCRC: false)
        let reader = try open(ZipFixture.make([flagged, .init("無旗.png"), legacy, override, invalidCRC]))
        XCTAssertEqual(try reader.listEntries().map(\.path), ["그림.png", "無旗.png", "é.jpg", "表紙.jpg", "unchanged.jpg"])
        legacy.flags = 0x0800
        assertOpenError(try ZipFixture.make([legacy]), .corruptedArchive)
    }

    func testCP437AndFlaggedUTF8NamesCollide() throws {
        var legacy = ZipFixture.Entry("placeholder")
        legacy.name = [0x82] + Array(".jpg".utf8)
        var utf8 = ZipFixture.Entry("é.jpg")
        utf8.flags = 0x0800
        assertOpenError(try ZipFixture.make([legacy, utf8]), .duplicatePath("é.jpg"))
    }

    func testAmbiguousUnflaggedUTF8NamesCollideUnderEitherReading() throws {
        var ambiguous = ZipFixture.Entry("placeholder")
        ambiguous.name = [0xc3, 0xa9] + Array(".jpg".utf8)
        for spelling in ["é.jpg", "├⌐.jpg"] {
            var flagged = ZipFixture.Entry(spelling)
            flagged.flags = 0x0800
            assertOpenError(try ZipFixture.make([ambiguous, flagged]), .duplicatePath(spelling))
            assertOpenError(try ZipFixture.make([flagged, ambiguous]), .duplicatePath("é.jpg"))
        }
        var descendant = ZipFixture.Entry("├⌐.jpg/page.jpg")
        descendant.flags = 0x0800
        assertOpenError(try ZipFixture.make([ambiguous, descendant]), .duplicatePath("é.jpg"))

        let archive = try ZipFixture.make([ambiguous])
        let exact = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 0, maxIndexNameBytes: 12)
        XCTAssertEqual(try open(archive, limits: exact).listEntries().map(\.path), ["é.jpg"])
        let insufficient = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 0, maxIndexNameBytes: 11)
        assertOpenError(archive, .indexNameByteLimitExceeded(limit: 11), limits: insufficient)

        ambiguous.centralExtra = ZipFixture.unicodePath("explicit.jpg", original: ambiguous.name)
        var flaggedUTF8 = ZipFixture.Entry("é.jpg")
        flaggedUTF8.flags = 0x0800
        var flaggedCP437Reading = ZipFixture.Entry("├⌐.jpg")
        flaggedCP437Reading.flags = 0x0800
        let definitive = try ZipFixture.make([ambiguous, flaggedUTF8, flaggedCP437Reading])
        XCTAssertEqual(try open(definitive).listEntries().map(\.path), ["explicit.jpg", "é.jpg", "├⌐.jpg"])
    }

    func testActualCentralRecordsCountEvenWhenIgnoredOrEOCDUnderreports() throws {
        let archive = try ZipFixture.make([.init("p.jpg"), .init("._p.jpg")], declaredCount: 1)
        assertOpenError(archive, .entryCountLimitExceeded(limit: 1),
                        limits: .init(maxEntryCount: 1, maxTotalUncompressedBytes: 10))
    }

    func testDeclaredLimitsIncludingOverflowAndFractionalRatio() throws {
        let entry = ZipFixture.Entry("a.jpg", Data([1, 2, 3]))
        let archive = try ZipFixture.make([entry, .init(".DS_Store", Data([1, 2]))])
        assertOpenError(archive, .entryTooLarge(limit: 2),
                        limits: .init(maxEntryCount: 2, maxTotalUncompressedBytes: 10, maxEntryBytes: 2))
        assertOpenError(archive, .totalUncompressedLimitExceeded(limit: 4),
                        limits: .init(maxEntryCount: 2, maxTotalUncompressedBytes: 4))
        var huge = ZipFixture.Entry("huge")
        huge.zip64 = true
        huge.declaredSize = .max
        assertOpenError(try ZipFixture.make([huge, entry]), .totalUncompressedLimitExceeded(limit: .max))
        var ratio = ZipFixture.Entry("ratio", Data([1, 2]), method: 8)
        ratio.compressed = Data([1, 2])
        ratio.declaredSize = 5
        let capped = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 10, maxCompressionRatio: 2)
        assertOpenError(try ZipFixture.make([ratio]), .compressionRatioExceeded(limit: 2), limits: capped)
        ratio.declaredSize = 4
        XCTAssertEqual(try open(ZipFixture.make([ratio]), limits: capped).listEntries().count, 1)
    }

    func testHeaderLyingBombTripsActualOutputLimits() throws {
        var bomb = ZipFixture.Entry("bomb.jpg", Data(repeating: 0, count: 200_000), method: 8)
        bomb.declaredSize = 1
        try assertReadError(bomb, .corruptedEntry)
        try assertReadError(bomb, .outputLimitExceeded(limit: 12), outputLimit: 12)
        try assertReadError(bomb, .entryTooLarge(limit: 16),
                            limits: .init(maxEntryCount: 1, maxTotalUncompressedBytes: 1, maxEntryBytes: 16))
        try assertReadError(bomb, .compressionRatioExceeded(limit: 2),
                            limits: .init(maxEntryCount: 1, maxTotalUncompressedBytes: 1, maxCompressionRatio: 2))
    }

    func testRatioFloorAllowsSmallMetadataButRejectsLargeDeclaredAndActualOutputs() throws {
        let xml = Data(("<meta>" + String(repeating: " ", count: 32_793) + "</meta>").utf8)
        let metadata = ZipFixture.Entry("ComicInfo.xml", xml, method: 8)
        let archive = try ZipFixture.make([metadata, .init("page.jpg", Data([1]))])
        let reader = try open(archive, limits: .comicBook)
        XCTAssertEqual(try reader.imagePages().map(\.path), ["page.jpg"])
        let metadataID = try XCTUnwrap(reader.listEntries().first).id
        XCTAssertEqual(try reader.readEntry(id: metadataID, maxOutputBytes: 32_806), xml)

        var bomb = ZipFixture.Entry("bomb", Data(repeating: 0, count: 262_145), method: 8)
        assertOpenError(try ZipFixture.make([bomb]), .compressionRatioExceeded(limit: 200), limits: .comicBook)
        bomb.declaredSize = 262_144 // Exactly the floor, but decoding produces one byte more.
        try assertReadError(bomb, .compressionRatioExceeded(limit: 200), limits: .comicBook)
    }

    func testCallerOutputCapForValidStoreAndDeflate() throws {
        for method: UInt16 in [0, 8] {
            let entry = ZipFixture.Entry("page.jpg", Data(repeating: 1, count: 130_000), method: method)
            try assertReadError(entry, .outputLimitExceeded(limit: 80_000), outputLimit: 80_000)
        }
    }

    func testConcurrentReadsAcrossMultipleInputAndOutputChunks() async throws {
        var state: UInt32 = 0x10203040
        let random = Data((0..<180_000).map { _ -> UInt8 in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
        let expected = [random, Data(random.reversed()), Data(repeating: 11, count: 196_608)]
        let zipped = try ZipFixture.make(expected.enumerated().map { index, bytes in
            .init("\(index).jpg", bytes, method: index == 1 ? 0 : 8)
        })
        let reader = try open(zipped)
        let entries = try reader.listEntries()
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for iteration in 0..<12 {
                let index = iteration % entries.count
                group.addTask { (index, try reader.readEntry(id: entries[index].id, maxOutputBytes: .max)) }
            }
            var count = 0
            for try await (index, bytes) in group {
                XCTAssertEqual(bytes, expected[index])
                count += 1
            }
            XCTAssertEqual(count, 12)
        }
    }

    func testCancelledTaskCannotDecodeAnEntry() async throws {
        let entry = ZipFixture.Entry("page.jpg", Data(repeating: 4, count: 150_000), method: 8)
        let reader = try open(ZipFixture.make([entry]))
        let id = try XCTUnwrap(reader.listEntries().first).id
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try reader.readEntry(id: id, maxOutputBytes: .max)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled read returned data")
        } catch is CancellationError {
            XCTAssertEqual(try reader.readEntry(id: id, maxOutputBytes: .max), entry.plain)
        }
    }

    func testCancelledTaskCannotOpenArchive() async throws {
        let url = try fixtureURL(ZipFixture.make([.init("page.jpg")]))
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ZipArchiveReader(fileURL: url, limits: .comicBook)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled open returned an archive")
        } catch is CancellationError {
            XCTAssertEqual(try ZipArchiveReader(fileURL: url, limits: .comicBook).listEntries().map(\.path), ["page.jpg"])
        }
    }

    private func fixtureURL(_ bytes: Data) throws -> URL {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("fixture.cbz")
        try bytes.write(to: url)
        return url
    }

    private func open(_ bytes: Data, limits: ArchiveOpenLimits? = nil) throws -> ZipArchiveReader {
        try ZipArchiveReader(fileURL: fixtureURL(bytes), limits: limits ?? unlimited)
    }

    private func assertOpenError(
        _ bytes: Data, _ error: ArchiveOpenError, limits: ArchiveOpenLimits? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try open(bytes, limits: limits), file: file, line: line) {
            XCTAssertEqual($0 as? ArchiveOpenError, error, file: file, line: line)
        }
    }

    private func assertReadError(
        _ entry: ZipFixture.Entry, _ error: ArchiveReadError, outputLimit: UInt64 = .max,
        limits: ArchiveOpenLimits? = nil, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let reader = try open(ZipFixture.make([entry]), limits: limits)
        let id = try XCTUnwrap(reader.listEntries().first, file: file, line: line).id
        XCTAssertThrowsError(try reader.readEntry(id: id, maxOutputBytes: outputLimit), file: file, line: line) {
            XCTAssertEqual($0 as? ArchiveReadError, error, file: file, line: line)
        }
    }
}
