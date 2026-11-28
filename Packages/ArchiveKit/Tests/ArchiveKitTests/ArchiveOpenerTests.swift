@testable import ArchiveKit
import Foundation
import XCTest

final class ArchiveOpenerTests: XCTestCase {
    private let rar4 = Data([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00])
    private let rar5 = Data([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00])
    private let sevenZip = Data([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c])
    private var emptySevenZip: Data { sevenZip + Data([0, 4, 0x8d, 0x9b, 0xd5, 0x0f]) + Data(count: 20) }

    func testMagicRecognizesZipVariantsAndBothRARVersions() throws {
        for tag in [[0x03, 0x04], [0x05, 0x06], [0x06, 0x06], [0x07, 0x08], [0x30, 0x30]] as [[UInt8]] {
            XCTAssertEqual(ArchiveFormatDetector.detect(prefix: Data([0x50, 0x4b] + tag)), .zip)
        }
        XCTAssertEqual(ArchiveFormatDetector.detect(prefix: rar4), .rar4)
        XCTAssertEqual(ArchiveFormatDetector.detect(prefix: rar5), .rar5)
        XCTAssertEqual(ArchiveFormatDetector.detect(prefix: sevenZip), .sevenZip)
        XCTAssertNil(ArchiveFormatDetector.detect(prefix: Data(rar5.dropLast())))
    }

    func testFileAndSourceDispatchUseContentInsteadOfExtension() throws {
        let registry = ArchiveCodecRegistry()
        registry.register(Codec(formats: [.rar4, .rar5, .sevenZip]))
        try withFile(rar5, extension: "cbz") { url in
            XCTAssertEqual(try ArchiveFormatDetector.detect(fileURL: url), .rar5)
            let archive = try ArchiveOpener(fileURL: url, registry: registry).open(limits: .comicBook)
            XCTAssertEqual(try archive.imagePages().map(\.path), ["rar5-file.jpg"])
        }
        for (magic, name) in [(rar4, "rar4-source.jpg"), (emptySevenZip, "sevenZip-source.jpg")] {
            let archive = try ArchiveOpener(source: Source(bytes: magic), registry: registry).open(limits: .comicBook)
            XCTAssertEqual(try archive.imagePages().map(\.path), [name])
        }
        try withFile(emptySevenZip, extension: "cb7") { url in
            let archive = try ArchiveOpener(fileURL: url, registry: registry).open(limits: .comicBook)
            XCTAssertEqual(try archive.imagePages().map(\.path), ["sevenZip-source.jpg"])
        }
        try withFile(sevenZip, extension: "cb7") { url in
            let file = ArchiveOpener(fileURL: url, registry: registry)
            let source = ArchiveOpener(source: Source(bytes: sevenZip), registry: registry)
            for opener in [file, source] {
                XCTAssertThrowsError(try opener.open(limits: .comicBook)) {
                    XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
                }
            }
        }
        try withFile(ZipFixture.make([.init("zip.jpg")]), extension: "rar") { url in
            let archive = try ArchiveOpener(fileURL: url, registry: registry).open(limits: .comicBook)
            XCTAssertEqual(try archive.imagePages().map(\.path), ["zip.jpg"])
        }
    }

    func testPreparedSevenZipFileOpensWithTheOriginalCapture() throws {
        let registry = ArchiveCodecRegistry()
        registry.register(RewritingSevenZipCodec())
        try withFile(emptySevenZip, extension: "7z") { url in
            let reader = try ArchiveOpener(fileURL: url, registry: registry).open(limits: .comicBook)
            let entry = try XCTUnwrap(reader.listEntries().first)
            XCTAssertEqual(try Data(contentsOf: url), Data(count: emptySevenZip.count))
            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: .max), emptySevenZip)
        }
    }

    func testUnknownAndUnregisteredFormatsHaveTypedErrors() throws {
        for (bytes, format) in [(Data("not an archive".utf8), nil), (sevenZip, .sevenZip)] as [(Data, ArchiveFormat?)] {
            try withFile(bytes, extension: "cb7") { url in
                let opening = ArchiveOpener(fileURL: url, registry: ArchiveCodecRegistry())
                XCTAssertThrowsError(try opening.open(limits: .comicBook)) {
                    XCTAssertEqual($0 as? ArchiveFormatError, .unsupportedFormat(format))
                }
            }
        }
    }

    func testZIPContentDiscriminatesEPUBMarkersFromComicPages() throws {
        let comic = try ZipFixture.make([.init("page.jpg", Data([1])), .init("mimetype", Data("application/zip".utf8))])
        try withFile(comic, extension: "epub") { url in
            XCTAssertFalse(try ArchiveFormatDetector.isEPUB(fileURL: url))
        }
        for marker in [
            ZipFixture.Entry("mimetype", Data("application/epub+zip".utf8)),
            ZipFixture.Entry("META-INF/container.xml", Data("<container/>".utf8), method: 8)
        ] {
            try withFile(ZipFixture.make([marker]), extension: "cbz") { url in
                XCTAssertTrue(try ArchiveFormatDetector.isEPUB(fileURL: url))
            }
        }
    }

    func testZIPFallbackRetainsPureIndexAndValidatesExternalOutput() throws {
        let bytes = try ZipFixture.make([.init("stored.jpg", Data([1])), .init("page.jpg", Data([2]), method: 12)])
        let registry = ArchiveCodecRegistry()
        registry.register(Codec(formats: [.zip], zipPayload: Data([2])))
        let source = Source(bytes: bytes)
        let reader = try ArchiveOpener(source: source, registry: registry).open(limits: .comicBook)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), ["stored.jpg", "page.jpg"])
        XCTAssertEqual(try reader.readEntry(id: entries[0].id, maxOutputBytes: 1), Data([1]))
        XCTAssertEqual(try reader.readEntry(id: entries[1].id, maxOutputBytes: 1), Data([2]))
        XCTAssertThrowsError(try reader.readEntry(id: entries[1].id, maxOutputBytes: 0)) {
            XCTAssertEqual($0 as? ArchiveReadError, .outputLimitExceeded(limit: 0))
        }

        registry.register(Codec(formats: [.zip], zipPayload: Data([9])))
        let rejected = try ArchiveOpener(source: source, registry: registry).open(limits: .comicBook)
        let page = try XCTUnwrap(rejected.listEntries().last)
        XCTAssertThrowsError(try rejected.readEntry(id: page.id, maxOutputBytes: 1)) {
            XCTAssertEqual($0 as? ArchiveReadError, .checksumMismatch)
        }
        let unsafe = try ZipFixture.make([.init("../page.jpg", Data([2]), method: 12)])
        XCTAssertThrowsError(try ArchiveOpener(source: Source(bytes: unsafe), registry: registry).open(limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .unsafePath("../page.jpg"))
        }
    }

    func testZIPFallbackMatchesCanonicalNamesAndRejectsCollisions() throws {
        let nfc = "caf\u{e9}.jpg"
        let nfd = "cafe\u{301}.jpg"
        let bytes = try ZipFixture.make([.init(nfc, Data([5]), method: 14)])
        let registry = ArchiveCodecRegistry()
        registry.register(Codec(formats: [.zip], zipPayload: Data([5]), zipPaths: [nfd]))
        let opener = ArchiveOpener(source: Source(bytes: bytes), registry: registry)
        let reader = try opener.open(limits: .comicBook)
        let page = try XCTUnwrap(reader.imagePages().first)
        XCTAssertEqual(try reader.readEntry(id: page.id, maxOutputBytes: 1), Data([5]))

        registry.register(Codec(formats: [.zip], zipPayload: Data([5]), zipPaths: [nfd, nfc]))
        let ambiguous = try opener.open(limits: .comicBook)
        let other = try XCTUnwrap(ambiguous.imagePages().first)
        XCTAssertThrowsError(try ambiguous.readEntry(id: other.id, maxOutputBytes: 1)) {
            XCTAssertEqual($0 as? ArchiveOpenError, .duplicatePath(nfc))
        }
    }

    func testPrefixedZIPIsOpenedOnlyWithoutARecognizedNonZIPSignature() throws {
        let payload = Data([11])
        let zip = try ZipFixture.make([.init("page.jpg", payload)])
        let prefixLength: UInt32 = 8
        let end = zip.count - 22
        let central = 30 + "page.jpg".utf8.count + payload.count
        var adjusted = zip
        withUnsafeBytes(of: (UInt32(central) + prefixLength).littleEndian) {
            adjusted.replaceSubrange((end + 16)..<(end + 20), with: $0)
        }
        withUnsafeBytes(of: prefixLength.littleEndian) {
            adjusted.replaceSubrange((central + 42)..<(central + 46), with: $0)
        }
        let registry = ArchiveCodecRegistry()
        let reader = try ArchiveOpener(source: Source(bytes: Data("launcher".utf8) + adjusted), registry: registry)
            .open(limits: .comicBook)
        let page = try XCTUnwrap(reader.imagePages().first)
        XCTAssertEqual(try reader.readEntry(id: page.id, maxOutputBytes: 1), payload)

        let recognized = ArchiveOpener(source: Source(bytes: rar5 + adjusted), registry: registry)
        XCTAssertThrowsError(try recognized.open(limits: .comicBook)) {
            XCTAssertEqual($0 as? ArchiveFormatError, .unsupportedFormat(.rar5))
        }
    }

    func testMaximumZIPCommentUsesBoundedBlockReads() throws {
        let zip = try ZipFixture.make([.init("page.jpg", Data([7]))], comment: Data(repeating: 1, count: 65_535))
        let source = CountingSource(bytes: zip)
        let pages = try ZipArchiveReader(source: source, limits: .comicBook).imagePages()
        XCTAssertEqual(pages.map(\.path), ["page.jpg"])
        XCTAssertLessThan(source.readCount, 32)
    }

    private func withFile(_ bytes: Data, extension ext: String, test: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("comic.\(ext)")
        try bytes.write(to: url)
        try test(url)
    }

    private struct Source: RandomAccessByteSource {
        let bytes: Data
        var byteCount: UInt64 { UInt64(bytes.count) }
        func read(at offset: UInt64, count: Int) throws -> Data {
            bytes.subdata(in: Int(offset)..<(Int(offset) + count))
        }
    }

    private final class CountingSource: RandomAccessByteSource, @unchecked Sendable {
        let bytes: Data
        var byteCount: UInt64 { UInt64(bytes.count) }
        private let lock = NSLock()
        private var reads = 0
        var readCount: Int { lock.withLock { reads } }

        init(bytes: Data) { self.bytes = bytes }

        func read(at offset: UInt64, count: Int) throws -> Data {
            lock.withLock { reads += 1 }
            return bytes.subdata(in: Int(offset)..<(Int(offset) + count))
        }
    }

    private struct RewritingSevenZipCodec: SevenZipFileSourceProvider {
        let formats: Set<ArchiveFormat> = [.sevenZip]

        func open(fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits) throws -> any ArchiveReading {
            throw ArchiveFormatError.unsupportedFormat(format)
        }

        func prepareSevenZipFile(fileURL: URL, allowsDiskCache: Bool) throws -> any SevenZipFileOpening {
            try PreparedFile(source: ArchiveFormatDetector.makeFileSource(fileURL), url: fileURL)
        }

        private struct PreparedFile: SevenZipFileOpening {
            let source: any RandomAccessByteSource
            let url: URL
            var byteCount: UInt64 { source.byteCount }

            func read(at offset: UInt64, count: Int) throws -> Data {
                let bytes = try source.read(at: offset, count: count)
                let writer = try FileHandle(forWritingTo: url)
                defer { try? writer.close() }
                try writer.seek(toOffset: offset)
                try writer.write(contentsOf: Data(count: count))
                return bytes
            }

            func open(validatedHeader: SevenZipHeaderPreflight.Capture) throws -> any ArchiveReading {
                let header = try validatedHeader.read(at: 0, count: Int(byteCount))
                return try InMemoryArchive(
                    entries: [.init(entry: .init(path: "header", kind: .file), bytes: header)], limits: validatedHeader.limits
                )
            }
        }
    }

    private struct Codec: ArchiveCodecProvider {
        let formats: Set<ArchiveFormat>
        var zipPayload = Data()
        var zipPaths = ["page.jpg"]

        func open(fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits) throws -> any ArchiveReading {
            try archive(format: format, origin: "file", limits: limits)
        }

        func open(source: any RandomAccessByteSource, format: ArchiveFormat, limits: ArchiveOpenLimits) throws -> any ArchiveReading {
            try archive(format: format, origin: "source", limits: limits)
        }

        private func archive(format: ArchiveFormat, origin: String, limits: ArchiveOpenLimits) throws -> any ArchiveReading {
            let paths = format == .zip ? zipPaths : ["\(format)-\(origin).jpg"]
            return try InMemoryArchive(
                entries: paths.map { .init(entry: .init(path: $0, kind: .file), bytes: zipPayload) },
                limits: limits
            )
        }
    }
}
