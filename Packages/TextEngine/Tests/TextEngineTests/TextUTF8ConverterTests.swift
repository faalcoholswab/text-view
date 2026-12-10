import Foundation
import XCTest
@testable import TextEngine
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class TextUTF8ConverterTests: XCTestCase {
    private static func hex(_ text: String) -> [UInt8] { text.split(separator: " ").map { UInt8($0, radix: 16)! } }

    private static let samples: [(TextEncodingKind, String, [UInt8])] = [
        (.cp949, "한글 소설을 읽고 있습니다. 제1장 새로운 이야기",
         hex("c7 d1 b1 db 20 bc d2 bc b3 c0 bb 20 c0 d0 b0 ed 20 c0 d6 bd c0 b4 cf b4 d9 2e 20 c1 a6 31 c0 e5 20 bb f5 b7 ce bf ee 20 c0 cc be df b1 e2")),
        (.shiftJIS, "第1章 日本語の物語です。ソフトウェアを読みます。",
         hex("91 e6 31 8f cd 20 93 fa 96 7b 8c ea 82 cc 95 a8 8c ea 82 c5 82 b7 81 42 83 5c 83 74 83 67 83 45 83 46 83 41 82 f0 93 c7 82 dd 82 dc 82 b7 81 42")),
        (.eucJP, "第1章 日本語の物語です。ソフトウェアを読みます。",
         hex("c2 e8 31 be cf 20 c6 fc cb dc b8 ec a4 ce ca aa b8 ec a4 c7 a4 b9 a1 a3 a5 bd a5 d5 a5 c8 a5 a6 a5 a7 a5 a2 a4 f2 c6 c9 a4 df a4 de a4 b9 a1 a3")),
        (.gb18030, "第一章 在这里读简体中文小说，这个故事发生在中国。😀",
         hex("b5 da d2 bb d5 c2 20 d4 da d5 e2 c0 ef b6 c1 bc f2 cc e5 d6 d0 ce c4 d0 a1 cb b5 a3 ac d5 e2 b8 f6 b9 ca ca c2 b7 a2 c9 fa d4 da d6 d0 b9 fa a1 a3 94 39 fc 36")),
        (.big5, "第一章 在這裡讀繁體中文小說，這個故事發生在臺灣。",
         hex("b2 c4 a4 40 b3 b9 20 a6 62 b3 6f b8 cc c5 aa c1 63 c5 e9 a4 a4 a4 e5 a4 70 bb a1 a1 41 b3 6f ad d3 ac 47 a8 c6 b5 6f a5 cd a6 62 bb 4f c6 57 a1 43")),
    ]

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utf8c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func boundaries(_ bytes: [UInt8], text: String, encoding: TextEncodingKind) -> [(UInt64, UInt64)] {
        var pairs: [(UInt64, UInt64)] = []
        var source = 0
        var utf8: UInt64 = 0
        for scalar in text.unicodeScalars {
            pairs.append((UInt64(source), utf8))
            source += TextBoundaries.width(encoding, in: bytes, at: source)
            utf8 += UInt64(UTF8.width(scalar))
        }
        pairs.append((UInt64(source), utf8))
        return pairs
    }

    func testStreamingConversionOfCJKLegacyEncodingsAcrossChunkBoundaries() async throws {
        let directory = try temporaryDirectory()
        for (encoding, line, sample) in Self.samples {
            var bytes: [UInt8] = []
            var text = ""
            for copy in 0..<50 {
                bytes += sample + Array("\(copy)\r\n".utf8)
                text += line + "\(copy)\r\n"
            }
            let source = directory.appendingPathComponent("\(encoding.rawValue).txt")
            try Data(bytes).write(to: source)
            var firstMap: TextOffsetMap?
            for chunkSize in [3, 5, 7, 64, 4096] {
                let destination = directory.appendingPathComponent("\(encoding.rawValue)-\(chunkSize).utf8.txt")
                let result = try await TextUTF8Converter.convert(
                    sourceURL: source, encoding: encoding, destinationURL: destination, chunkSize: chunkSize
                )
                let output = try Data(contentsOf: destination)
                XCTAssertEqual(String(decoding: output, as: UTF8.self), text, "\(encoding) chunk \(chunkSize)")
                XCTAssertEqual(Array(output), Array(text.utf8))
                XCTAssertEqual(result.sourceEncoding, encoding)
                XCTAssertEqual(result.replacementCount, 0)
                XCTAssertEqual(result.utf8ByteCount, UInt64(output.count))
                XCTAssertEqual(result.utf8SHA256, TextSHA256.hexDigest(of: Array(output)))
                XCTAssertEqual(result.sourceSHA256, TextSHA256.hexDigest(of: bytes))
                XCTAssertGreaterThan(result.offsetMap.checkpointCount, 3)
                XCTAssertEqual(result.offsetMap.sourceOffsets, result.offsetMap.sourceOffsets.sorted())
                XCTAssertEqual(result.offsetMap.utf8Offsets, result.offsetMap.utf8Offsets.sorted())
                if let firstMap { XCTAssertEqual(result.offsetMap, firstMap, "\(encoding) chunk \(chunkSize)") }
                firstMap = firstMap ?? result.offsetMap

                guard chunkSize == 7 else { continue }
                let remapper = TextOffsetRemapper(map: result.offsetMap, sourceFileURL: source, encoding: encoding)
                let pairs = boundaries(bytes, text: text, encoding: encoding)
                XCTAssertEqual(try remapper.utf8Offsets(forSourceOffsets: pairs.map(\.0)), pairs.map(\.1), "\(encoding)")
                XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: pairs.map(\.1)), pairs.map(\.0), "\(encoding)")
            }
        }
    }

    func testOffsetsInsideAScalarSnapToItsStart() async throws {
        let directory = try temporaryDirectory()
        let (_, text, sample) = Self.samples[0]
        let source = directory.appendingPathComponent("ko.txt")
        try Data(sample).write(to: source)
        let result = try await TextUTF8Converter.convert(
            sourceURL: source, encoding: .cp949, destinationURL: directory.appendingPathComponent("ko.utf8"), chunkSize: 5
        )
        let remapper = TextOffsetRemapper(map: result.offsetMap, sourceFileURL: source, encoding: .cp949)
        // "한" is bytes 0-1 in CP949 and 0-2 in UTF-8; "글" follows.
        XCTAssertEqual(try remapper.utf8Offset(forSourceOffset: 1), 0)
        XCTAssertEqual(try remapper.utf8Offset(forSourceOffset: 2), 3)
        XCTAssertEqual(try remapper.sourceOffset(forUTF8Offset: 4), 2)
        XCTAssertEqual(try remapper.sourceOffset(forUTF8Offset: 5), 2)
        XCTAssertEqual(try remapper.utf8Offset(forSourceOffset: UInt64(sample.count) + 10), UInt64(text.utf8.count))
        XCTAssertEqual(try remapper.sourceOffset(forUTF8Offset: UInt64(text.utf8.count)), UInt64(sample.count))
    }

    func testByteOrderMarkIsDroppedAndMapsToTheStart() async throws {
        let directory = try temporaryDirectory()
        let text = "가나다 ABC 😀\n"
        var bytes: [UInt8] = [0xFF, 0xFE]
        for unit in text.utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        let source = directory.appendingPathComponent("u16.txt")
        try Data(bytes).write(to: source)
        let destination = directory.appendingPathComponent("u16.utf8")
        let result = try await TextUTF8Converter.convert(sourceURL: source, encoding: nil, destinationURL: destination, chunkSize: 3)
        XCTAssertEqual(try Data(contentsOf: destination), Data(text.utf8))
        XCTAssertEqual(result.sourceEncoding, .utf16LE)
        let remapper = TextOffsetRemapper(map: result.offsetMap, sourceFileURL: source, encoding: .utf16LE)
        XCTAssertEqual(try remapper.utf8Offsets(forSourceOffsets: [0, 1, 2, 4]), [0, 0, 0, 3])
        XCTAssertEqual(try remapper.sourceOffset(forUTF8Offset: 0), 2)
    }

    func testExplicitUTF16PreservesTheNULAfterAnAmbiguousBOM() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source")
        let destination = directory.appendingPathComponent("utf8")
        try Data([0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00]).write(to: source)
        let narrow = try await TextUTF8Converter.convert(
            sourceURL: source, encoding: .utf16LE, destinationURL: destination, chunkSize: 1
        )
        XCTAssertEqual(try Data(contentsOf: destination), Data([0x00, 0x41]))
        let remapper = TextOffsetRemapper(map: narrow.offsetMap, sourceFileURL: source, encoding: .utf16LE)
        XCTAssertEqual(try remapper.utf8Offsets(forSourceOffsets: [0, 1, 2, 3, 4, 5, 6]), [0, 0, 0, 0, 1, 1, 2])
        XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: [0, 1, 2]), [2, 4, 6])

        try Data([0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00]).write(to: source)
        for override: TextEncodingKind? in [.utf32LE, nil] {
            let wide = try await TextUTF8Converter.convert(
                sourceURL: source, encoding: override, destinationURL: destination, chunkSize: 1
            )
            XCTAssertEqual(wide.sourceEncoding, .utf32LE)
            XCTAssertEqual(try Data(contentsOf: destination), Data([0x41]))
            let remapper = TextOffsetRemapper(map: wide.offsetMap, sourceFileURL: source, encoding: .utf32LE)
            XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: [0, 1]), [4, 8])
        }
    }

    func testAlreadyUTF8IsRefusedWithoutLeavingABackup() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("book.txt")
        try Data("이미 UTF-8 문서예요.\n".utf8).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        do {
            try await TextUTF8Converter.convertInPlace(file, bookID: "B1", encoding: nil, store: store)
            XCTFail("expected alreadyUTF8")
        } catch let error as TextUTF8ConversionError {
            XCTAssertEqual(error, .alreadyUTF8)
        }
        XCTAssertFalse(TextUTF8Converter.hasBackup(bookID: "B1", in: store))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.backupURL(for: "B1").path))
        XCTAssertEqual(try Data(contentsOf: file), Data("이미 UTF-8 문서예요.\n".utf8))
    }

    func testConvertInPlaceKeepsABackupAndRestoreRemapsBack() async throws {
        let directory = try temporaryDirectory()
        let (encoding, line, sample) = Self.samples[1]
        var original: [UInt8] = []
        for _ in 0..<40 { original += sample + [0x0A] }
        let file = directory.appendingPathComponent("book.txt")
        try Data(original).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups", isDirectory: true))

        let prepared = try await TextUTF8Converter.convertInPlace(
            file, bookID: "BOOK", encoding: encoding, originalPreferredEncodingID: "shiftJIS", store: store, chunkSize: 11
        )
        let expected = String(repeating: line + "\n", count: 40)
        XCTAssertEqual(try Data(contentsOf: file), Data(expected.utf8))
        XCTAssertTrue(TextUTF8Converter.hasBackup(bookID: "BOOK", in: store))
        XCTAssertEqual(try Data(contentsOf: store.backupURL(for: "BOOK")), Data(original))
        let info = try store.info(bookID: "BOOK")
        XCTAssertEqual(info, prepared.info)
        XCTAssertEqual(info.sourceEncodingID, "shiftJIS")
        XCTAssertEqual(info.originalPreferredEncodingID, "shiftJIS")
        XCTAssertEqual(info.utf8SHA256, try TextUTF8Converter.digest(of: file).sha256)
        XCTAssertEqual(info.sourceSHA256, TextSHA256.hexDigest(of: original))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.convertedFileURL.path), "the converted copy was renamed")

        let lineBytes = UInt64(sample.count + 1)
        let lineUTF8 = UInt64(line.utf8.count + 1)
        let remapper = try store.remapper(bookID: "BOOK")
        XCTAssertEqual(try remapper.utf8Offset(forSourceOffset: lineBytes * 7), lineUTF8 * 7)
        XCTAssertEqual(try remapper.sourceOffset(forUTF8Offset: lineUTF8 * 31), lineBytes * 31)

        do {
            _ = try await TextUTF8Converter.convertInPlace(file, bookID: "BOOK", encoding: .shiftJIS, store: store)
            XCTFail("expected backupExists")
        } catch let error as TextUTF8ConversionError {
            XCTAssertEqual(error, .backupExists)
        }
        XCTAssertEqual(try Data(contentsOf: store.backupURL(for: "BOOK")), Data(original))

        let restored = try TextUTF8Converter.restoreFromBackup(bookID: "BOOK", store: store, to: file)
        XCTAssertEqual(restored, info)
        XCTAssertEqual(try Data(contentsOf: file), Data(original))
        XCTAssertFalse(TextUTF8Converter.hasBackup(bookID: "BOOK", in: store))
        XCTAssertThrowsError(try TextUTF8Converter.restoreFromBackup(bookID: "BOOK", store: store, to: file)) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .noBackup)
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertEqual(leftovers, [])
    }

    func testDamagedBackupIsNeverRestored() async throws {
        let directory = try temporaryDirectory()
        let (encoding, _, sample) = Self.samples[0]
        let file = directory.appendingPathComponent("book.txt")
        try Data(sample).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        try await TextUTF8Converter.convertInPlace(file, bookID: "X", encoding: encoding, store: store)
        let converted = try Data(contentsOf: file)

        var damaged = sample
        damaged[3] ^= 0x01
        try Data(damaged).write(to: store.backupURL(for: "X"))
        XCTAssertThrowsError(try TextUTF8Converter.restoreFromBackup(bookID: "X", store: store, to: file)) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged)
        }
        XCTAssertEqual(try Data(contentsOf: file), converted, "the current file is untouched")

        try Data(sample).write(to: store.backupURL(for: "X"))
        try Data("bad map".utf8).write(to: store.mapURL(for: "X"))
        XCTAssertThrowsError(try store.remapper(bookID: "X"))
        XCTAssertThrowsError(try TextUTF8Converter.prepareRestore(bookID: "X", store: store))
    }

    func testOffsetMapEncodingRoundTripsAndDetectsDamage() async throws {
        let directory = try temporaryDirectory()
        let (encoding, _, sample) = Self.samples[3]
        var bytes: [UInt8] = []
        for _ in 0..<80 { bytes += sample + [0x0A] }
        let source = directory.appendingPathComponent("gb.txt")
        try Data(bytes).write(to: source)
        let result = try await TextUTF8Converter.convert(
            sourceURL: source, encoding: encoding, destinationURL: directory.appendingPathComponent("gb.utf8")
        )
        let data = result.offsetMap.encoded()
        XCTAssertEqual(TextOffsetMap(decoding: data), result.offsetMap)
        var damaged = data
        damaged[damaged.count / 2] ^= 0x10
        XCTAssertNil(TextOffsetMap(decoding: damaged))
        XCTAssertNil(TextOffsetMap(decoding: data.prefix(10)))
    }

    func testJournalResolution() {
        let journal = TextConversionJournal(
            kind: .convert, bookID: "B", transactionID: UUID(), fromByteCount: 10, fromSHA256: "old",
            toByteCount: 14, toSHA256: "new", toEncodingID: "utf8"
        )
        XCTAssertEqual(journal.resolve(fileSHA256: "new", recordApplied: true), .alreadyApplied)
        XCTAssertEqual(journal.resolve(fileSHA256: "new", recordApplied: false), .apply)
        XCTAssertEqual(journal.resolve(fileSHA256: "old", recordApplied: false), .abandon)
        // Nothing establishes what happened: a missing or edited file keeps the journal and backup.
        XCTAssertEqual(journal.resolve(fileSHA256: nil, recordApplied: false), .conflict)
        XCTAssertEqual(journal.resolve(fileSHA256: "edited", recordApplied: false), .conflict)
        XCTAssertEqual(journal.resolve(fileSHA256: "old", recordApplied: true), .conflict)
        XCTAssertEqual(journal.resolve(fileSHA256: nil, recordApplied: true), .conflict)
    }

    func testJournalDestinationIsRecordedAndValidated() throws {
        let library = try temporaryDirectory()
        let id = UUID()
        let journal = TextConversionJournal(
            kind: .convert, bookID: "B", transactionID: id, fromByteCount: 1, fromSHA256: "a",
            toByteCount: 2, toSHA256: "b", toEncodingID: "utf8"
        )
        XCTAssertNil(journal.destinationURL(in: library), "no destination recorded")
        let destined = journal.replacing(fileNamed: "B.txt")
        XCTAssertEqual(destined.transactionID, id)
        XCTAssertEqual(destined.destinationURL(in: library), library.appendingPathComponent("B.txt"))
        XCTAssertEqual(
            destined.stagingURL(in: library),
            TextUTF8Converter.stagingURL(for: library.appendingPathComponent("B.txt"), transactionID: id)
        )
        for bad in ["../B.txt", "C.txt", "B.", "B", "B.txt/x", "B.a.txt", ".B.txt"] {
            XCTAssertNil(journal.replacing(fileNamed: bad).destinationURL(in: library), bad)
        }
        let store = TextUTF8BackupStore(directory: try temporaryDirectory())
        try store.writeJournal(destined)
        XCTAssertEqual(store.journal(bookID: "B")?.destinationFileName, "B.txt")
    }

    func testAWriteThatRestoresTheModificationTimeIsStillSeen() throws {
        let file = try temporaryDirectory().appendingPathComponent("live.txt")
        try Data("abcdef".utf8).write(to: file)
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        let before = try TextUTF8Converter.LiveFileState(file)
        Thread.sleep(forTimeInterval: 0.01)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("X".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let after = try TextUTF8Converter.LiveFileState(file)
        XCTAssertEqual(after.size, before.size)
        XCTAssertEqual(after.inode, before.inode)
        XCTAssertNotEqual(after, before)
        XCTAssertNotEqual(
            [after.changedSeconds, after.changedNanoseconds], [before.changedSeconds, before.changedNanoseconds],
            "the change time moves even when the modification time is put back"
        )
        XCTAssertThrowsError(try TextUTF8Converter.LiveFileState(file.deletingLastPathComponent()), "not a regular file")
    }

    func testCleanupRemovesEveryWorkingCopyButKeepsTheBackup() throws {
        let store = TextUTF8BackupStore(directory: try temporaryDirectory())
        let parts = ["bak", "utf8", "restore"].map { store.partURL(for: "B", $0) }
        for url in parts + [store.backupURL(for: "B")] { try Data("x".utf8).write(to: url) }
        XCTAssertEqual(store.restoreCopyBookIDs(), ["B"])
        try store.removePreparedCopies(bookID: "B")
        try store.removePreparedCopies(bookID: "B")
        for url in parts { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.backupURL(for: "B").path))
        XCTAssertEqual(store.restoreCopyBookIDs(), [])
    }

    func testJournalsPersistAndAreListed() throws {
        let store = TextUTF8BackupStore(directory: try temporaryDirectory())
        let journal = TextConversionJournal(
            kind: .restore, bookID: "B2", transactionID: UUID(),
            fromByteCount: 1, fromSHA256: "a", toByteCount: 2, toSHA256: "b", toEncodingID: nil
        )
        try store.writeJournal(journal)
        try Data("{".utf8).write(to: store.directory.appendingPathComponent("B3.journal"))
        XCTAssertEqual(store.journals(), [journal])
        XCTAssertEqual(store.journal(bookID: "B2")?.transactionID, journal.transactionID)
        XCTAssertTrue(store.hasJournal(bookID: "B2"))
        XCTAssertTrue(try store.journalExists(bookID: "B2"))
        XCTAssertNil(store.journal(bookID: "B3"))
        try store.removeJournal(bookID: "B2")
        try store.removeJournal(bookID: "B2")
        XCTAssertEqual(store.journals(), [])
        XCTAssertFalse(store.hasJournal(bookID: "B2"))
        XCTAssertFalse(try store.journalExists(bookID: "B2"))
        let fileAsDir = store.directory.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: fileAsDir)
        XCTAssertThrowsError(try TextUTF8BackupStore(directory: fileAsDir).journalExists(bookID: "B2"))
    }

    func testConversionIsBoundToTheShownRevision() async throws {
        let directory = try temporaryDirectory()
        let (encoding, _, sample) = Self.samples[0]
        let file = directory.appendingPathComponent("book.txt")
        try Data(sample).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        do {
            _ = try await TextUTF8Converter.prepareConversion(
                of: file, bookID: "R", encoding: encoding, originalPreferredEncodingID: nil,
                expectedSourceSHA256: TextSHA256.hexDigest(of: Array("another revision".utf8)), store: store
            )
            XCTFail("expected sourceChanged")
        } catch let error as TextUTF8ConversionError {
            XCTAssertEqual(error, .sourceChanged)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [])
        let prepared = try await TextUTF8Converter.prepareConversion(
            of: file, bookID: "R", encoding: encoding, originalPreferredEncodingID: nil,
            expectedSourceSHA256: TextSHA256.hexDigest(of: sample), store: store
        )
        XCTAssertFalse(prepared.isByteIdentical)
        XCTAssertTrue(store.isPreparing(bookID: "R"), "a preparation is tracked until a journal takes over")
        XCTAssertEqual(store.preparingBookIDs(), ["R"])
        try TextUTF8Converter.discard(prepared, store: store)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [])
    }

    func testCommitRefusesAFileEditedAfterPreparationAndStagesNextToTheBook() async throws {
        let directory = try temporaryDirectory()
        let (encoding, line, sample) = Self.samples[2]
        let books = directory.appendingPathComponent("Books", isDirectory: true)
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let file = books.appendingPathComponent("book.txt")
        try Data(sample).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        let prepared = try await TextUTF8Converter.prepareConversion(
            of: file, bookID: "E", encoding: encoding, originalPreferredEncodingID: nil, store: store
        )
        var edited = sample
        edited[0] ^= 0x01
        try Data(edited).write(to: file)
        let transaction = UUID()
        XCTAssertThrowsError(try TextUTF8Converter.commit(prepared, replacing: file, transactionID: transaction)) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .sourceChanged)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data(edited))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path), ["book.txt"], "a refused commit leaves no staging")

        let staging = TextUTF8Converter.stagingURL(for: file, transactionID: transaction)
        XCTAssertEqual(staging.deletingLastPathComponent().path, books.path)
        XCTAssertTrue(staging.lastPathComponent.hasPrefix("."))
        try Data("partial".utf8).write(to: staging)
        try TextUTF8Converter.removeStaging(for: file, transactionID: transaction)
        try TextUTF8Converter.removeStaging(for: file, transactionID: transaction)

        try Data(sample).write(to: file)
        try TextUTF8Converter.commit(prepared, replacing: file, transactionID: transaction)
        XCTAssertEqual(try Data(contentsOf: file), Data(line.utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: books.path), ["book.txt"], "no staged copy is left")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.convertedFileURL.path))
    }

    func testCommitHoldsTheLiveLockAndRefusesAnAtomicSaveAfterDigestVerification() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("book")
        let original = Data([0xFF, 0xFE, 0x41, 0x00])
        let edit = Data([0xFF, 0xFE, 0x42, 0x00])
        try original.write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        let prepared = try await TextUTF8Converter.prepareConversion(
            of: file, bookID: "concurrent", encoding: .utf16LE, originalPreferredEncodingID: nil, store: store
        )
        let info = prepared.info
        let transaction = UUID()
        XCTAssertThrowsError(try TextUTF8Converter.replaceVerified(
            file, holding: (info.sourceByteCount, info.sourceSHA256), with: prepared.convertedFileURL,
            holding: (info.utf8ByteCount, info.utf8SHA256), transactionID: transaction
        ) {
            let saved = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { saved.signal() }
                do {
                    let writer = try FileHandle(forWritingTo: file)
                    defer { try? writer.close() }
                    let lockResult = flock(writer.fileDescriptor, LOCK_EX | LOCK_NB)
                    let lockError = errno
                    XCTAssertEqual(lockResult, -1)
                    XCTAssertEqual(lockError, EWOULDBLOCK)
                    try edit.write(to: file, options: .atomic)
                } catch {
                    XCTFail("Concurrent save failed: \(error)")
                }
            }
            guard saved.wait(timeout: .now() + 5) == .success else { throw POSIXError(.ETIMEDOUT) }
        }) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .sourceChanged)
        }
        XCTAssertEqual(try Data(contentsOf: file), edit)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: TextUTF8Converter.stagingURL(for: file, transactionID: transaction).path
        ))
    }

    func testReplayBindsTheBackupToTheJournalsFiles() async throws {
        let directory = try temporaryDirectory()
        let (encoding, _, sample) = Self.samples[1]
        let file = directory.appendingPathComponent("book.txt")
        try Data(sample).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        let prepared = try await TextUTF8Converter.convertInPlace(file, bookID: "J", encoding: encoding, store: store)
        let info = prepared.info
        func journal(_ kind: TextConversionJournal.Kind, fromSHA256: String? = nil) -> TextConversionJournal {
            let original = (info.sourceByteCount, info.sourceSHA256)
            let converted = (info.utf8ByteCount, info.utf8SHA256)
            let (from, to) = kind == .convert ? (original, converted) : (converted, original)
            return TextConversionJournal(
                kind: kind, bookID: "J", transactionID: UUID(), fromByteCount: from.0, fromSHA256: fromSHA256 ?? from.1,
                toByteCount: to.0, toSHA256: to.1, toEncodingID: nil
            )
        }
        XCTAssertNoThrow(try store.verifiedRemapper(for: journal(.convert)))
        XCTAssertNoThrow(try store.verifiedRemapper(for: journal(.restore)))
        XCTAssertThrowsError(try store.verifiedRemapper(for: journal(.convert, fromSHA256: String(repeating: "0", count: 64)))) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged)
        }
    }

    func testFailedCleanupKeepsThePreparationMarker() async throws {
        let directory = try temporaryDirectory()
        let store = TextUTF8BackupStore(directory: directory)
        try store.markPreparing(bookID: "C")
        // A backup path that cannot be unlinked (a non-empty directory) fails the cleanup.
        let blocker = store.backupURL(for: "C")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data().write(to: blocker.appendingPathComponent("x"))
        XCTAssertThrowsError(try store.discardPreparation(bookID: "C"))
        XCTAssertTrue(store.isPreparing(bookID: "C"), "the marker stays so the next launch retries")
        try FileManager.default.removeItem(at: blocker)
        try store.discardPreparation(bookID: "C")
        XCTAssertFalse(store.isPreparing(bookID: "C"))
    }

    func testRestoreRefusesASameSizeEditAndKeepsTheBackup() async throws {
        let directory = try temporaryDirectory()
        let (encoding, line, sample) = Self.samples[4]
        let file = directory.appendingPathComponent("book.txt")
        try Data(sample).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        try await TextUTF8Converter.convertInPlace(file, bookID: "S", encoding: encoding, store: store)
        XCTAssertFalse(store.isPreparing(bookID: "S"))
        var edited = Array(line.utf8)
        edited[edited.count - 1] = UInt8(ascii: "!")
        try Data(edited).write(to: file)
        let prepared = try TextUTF8Converter.prepareRestore(bookID: "S", store: store)
        XCTAssertThrowsError(try TextUTF8Converter.commit(prepared, replacing: file)) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .sourceChanged)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data(edited), "the edit is never overwritten")
        XCTAssertTrue(store.hasBackup(bookID: "S"))
        XCTAssertNoThrow(try store.verifiedRemapper(bookID: "S"))

        var damaged = sample
        damaged[1] ^= 0x02
        try Data(damaged).write(to: store.backupURL(for: "S"))
        XCTAssertThrowsError(try store.verifiedRemapper(bookID: "S")) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged)
        }
    }

    func testByteIdenticalConversionReplacesNothing() async throws {
        let directory = try temporaryDirectory()
        let ascii = Data("Plain ASCII text read as CP949.\nSecond line.\n".utf8)
        let file = directory.appendingPathComponent("ascii.txt")
        try ascii.write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        let prepared = try await TextUTF8Converter.convertInPlace(file, bookID: "A", encoding: .cp949, store: store)
        XCTAssertTrue(prepared.isByteIdentical)
        XCTAssertNil(prepared.remapper)
        XCTAssertEqual(prepared.info.sourceSHA256, prepared.info.utf8SHA256)
        XCTAssertEqual(try Data(contentsOf: file), ascii)
        XCTAssertFalse(store.hasBackup(bookID: "A"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [])
    }

    func testRetryingConversionPreservesSurvivingBackupWhenMapIsMissing() async throws {
        let directory = try temporaryDirectory()
        let (encoding, _, sample) = Self.samples[0]
        let file = directory.appendingPathComponent("book.txt")
        try Data(sample).write(to: file)
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("Backups"))
        try await TextUTF8Converter.convertInPlace(file, bookID: "M", encoding: encoding, store: store)
        XCTAssertTrue(store.hasBackup(bookID: "M"))
        try FileManager.default.removeItem(at: store.mapURL(for: "M"))
        XCTAssertEqual(store.backupState(bookID: "M"), .damaged)
        do {
            _ = try await TextUTF8Converter.prepareConversion(
                of: file, bookID: "M", encoding: encoding, originalPreferredEncodingID: nil, store: store
            )
            XCTFail("expected backupDamaged")
        } catch let error as TextUTF8ConversionError {
            XCTAssertEqual(error, .backupDamaged)
        }
        XCTAssertEqual(try Data(contentsOf: store.backupURL(for: "M")), Data(sample), "original backup must survive retry")
    }
}
