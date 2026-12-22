import ArchiveKit
import CZlib
import Foundation
import XCTest

final class ZipDirectoryStructureRegressionTests: XCTestCase {
    func testCentralRecordOverrunningDirectoryIsCorrupted() throws {
        let entry = ZipFixture.Entry("a.txt", Data([1]))
        var bytes = try ZipFixture.make([entry])
        bytes.writeLittleEndian(UInt16.max, at: localLength(entry) + 28)
        assertOpenError(bytes, .corruptedArchive)
    }

    func testTrailingDirectoryBytesMustFormDigitalSignature() throws {
        let archive = try ZipFixture.make([ZipFixture.Entry("a.txt", Data([1]))])
        let signature = Data([0x50, 0x4b, 0x05, 0x05])
        XCTAssertEqual(try paths(padding(archive, signature + [2, 0, 0xaa, 0xbb])), ["a.txt"])
        assertOpenError(padding(archive, signature + [3, 0, 0xaa, 0xbb]), .corruptedArchive)
        assertOpenError(padding(archive, Data([0, 0, 0])), .corruptedArchive)
    }

    func testDeclaredEntryCountMustMatchDirectory() throws {
        assertOpenError(try ZipFixture.make([ZipFixture.Entry("a.txt", Data([1]))], declaredCount: 2), .corruptedArchive)
    }

    func testFramingErrorsOverrideEarlierEntryErrors() throws {
        var encrypted = ZipFixture.Entry("a.txt", Data([1]))
        encrypted.flags = 1
        var malformed = ZipFixture.Entry("b.txt", Data([2]))
        malformed.centralExtra = Data(repeating: 0, count: 3)
        assertOpenError(try ZipFixture.make([encrypted, malformed]), .corruptedArchive)
    }

    func testFirstEntryErrorWins() throws {
        var encrypted = ZipFixture.Entry("a.txt", Data([1]))
        encrypted.flags = 1
        var otherDisk = ZipFixture.Entry("b.txt", Data([2]))
        otherDisk.disk = 1
        assertOpenError(try ZipFixture.make([encrypted, otherDisk]), .encryptedArchive)
        assertOpenError(try ZipFixture.make([otherDisk, encrypted]), .unsupportedArchive)
    }

    func testZip64CentralFieldsAreResolved() throws {
        var first = ZipFixture.Entry("a.txt", Data("alpha".utf8), method: 8)
        first.zip64 = true
        var second = ZipFixture.Entry("b.txt", Data("beta".utf8))
        second.zip64 = true
        let reader = try ZipArchiveReader(source: BytesSource(try ZipFixture.make([first, second], zip64: true)),
                                          limits: .comicBook)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), ["a.txt", "b.txt"])
        XCTAssertEqual(try entries.map { try reader.readEntry(id: $0.id, maxOutputBytes: 64) },
                       [first.plain, second.plain])
    }

    func testSaturatedSizeWithoutZip64ExtraIsCorrupted() throws {
        var entry = ZipFixture.Entry("a.txt", Data([1]))
        entry.declaredSize = UInt64(UInt32.max)
        assertOpenError(try ZipFixture.make([entry]), .corruptedArchive)
    }

    func testEntryLimitsAreEnforced() throws {
        let small = [ZipFixture.Entry("abc", Data([1, 2, 3])), ZipFixture.Entry("def", Data([4, 5, 6]))]
        let archive = try ZipFixture.make(small)
        assertOpenError(archive, limits: limits(maxEntryCount: 1), .entryCountLimitExceeded(limit: 1))
        assertOpenError(archive, limits: limits(maxTotalUncompressedBytes: 5), .totalUncompressedLimitExceeded(limit: 5))
        assertOpenError(archive, limits: limits(maxEntryBytes: 2), .entryTooLarge(limit: 2))
        assertOpenError(archive, limits: limits(maxIndexNameBytes: 5), .indexNameByteLimitExceeded(limit: 5))
        assertOpenError(archive, limits: limits(maxPathBytes: 2), .pathByteLimitExceeded(limit: 2))

        let nested = try ZipFixture.make([ZipFixture.Entry("a/b/c.txt", Data([1]))])
        assertOpenError(nested, limits: limits(maxPathComponents: 2), .pathComponentLimitExceeded(limit: 2))

        let zeros = try ZipFixture.make([ZipFixture.Entry("z.bin", Data(count: 1_000), method: 8)])
        assertOpenError(zeros, limits: limits(maxCompressionRatio: 2), .compressionRatioExceeded(limit: 2))
    }

    func testEntryChecksKeepTheirOrder() throws {
        var encrypted = ZipFixture.Entry("b.txt", Data([2]))
        encrypted.flags = 1
        let counted = try ZipFixture.make([ZipFixture.Entry("a.txt", Data([1])), encrypted])
        assertOpenError(counted, limits: limits(maxEntryCount: 1), .entryCountLimitExceeded(limit: 1))

        var asi = ZipFixture.Entry("abcd", Data([1]))
        asi.centralExtra = ZipFixture.asiUnix(mode: 0o100644)
        let unsupported = try ZipFixture.make([asi])
        assertOpenError(unsupported, limits: limits(maxPathBytes: 3), .pathByteLimitExceeded(limit: 3))
        assertOpenError(unsupported, .unsupportedEntryExtraField(0x756e))

        var encryptedZeros = ZipFixture.Entry("z.bin", Data(count: 1_000), method: 8)
        encryptedZeros.flags = 1
        assertOpenError(try ZipFixture.make([encryptedZeros]), limits: limits(maxCompressionRatio: 2), .encryptedArchive)
    }

    func testPathCollisionsAreRejected() throws {
        let caseOnly = try ZipFixture.make([ZipFixture.Entry("A.txt"), ZipFixture.Entry("a.txt")])
        assertOpenError(caseOnly, .duplicatePath("a.txt"))

        let fileAsDirectory = try ZipFixture.make([ZipFixture.Entry("a"), ZipFixture.Entry("a/b.txt")])
        assertOpenError(fileAsDirectory, .duplicatePath("a"))

        var cp437Reading = ZipFixture.Entry("\u{251c}\u{2310}.txt")
        cp437Reading.flags = 0x0800
        let unflagged = ZipFixture.Entry("é.txt")
        assertOpenError(try ZipFixture.make([cp437Reading, unflagged]), .duplicatePath("é.txt"))
    }

    func testIgnoredEntriesSkipEncryptionAndListing() throws {
        var hidden = ZipFixture.Entry("__MACOSX/a.txt", Data([1]))
        hidden.flags = 1
        XCTAssertEqual(try paths(ZipFixture.make([hidden, ZipFixture.Entry("a.txt", Data([2]))])), ["a.txt"])
    }

    private func localLength(_ entry: ZipFixture.Entry) -> Int {
        30 + entry.name.count + entry.plain.count
    }

    private func padding(_ archive: Data, _ padding: Data) -> Data {
        let end = archive.count - 22
        let size = (0..<4).reduce(UInt32(0)) { $0 | UInt32(archive[end + 12 + $1]) << (8 * $1) }
        var result = Data(archive.prefix(end)) + padding + Data(archive.suffix(22))
        result.writeLittleEndian(size + UInt32(padding.count), at: end + padding.count + 12)
        return result
    }

    private func limits(
        maxEntryCount: UInt64 = 100, maxTotalUncompressedBytes: UInt64 = .max, maxEntryBytes: UInt64 = .max,
        maxCompressionRatio: UInt64 = .max, maxPathBytes: UInt64 = .max, maxPathComponents: UInt64 = .max,
        maxIndexNameBytes: UInt64 = .max
    ) -> ArchiveOpenLimits {
        ArchiveOpenLimits(
            maxEntryCount: maxEntryCount, maxTotalUncompressedBytes: maxTotalUncompressedBytes,
            maxEntryBytes: maxEntryBytes, maxCompressionRatio: maxCompressionRatio, maxPathBytes: maxPathBytes,
            maxPathComponents: maxPathComponents, maxIndexNameBytes: maxIndexNameBytes
        )
    }

    private func paths(_ bytes: Data, limits: ArchiveOpenLimits = .comicBook) throws -> [String] {
        try ZipArchiveReader(source: BytesSource(bytes), limits: limits).listEntries().map(\.path)
    }

    private func assertOpenError(
        _ bytes: Data, limits: ArchiveOpenLimits = .comicBook, _ expected: ArchiveOpenError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try paths(bytes, limits: limits), file: file, line: line) {
            XCTAssertEqual($0 as? ArchiveOpenError, expected, "\($0)", file: file, line: line)
        }
    }
}

final class EPUBPackageStructureRegressionTests: XCTestCase {
    func testDuplicateAndMissingManifestItemsAreSkipped() throws {
        let package = try openEPUB(EPUBFixture.minimalBook(
            manifest: """
            <item id="c1" href="a.xhtml" media-type="application/xhtml+xml"/>
            <item id="c1" href="b.xhtml" media-type="application/xhtml+xml"/>
            <item id="gone" href="missing.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="b.xhtml" media-type="application/xhtml+xml"/>
            """,
            spine: #"<itemref idref="c1"/><itemref idref="gone"/><itemref idref="c2"/>"#,
            extra: [chapter("a.xhtml"), chapter("b.xhtml")]
        ))
        XCTAssertEqual(package.manifest.map(\.id), ["c1", "c2"])
        XCTAssertEqual(package.chapters.map(\.path), ["OEBPS/a.xhtml", "OEBPS/b.xhtml"])
    }

    func testManifestItemCountIsBoundedByArchiveEntryLimit() throws {
        func items(_ count: Int) -> String {
            (1...count).map { #"<item id="i\#($0)" href="a.xhtml" media-type="application/xhtml+xml"/>"# }.joined()
        }
        let limits = EPUBLimits(archive: ArchiveOpenLimits(maxEntryCount: 4, maxTotalUncompressedBytes: .max))
        let fits = try openEPUB(EPUBFixture.minimalBook(manifest: items(4), spine: #"<itemref idref="i1"/>"#,
                                                        extra: [chapter("a.xhtml")]), limits: limits)
        XCTAssertEqual(fits.manifest.count, 4)
        assertEPUBError(
            try openEPUB(EPUBFixture.minimalBook(manifest: items(5), spine: #"<itemref idref="i1"/>"#,
                                                 extra: [chapter("a.xhtml")]), limits: limits),
            .malformedPackageDocument
        )
    }

    func testMissingManifestIsMalformed() {
        let files = [EPUBFixture.container(), EPUBFixture.File("OEBPS/content.opf", """
        <package version="2.0"><metadata/><spine><itemref idref="c1"/></spine></package>
        """), chapter("a.xhtml")]
        assertEPUBError(try openEPUB(files), .malformedPackageDocument)
    }

    func testUnresolvedSpineIsEmpty() {
        let files = EPUBFixture.minimalBook(
            manifest: #"<item id="c1" href="a.xhtml" media-type="application/xhtml+xml"/>"#,
            spine: #"<itemref idref="missing"/>"#, extra: [chapter("a.xhtml")]
        )
        assertEPUBError(try openEPUB(files), .emptySpine)
    }

    func testSpineFallbackAndDuplicateItemrefs() throws {
        let package = try openEPUB(EPUBFixture.minimalBook(
            manifest: """
            <item id="img" href="p.png" media-type="image/png" fallback="c1"/>
            <item id="c1" href="a.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="b.xhtml" media-type="application/xhtml+xml"/>
            """,
            spine: #"<itemref idref="img"/><itemref idref="c1"/><itemref idref="c2"/><itemref idref="c2"/>"#,
            extra: [chapter("a.xhtml"), chapter("b.xhtml"), EPUBFixture.File("OEBPS/p.png", data: EPUBFixture.pngBytes)]
        ))
        XCTAssertEqual(package.chapters.map(\.manifestID), ["c1", "c1", "c2"])
        XCTAssertEqual(package.chapters.map(\.index), [0, 1, 2])
    }

    func testSpineTOCIsUsedWithoutNavigationOrNCX() throws {
        let files = EPUBFixture.minimalBook(
            manifest: """
            <item id="c1" href="a.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="b.xhtml" media-type="application/xhtml+xml"/>
            """,
            spine: #"<itemref idref="c1"/><itemref idref="c2"/>"#, extra: [chapter("a.xhtml"), chapter("b.xhtml")]
        )
        let package = try openEPUB(files)
        XCTAssertEqual(package.tocSource, .spine)
        XCTAssertEqual(package.toc.map(\.title), ["챕터 1", "챕터 2"])
        XCTAssertEqual(package.toc.map(\.chapterIndex), [0, 1])
        XCTAssertEqual(package.chapters.map(\.title), [nil, nil])
        XCTAssertEqual(try openEPUB(files, limits: EPUBLimits(maxTOCEntries: 1)).toc.map(\.title), ["챕터 1"])
    }

    func testEmptyNavigationFallsBackToNCXAndFirstTitleWins() throws {
        let nav = EPUBFixture.File("OEBPS/nav.xhtml", """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body><nav epub:type="toc"><ol></ol></nav></body></html>
        """)
        let ncx = EPUBFixture.File("OEBPS/toc.ncx", """
        <ncx><navMap>
          <navPoint><navLabel><text>First</text></navLabel><content src="a.xhtml"/></navPoint>
          <navPoint><navLabel><text>Second</text></navLabel><content src="a.xhtml#s"/></navPoint>
          <navPoint><navLabel><text>Third</text></navLabel><content src="b.xhtml"/></navPoint>
        </navMap></ncx>
        """)
        let files = [EPUBFixture.container(), EPUBFixture.File("OEBPS/content.opf", """
        <package version="3.0"><metadata/><manifest>
          <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
          <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
          <item id="c1" href="a.xhtml" media-type="application/xhtml+xml"/>
          <item id="c2" href="b.xhtml" media-type="application/xhtml+xml"/>
        </manifest><spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine></package>
        """), nav, ncx, chapter("a.xhtml"), chapter("b.xhtml")]
        let package = try openEPUB(files)
        XCTAssertEqual(package.version, .epub3)
        XCTAssertEqual(package.tocSource, .ncx)
        XCTAssertEqual(package.toc.map(\.title), ["First", "Second", "Third"])
        XCTAssertEqual(package.toc.map(\.chapterIndex), [0, 0, 1])
        XCTAssertEqual(package.chapters.map(\.title), ["First", "Third"])
    }

    func testBookLayoutAppliesUnlessItemrefOverrides() throws {
        let files = [EPUBFixture.container(), EPUBFixture.File("OEBPS/content.opf", """
        <package version="3.0">
          <metadata><meta property="rendition:layout"> pre-paginated </meta></metadata>
          <manifest>
            <item id="c1" href="a.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="b.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="c1"/><itemref idref="c2" properties="rendition:layout-reflowable" linear="no"/></spine>
        </package>
        """), chapter("a.xhtml"), chapter("b.xhtml")]
        let package = try openEPUB(files)
        XCTAssertEqual(package.chapters.map(\.isPrePaginated), [true, false])
        XCTAssertEqual(package.chapters.map(\.isLinear), [true, false])
    }

    private func chapter(_ name: String) -> EPUBFixture.File {
        EPUBFixture.File("OEBPS/\(name)", EPUBFixture.xhtml("<p id=\"s\">\(name)</p>"))
    }
}

final class ArchiveFormatStructureRegressionTests: XCTestCase {
    func testPrefixDetectionOfAmbiguousSignatures() {
        let cases: [([UInt8], ArchiveFormat?)] = [
            ([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00], .rar4),
            ([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00], .rar5),
            ([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01], nil),
            ([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07], nil),
            ([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c], .sevenZip),
            ([0x37, 0x7a, 0xbc, 0xaf, 0x27], nil),
            ([0x50, 0x4b, 0x07, 0x08], .zip),
            ([0x50, 0x4b, 0x30, 0x30], .zip),
            ([0x50, 0x4b, 0x01, 0x02], nil),
            ([0x50, 0x4b, 0x03], nil),
            ([], nil),
        ]
        for (prefix, expected) in cases {
            XCTAssertEqual(ArchiveFormatDetector.detect(prefix: Data(prefix)), expected, "\(prefix)")
        }
    }

    func testSourceDetectionRequiresRoomForEndRecord() throws {
        let empty = try ZipFixture.make([])
        XCTAssertEqual(try ArchiveFormatDetector.detect(source: BytesSource(empty)), .zip)
        XCTAssertNil(try ArchiveFormatDetector.detect(source: BytesSource(Data(empty.dropLast()))))
    }

    func testEncodedHeaderAcceptsOnlyOneStreamAndFolder() {
        assertPreflightError(make(next: [0x17, 6, 0, 2]), .unsupportedArchive)
        assertPreflightError(make(next: [0x17, 6, 0, 1, 9, 5, 0, 7, 0x0b, 2], prefix: Data(count: 5)),
                             .unsupportedArchive)
    }

    func testPlainHeaderStreamLimits() throws {
        assertPreflightError(make(next: [0x01, 0x04, 0x06, 0, 5]), maxEntryCount: 1, .entryCountLimitExceeded(limit: 4))
        let aes: [UInt8] = [0x01, 0x04, 0x06, 0, 1, 0x09, 3, 0, 0x07, 0x0b, 1, 0, 1, 0x04, 0x06, 0xf1, 0x07, 0x01]
        assertPreflightError(make(next: aes, prefix: Data([1, 2, 3])), .encryptedArchive)

        let streams: [UInt8] = [0x01, 0x04, 0x06, 0, 1, 0x09, 3, 0, 0x07, 0x0b, 1, 0, 1, 1, 0, 0x0c, 3, 0, 0x08, 0x0d]
        try validate(make(next: streams + [2, 0x09, 1, 0, 0, 0], prefix: Data([1, 2, 3])), maxEntryCount: 2)
        assertPreflightError(make(next: streams + [3], prefix: Data([1, 2, 3])), maxEntryCount: 2,
                             .entryCountLimitExceeded(limit: 2))
        assertPreflightError(make(next: streams + [2, 0, 0, 0], prefix: Data([1, 2, 3])), maxEntryCount: 2,
                             .corruptedArchive)
    }

    private func validate(_ bytes: Data, maxEntryCount: UInt64 = 20_000) throws {
        let limits = ArchiveOpenLimits(maxEntryCount: maxEntryCount, maxTotalUncompressedBytes: .max,
                                       maxIndexNameBytes: 16 * 1_024 * 1_024)
        try SevenZipHeaderPreflight.validate(source: BytesSource(bytes), limits: limits)
    }

    private func assertPreflightError(
        _ bytes: Data, maxEntryCount: UInt64 = 20_000, _ expected: ArchiveOpenError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try validate(bytes, maxEntryCount: maxEntryCount), file: file, line: line) {
            XCTAssertEqual($0 as? ArchiveOpenError, expected, "\($0)", file: file, line: line)
        }
    }

    private func make(next: [UInt8], prefix: Data = Data()) -> Data {
        var start = Data()
        start.appendLittleEndian(UInt64(prefix.count))
        start.appendLittleEndian(UInt64(next.count))
        start.appendLittleEndian(crc(Data(next)))
        var header = Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c, 0, 4])
        header.appendLittleEndian(crc(start))
        return header + start + prefix + Data(next)
    }

    private func crc(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
    }
}

private struct BytesSource: RandomAccessByteSource {
    let bytes: Data
    var byteCount: UInt64 { UInt64(bytes.count) }

    init(_ bytes: Data) { self.bytes = bytes }

    func read(at offset: UInt64, count: Int) throws -> Data {
        bytes.subdata(in: Int(offset)..<(Int(offset) + count))
    }
}

private extension Data {
    mutating func writeLittleEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
