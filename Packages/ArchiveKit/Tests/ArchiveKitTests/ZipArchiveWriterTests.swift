import ArchiveKit
import Foundation
import XCTest

final class ZipArchiveWriterTests: XCTestCase {
    private let limits = ArchiveOpenLimits(maxEntryCount: .max, maxTotalUncompressedBytes: .max)

    func testRoundTripsBothMethodsIncludingEmptyAndUTF8Names() async throws {
        let url = try directory().appendingPathComponent("backup.zip")
        let payload = Data([0, 1, 2, 3, 4])[1..<4] // A Data slice need not start at zero.
        let writer = try ZipArchiveWriter(destinationURL: url)
        for (prefix, method): (String, ZipArchiveWriter.Compression) in [("보관", .stored), ("写真", .deflate)] {
            try await writer.addData(payload, path: "\(prefix)/data.bin", compression: method)
            try await writer.addData(Data(), path: "\(prefix)/empty", compression: method)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try await writer.finalize()

        let reader = try ZipArchiveReader(fileURL: url, limits: limits)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), ["보관/data.bin", "보관/empty", "写真/data.bin", "写真/empty"])
        for (index, entry) in entries.enumerated() {
            let expected = index.isMultiple(of: 2) ? Data([1, 2, 3]) : Data()
            XCTAssertEqual(reader.declaredSize(id: entry.id), UInt64(expected.count))
            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(expected.count)), expected)
        }
    }

    func testStreamsAFileAcrossInputAndOutputChunks() async throws {
        let parent = try directory()
        let input = parent.appendingPathComponent("book.txt")
        let output = parent.appendingPathComponent("backup.zip")
        // A reproducible high-entropy prefix exercises multiple DEFLATE output
        // buffers; the long run after it should shrink the entry substantially.
        var state: UInt32 = 7
        var data = Data((0..<(256 * 1_024)).map { _ -> UInt8 in
            state = 1_664_525 &* state &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        })
        data.append(Data(repeating: 65, count: 2 * 1_024 * 1_024))
        try data.write(to: input)

        let writer = try ZipArchiveWriter(destinationURL: output)
        try await writer.addFile(at: input, path: "books/book.txt")
        try await writer.finalize()

        let size = try XCTUnwrap(output.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertLessThan(size, data.count / 4)
        let reader = try ZipArchiveReader(fileURL: output, limits: limits)
        let entry = try XCTUnwrap(reader.listEntries().first)
        XCTAssertEqual(entry.path, "books/book.txt")
        XCTAssertTrue(try reader.readEntry(id: entry.id, maxOutputBytes: UInt64(data.count)) == data)
    }

    func testWritesKnownCRCAndUTF8FlagInBothHeaders() async throws {
        let url = try directory().appendingPathComponent("crc.zip")
        let payload = Data("123456789".utf8)
        for method: ZipArchiveWriter.Compression in [.stored, .deflate] {
            let writer = try ZipArchiveWriter(destinationURL: url)
            try await writer.addData(payload, path: "표지.txt", compression: method)
            try await writer.finalize()
            let archive = try Data(contentsOf: url)
            let central = Int(le32(in: archive, at: archive.count - 6))
            // Standard CRC-32/ISO-HDLC check value for the ASCII bytes 123456789.
            XCTAssertEqual(le32(in: archive, at: 14), 0xcbf43926)
            XCTAssertEqual(le32(in: archive, at: central + 16), 0xcbf43926)
            XCTAssertEqual(archive[7] & 0x08, 0x08)
            XCTAssertEqual(archive[central + 9] & 0x08, 0x08)
            XCTAssertEqual(archive[8], UInt8(method.rawValue))
        }
    }

    func testForcedZip64UsesWideEntryAndDirectoryFieldsTheReaderAccepts() async throws {
        let url = try directory().appendingPathComponent("wide.zip")
        let writer = try ZipArchiveWriter(destinationURL: url, forceZip64: true)
        let payload = Data([0x12, 0x34])
        try await writer.addData(payload, path: "one", compression: .stored)
        try await writer.addData(payload, path: "two", compression: .deflate)
        try await writer.finalize()

        let archive = try Data(contentsOf: url)
        XCTAssertEqual(le32(in: archive, at: 18), .max)
        let central = Int(le32(in: archive, at: archive.count - 6))
        XCTAssertEqual(le32(in: archive, at: central + 42), .max)
        XCTAssertEqual(le32(in: archive, at: archive.count - 98), 0x06064b50)
        XCTAssertEqual(le32(in: archive, at: archive.count - 42), 0x07064b50)
        let reader = try ZipArchiveReader(fileURL: url, limits: limits)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.map(\.path), ["one", "two"])
        for entry in entries {
            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 2), payload)
        }
    }

    func testAutomaticallyUsesZip64ForMoreThan65535Entries() async throws {
        let url = try directory().appendingPathComponent("many.zip")
        let writer = try ZipArchiveWriter(destinationURL: url)
        for index in 0..<65_536 {
            try await writer.addData(Data(), path: "entry\(index)", compression: .stored)
        }
        try await writer.finalize()
        let reader = try ZipArchiveReader(fileURL: url, limits: limits)
        let entries = try reader.listEntries()
        XCTAssertEqual(entries.count, 65_536)
        let last = try XCTUnwrap(entries.last)
        XCTAssertEqual(last.path, "entry65535")
        XCTAssertEqual(try reader.readEntry(id: last.id, maxOutputBytes: 0), Data())
    }

    func testRejectsUnsafePathsAndLeavesExistingDestinationIntact() async throws {
        let parent = try directory()
        let url = parent.appendingPathComponent("existing.zip")
        let previous = Data("previous archive".utf8)
        try previous.write(to: url)
        for path in ["../outside", "/absolute", "a\\b", "a//b", "a:stream", "file/"] {
            let writer = try ZipArchiveWriter(destinationURL: url)
            do {
                try await writer.addData(Data(), path: path)
                XCTFail("Accepted unsafe file path \(path)")
            } catch let error as ArchiveOpenError {
                XCTAssertEqual(error, .unsafePath(path))
            }
            XCTAssertEqual(try Data(contentsOf: url), previous)
            XCTAssertEqual(try children(of: parent), ["existing.zip"])
        }
    }

    func testRejectsCaseFoldedDuplicatesAndFilePrefixes() async throws {
        let parent = try directory()
        let url = parent.appendingPathComponent("collision.zip")
        var writer = try ZipArchiveWriter(destinationURL: url)
        try await writer.addData(Data(), path: "Straße")
        do {
            try await writer.addData(Data(), path: "STRASSE")
            XCTFail("Accepted a case-folded duplicate")
        } catch let error as ArchiveOpenError {
            XCTAssertEqual(error, .duplicatePath("STRASSE"))
        }

        writer = try ZipArchiveWriter(destinationURL: url)
        try await writer.addData(Data(), path: "folder/member")
        try await writer.addData(Data(), path: "folder-service")
        try await writer.addData(Data(), path: "folder")
        do {
            try await writer.finalize()
            XCTFail("Published a file which is also a directory prefix")
        } catch let error as ArchiveOpenError {
            XCTAssertEqual(error, .duplicatePath("folder"))
        }
        XCTAssertEqual(try children(of: parent), [])
    }

    func testExplicitCancellationClosesWriterAndRemovesStagingFile() async throws {
        let parent = try directory()
        let writer = try ZipArchiveWriter(destinationURL: parent.appendingPathComponent("cancel.zip"))
        try await writer.addData(Data([42]), path: "book")
        await writer.cancel()
        do {
            try await writer.finalize()
            XCTFail("Finalized a canceled ZIP")
        } catch let error as ZipArchiveWriter.WriteError {
            XCTAssertEqual(error, .closed)
        }
        XCTAssertEqual(try children(of: parent), [])
    }

    func testTaskCancellationDiscardsStagingFile() async throws {
        let parent = try directory()
        let writer = try ZipArchiveWriter(destinationURL: parent.appendingPathComponent("cancel.zip"))
        try await writer.addData(Data([42]), path: "book")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writer.finalize()
        }
        do {
            try await task.value
            XCTFail("Published an archive from a canceled task")
        } catch is CancellationError {}
        XCTAssertEqual(try children(of: parent), [])
    }

    func testFailedPublicationRemovesStagingFileWithoutRemovingDestination() async throws {
        let parent = try directory()
        let destination = parent.appendingPathComponent("directory")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let writer = try ZipArchiveWriter(destinationURL: destination)
        do {
            try await writer.finalize()
            XCTFail("Replaced a directory with an archive")
        } catch is POSIXError {}
        XCTAssertEqual(try children(of: parent), ["directory"])
        XCTAssertEqual(try children(of: destination), [])
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func children(of url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private func le32(in data: Data, at index: Int) -> UInt32 {
        UInt32(data[index]) | UInt32(data[index + 1]) << 8 |
            UInt32(data[index + 2]) << 16 | UInt32(data[index + 3]) << 24
    }
}
