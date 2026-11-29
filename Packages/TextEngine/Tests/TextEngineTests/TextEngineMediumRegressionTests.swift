import Foundation
import XCTest
@testable import TextEngine

final class TextEngineMediumRegressionTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func fingerprint(fileSize: UInt64) -> TextPaginationFingerprint {
        TextPaginationFingerprint(
            documentID: "book", fileSize: fileSize, contentIdentity: "test", encodingID: TextEncodingKind.utf8.rawValue,
            lineBreakMode: "preserve",
            typesetting: TextPageTypesettingKey(
                cutter: "test", pageWidth: 1, pageHeight: 1, fontName: "", fontSize: 1,
                lineHeightMultiple: 1, kern: 0, paragraphSpacing: 0, firstLineIndent: 0,
                alignment: 0, hyphenationFactor: 0
            ),
            osVersionSalt: "test"
        )
    }

    private struct OneUnitFitter: TextPageFitting {
        func pageLength(of text: String, beginsParagraph: Bool) throws -> Int { 1 }
    }

    private func legacyPaginationData(fingerprint: TextPaginationFingerprint, firstPageStart: UInt64) -> Data {
        var bytes = Array("TPX1".utf8)
        let description = Array(fingerprint.canonicalDescription.utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(TextPaginationFingerprint.formatVersion))
        append(UInt32(description.count))
        bytes += description
        append(fingerprint.fileSize)
        bytes.append(1)
        append(UInt64(1))
        append(firstPageStart)
        append(fingerprint.fileSize)
        bytes += TextSHA256.digest(of: bytes)
        return Data(bytes)
    }

    func testExactBackwardCP949ReadResolvesAmbiguousPairing() async throws {
        let url = try directory().appendingPathComponent("ambiguous.txt")
        let pair: [UInt8] = [0xB0, 0xA1]
        try Data(Array(repeating: pair, count: 65_537).joined()).write(to: url)
        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .cp949, chunkSize: 2)

        let read = try await loader.chunk(endingAt: loader.fileSize)
        let chunk = try XCTUnwrap(read)
        XCTAssertEqual(chunk.byteRange, 131_072..<131_074)
        XCTAssertEqual(chunk.text, "\u{AC00}")
        await loader.close()
    }

    func testBackwardCP949ReadRealignsTheGuessedEndAfterAColdSeek() async throws {
        let url = try directory().appendingPathComponent("ambiguous.txt")
        let pair: [UInt8] = [0xB0, 0xA1]
        try Data(Array(repeating: pair, count: 65_540).joined()).write(to: url)
        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .cp949, chunkSize: 3)

        let sought = try await loader.chunk(at: 131_076)
        let read = try await loader.chunk(before: sought)
        let previous = try XCTUnwrap(read)
        XCTAssertEqual(previous.byteRange, 131_072..<131_074)
        XCTAssertEqual(previous.text, "\u{AC00}")
        await loader.close()
    }

    func testPaginationCompletesBOMOnlyFilesAndRejectsSkippedFirstBytes() async throws {
        let directory = try directory()
        let bomFile = directory.appendingPathComponent("bom.txt")
        try Data([0xEF, 0xBB, 0xBF]).write(to: bomFile)
        let bomFingerprint = fingerprint(fileSize: 3)
        let empty = try await TextStreamingPaginator.paginate(
            fileURL: bomFile, encoding: .utf8, reflow: .preserve, fingerprint: bomFingerprint,
            fitter: OneUnitFitter(), chunkSize: 1
        )
        XCTAssertEqual(empty.pageCount, 0)
        XCTAssertTrue(empty.isComplete)
        let cache = TextPaginationCache(directory: directory.appendingPathComponent("cache", isDirectory: true))
        try cache.store(empty)
        XCTAssertEqual(cache.load(bomFingerprint), empty)

        let plainFingerprint = fingerprint(fileSize: 2)
        var skipped = TextPaginationIndex(fingerprint: plainFingerprint, fileSize: 2)
        skipped.append(startByteOffset: 1, endByteOffset: 2)
        skipped.markComplete()
        XCTAssertEqual(skipped.pageCount, 0)
        XCTAssertFalse(skipped.isComplete)

        let invalid = TextPaginationIndex(
            fingerprint: plainFingerprint, fileSize: 2,
            pages: [TextPageCheckpoint(pageIndex: 0, startByteOffset: 1, endByteOffset: 2)], isComplete: true,
            contentStartByteOffset: 0
        )
        XCTAssertNil(TextPaginationIndex(decoding: invalid.encoded(), expecting: plainFingerprint))
        let oldSkipped = legacyPaginationData(fingerprint: plainFingerprint, firstPageStart: 1)
        XCTAssertNil(TextPaginationIndex(decoding: oldSkipped, expecting: plainFingerprint))

        let oldBOMFingerprint = fingerprint(fileSize: 4)
        let oldBOM = legacyPaginationData(fingerprint: oldBOMFingerprint, firstPageStart: 3)
        let oldIndex = try XCTUnwrap(TextPaginationIndex(decoding: oldBOM, expecting: oldBOMFingerprint))
        XCTAssertTrue(oldIndex.isComplete)
        XCTAssertEqual(oldIndex.pages, [TextPageCheckpoint(pageIndex: 0, startByteOffset: 3, endByteOffset: 4)])

        var inferred = TextPaginationIndex(fingerprint: oldBOMFingerprint, fileSize: 4)
        var reopened = try XCTUnwrap(TextPaginationIndex(decoding: inferred.encoded(), expecting: oldBOMFingerprint))
        inferred.append(startByteOffset: 3, endByteOffset: 4)
        inferred.markComplete()
        reopened.append(startByteOffset: 3, endByteOffset: 4)
        reopened.markComplete()
        XCTAssertEqual(inferred, oldIndex)
        XCTAssertEqual(reopened, inferred)
        XCTAssertEqual(inferred.pageIndex(forByteOffset: 0), 0)

        var explicit = TextPaginationIndex(fingerprint: oldBOMFingerprint, fileSize: 4, contentStartByteOffset: 0)
        explicit.append(startByteOffset: 3, endByteOffset: 4)
        explicit.markComplete()
        XCTAssertEqual(explicit.pageCount, 0)
        XCTAssertFalse(explicit.isComplete)
    }

    func testConversionPreservesLeadingFEFFAndRemapsAcrossTheSignature() async throws {
        let directory = try directory()
        let url = directory.appendingPathComponent("leading.txt")
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("backups", isDirectory: true))
        try Data([0xFF, 0xFE, 0xFF, 0xFE, 0x41, 0x00]).write(to: url)
        _ = try await TextUTF8Converter.convertInPlace(
            url, bookID: "book", encoding: .utf16LE, store: store, chunkSize: 1
        )
        XCTAssertEqual(try Data(contentsOf: url), Data([0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF, 0x41]))

        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 1)
        let first = try await loader.chunk(at: 0)
        XCTAssertEqual(first.text, "\u{FEFF}")
        XCTAssertEqual(first.byteRange, 3..<6)
        let second = try await loader.chunk(after: first)
        XCTAssertEqual(second?.text, "A")
        await loader.close()

        let remapper = try store.verifiedRemapper(bookID: "book")
        XCTAssertEqual(try remapper.utf8Offsets(forSourceOffsets: [0, 1, 2, 3, 4, 5, 6]), [3, 3, 3, 3, 6, 6, 7])
        XCTAssertEqual(try remapper.sourceOffsets(forUTF8Offsets: [0, 1, 2, 3, 4, 5, 6, 7]), [2, 2, 2, 2, 2, 2, 4, 6])
    }

    func testChunkFromReplacedSnapshotCannotContinueInsideAScalar() async throws {
        let url = try directory().appendingPathComponent("snapshot.txt")
        try Data("AB".utf8).write(to: url)
        let cache = TextChunkCache()
        let oldLoader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 1, cache: cache)
        let oldChunk = try await oldLoader.chunk(at: 0)
        XCTAssertEqual(oldChunk.byteRange, 0..<1)

        try Data([0xC3, 0xA9]).write(to: url, options: .atomic)
        let newLoader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 1, cache: cache)
        let newChunk = try await newLoader.chunk(at: 0)
        XCTAssertEqual(newChunk.byteRange, 0..<2)
        do {
            _ = try await newLoader.chunk(after: oldChunk)
            XCTFail("Accepted a chunk from a different snapshot")
        } catch {
            XCTAssertEqual(error as? TextLoadingError, .readFailed)
        }
        await oldLoader.close()
        await newLoader.close()
    }

    func testConversionHashesTheOpenSnapshotAfterSourcePathIsReplaced() async throws {
        let directory = try directory()
        let source = directory.appendingPathComponent("source.txt")
        let output = directory.appendingPathComponent("converted.txt")
        let original = Data([0xFF, 0xFE, 0x41, 0x00])
        try original.write(to: source)
        let loader = try FileTextChunkLoader(fileURL: source, encodingOverride: .utf16LE, chunkSize: 2)
        try Data([0xFF, 0xFE, 0x42, 0x00]).write(to: source, options: .atomic)

        let conversion = try await TextUTF8Converter.write(loader, to: output)
        await loader.close()
        XCTAssertEqual(try Data(contentsOf: output), Data("A".utf8))
        XCTAssertEqual(conversion.sourceByteCount, UInt64(original.count))
        XCTAssertEqual(conversion.sourceSHA256, TextSHA256.hexDigest(of: original))
    }

    func testVerifiedRemapperRejectsAnotherConversionsMapOfTheSameSize() async throws {
        let directory = try directory()
        let a = directory.appendingPathComponent("a.txt")
        let b = directory.appendingPathComponent("b.txt")
        let store = TextUTF8BackupStore(directory: directory.appendingPathComponent("backups", isDirectory: true))
        let prefix = Data(repeating: 0x41, count: 1_023)
        try (prefix + Data([0x80, 0x41])).write(to: a)
        try (prefix + Data([0x41, 0x80])).write(to: b)
        for (bookID, url) in [("a", a), ("b", b)] {
            _ = try await TextUTF8Converter.prepareConversion(
                of: url, bookID: bookID, encoding: .windows1252, originalPreferredEncodingID: nil,
                store: store, chunkSize: 1_024
            )
        }

        let remapper = try store.verifiedRemapper(bookID: "a")
        XCTAssertEqual(try remapper.utf8Offset(forSourceOffset: 1_024), 1_026)
        let originalMap = try Data(contentsOf: store.mapURL(for: "a"))
        let otherMap = try Data(contentsOf: store.mapURL(for: "b"))
        XCTAssertNotEqual(originalMap, otherMap)
        try otherMap.write(to: store.mapURL(for: "a"), options: .atomic)
        XCTAssertEqual(store.backupState(bookID: "a"), .damaged)
        XCTAssertThrowsError(try store.offsetMap(bookID: "a")) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged)
        }
        XCTAssertThrowsError(try store.verifiedRemapper(bookID: "a")) {
            XCTAssertEqual($0 as? TextUTF8ConversionError, .backupDamaged)
        }

        try originalMap.write(to: store.mapURL(for: "a"), options: .atomic)
        let infoURL = store.infoURL(for: "a")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: infoURL))
        var legacyInfo = try XCTUnwrap(json as? [String: Any])
        legacyInfo.removeValue(forKey: "offsetMapSHA256")
        try JSONSerialization.data(withJSONObject: legacyInfo).write(to: infoURL, options: .atomic)
        XCTAssertEqual(store.backupState(bookID: "a"), .intact)
        let legacyRemapper = try store.verifiedRemapper(bookID: "a")
        XCTAssertEqual(try store.offsetMap(bookID: "a"), legacyRemapper.map)
        XCTAssertEqual(try legacyRemapper.utf8Offset(forSourceOffset: 1_024), 1_026)
    }

    func testPaginationCheckpointWritesSerializeLinearPageRecords() async throws {
        let directory = try directory()
        let url = directory.appendingPathComponent("pages.txt")
        let size = 64
        try Data(repeating: 0x61, count: size).write(to: url)
        let fingerprint = self.fingerprint(fileSize: UInt64(size))
        let cache = TextPaginationCache(directory: directory.appendingPathComponent("cache", isDirectory: true))
        let token = cache.publicationToken(documentID: fingerprint.documentID)
        defer { cache.revoke(token) }
        var callbacks = 0

        let complete = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint,
            fitter: OneUnitFitter(), chunkSize: 1, checkpoint: { prefix in
                callbacks += 1
                XCTAssertTrue(try cache.storeCheckpoint(prefix, token: token))
            }
        )
        XCTAssertEqual(complete.pageCount, size)
        XCTAssertEqual(callbacks, size - 1)
        XCTAssertLessThanOrEqual(cache.checkpointIOBytes, UInt64(512 * size))
        let saved = try XCTUnwrap(cache.loadForPagination(fingerprint, token: token))
        XCTAssertEqual(saved.pageCount, size - 1)
        XCTAssertEqual(saved.pages, Array(complete.pages.prefix(saved.pageCount)))

        let checkpointURL = cache.fileURL(for: fingerprint)
        let checkpoint = try Data(contentsOf: checkpointURL)
        try checkpoint.dropLast().write(to: checkpointURL, options: .atomic)
        let recovered = try XCTUnwrap(cache.loadForPagination(fingerprint, token: token))
        XCTAssertEqual(recovered.pages, Array(complete.pages.prefix(size - 2)))
        XCTAssertTrue(try cache.storeCheckpoint(saved, token: token))
        XCTAssertEqual(cache.loadForPagination(fingerprint, token: token), saved)

        XCTAssertTrue(try cache.store(complete, token: token))
        XCTAssertEqual(cache.load(fingerprint), complete)
    }

    func testInterruptedPaginationKeepsEveryRequestedCheckpointAfterResuming() async throws {
        enum Stop: Error { case interrupted }
        let directory = try directory()
        let url = directory.appendingPathComponent("pages.txt")
        let size = 420
        try Data(repeating: 0x61, count: size).write(to: url)
        let fingerprint = self.fingerprint(fileSize: UInt64(size))
        let cache = TextPaginationCache(directory: directory.appendingPathComponent("cache", isDirectory: true))

        func paginate(until stopPage: Int, resumingAt startPage: Int) async throws {
            let token = cache.publicationToken(documentID: fingerprint.documentID)
            defer { cache.revoke(token) }
            let saved = cache.loadForPagination(fingerprint, token: token)
            var lastCheckpoint = saved?.pageCount ?? 0
            XCTAssertEqual(lastCheckpoint, startPage)
            do {
                _ = try await TextStreamingPaginator.paginate(
                    fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint,
                    fitter: OneUnitFitter(), chunkSize: 64, resumeFrom: saved, checkpoint: { prefix in
                        let interval = max(64, lastCheckpoint / 32)
                        guard lastCheckpoint == 0 || prefix.pageCount - lastCheckpoint >= interval else { return }
                        XCTAssertTrue(try cache.storeCheckpoint(prefix, token: token))
                        lastCheckpoint = prefix.pageCount
                    }, pace: { page in
                        if page == stopPage { throw Stop.interrupted }
                    }
                )
                XCTFail("Pagination did not stop at the requested page")
            } catch Stop.interrupted {}
        }

        try await paginate(until: 193, resumingAt: 0)
        let legacyToken = cache.publicationToken(documentID: fingerprint.documentID)
        defer { cache.revoke(legacyToken) }
        let legacy = try XCTUnwrap(cache.loadForPagination(fingerprint, token: legacyToken))
        try legacy.encoded().write(to: cache.fileURL(for: fingerprint), options: .atomic)
        try await paginate(until: 400, resumingAt: 193)
        let token = cache.publicationToken(documentID: fingerprint.documentID)
        defer { cache.revoke(token) }
        let resumed = try XCTUnwrap(cache.loadForPagination(fingerprint, token: token))
        XCTAssertEqual(resumed.pageCount, 385)
        XCTAssertEqual(resumed.pages.last?.endByteOffset, 385)
        XCTAssertLessThanOrEqual(cache.checkpointIOBytes, UInt64(64 * size))
    }

    func testPaginationRecoversOlderCheckpointWhenNewestRecordIsCorrupted() throws {
        let fingerprint = self.fingerprint(fileSize: 420)
        let cache = TextPaginationCache(directory: try directory())
        let token = cache.publicationToken(documentID: fingerprint.documentID)
        defer { cache.revoke(token) }
        var index = TextPaginationIndex(fingerprint: fingerprint, fileSize: 420, contentStartByteOffset: 0)
        for page in 1...385 {
            index.append(startByteOffset: UInt64(page - 1), endByteOffset: UInt64(page))
            if page == 321 || page == 385 {
                index.resumeUnits = page
                XCTAssertTrue(try cache.storeCheckpoint(index, token: token))
            }
        }

        let url = cache.fileURL(for: fingerprint)
        var damaged = try Data(contentsOf: url)
        let last = try XCTUnwrap(damaged.last)
        damaged[damaged.count - 1] = last ^ 1
        try damaged.write(to: url, options: .atomic)

        let recovered = try XCTUnwrap(cache.loadForPagination(fingerprint, token: token))
        XCTAssertEqual(recovered.pages, Array(index.pages.prefix(321)))
        XCTAssertEqual(recovered.resumeUnits, 321)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(try cache.storeCheckpoint(index, token: token))
        XCTAssertEqual(cache.loadForPagination(fingerprint, token: token), index)
    }

    func testBackwardLegacyReadsKeepEarlyCheckpointsAfterScanningToEOF() async throws {
        let url = try directory().appendingPathComponent("big5.txt")
        let block = UInt64(FileTextChunkLoader.defaultChunkSize)
        try Data(repeating: 0xA4, count: Int(267 * block)).write(to: url)
        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .big5)
        let tail = try await loader.chunk(endingAt: loader.fileSize)
        XCTAssertEqual(tail?.byteRange, (266 * block)..<(267 * block))

        let bytesBefore = await loader.bytesRead
        let nearStart = try await loader.chunk(endingAt: 9 * block)
        var chunk = try XCTUnwrap(nearStart)
        for end in (5...9).reversed() {
            let endByte = UInt64(end) * block
            XCTAssertEqual(chunk.byteRange, (endByte - block)..<endByte)
            if end > 5 {
                let previous = try await loader.chunk(before: chunk)
                chunk = try XCTUnwrap(previous)
            }
        }
        let bytesAfter = await loader.bytesRead
        XCTAssertLessThanOrEqual(bytesAfter - bytesBefore, 5 * 4 * block)
        await loader.close()
    }
}
