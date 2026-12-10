import Foundation
import XCTest
@testable import TextEngine

final class TextLargeFileTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testOrphanedPageStagingFilesAreCountedAndReclaimed() throws {
        let directory = try directory()
        let cache = TextPaginationCache(directory: directory, sizeLimit: 32)
        let orphan = directory.appendingPathComponent("045B0990-0140-44B3-8EDF-B21F8C4C04A2.tmp")
        let unrelated = directory.appendingPathComponent("unrelated.tmp")
        let partialIndex = Data(repeating: 0, count: 64)
        try partialIndex.write(to: orphan)
        try Data([0]).write(to: unrelated)

        XCTAssertEqual(cache.totalSize, partialIndex.count)
        cache.trim()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))

        try partialIndex.prefix(16).write(to: orphan)
        cache.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertEqual(cache.totalSize, 0)
    }

    private func singlePageIndex() -> TextPaginationIndex {
        let fingerprint = TextPaginationFingerprint(
            documentID: "book", fileSize: 1, contentIdentity: "test", encodingID: "utf8",
            lineBreakMode: "preserve",
            typesetting: TextPageTypesettingKey(
                cutter: "test", pageWidth: 1, pageHeight: 1, fontName: "", fontSize: 1,
                lineHeightMultiple: 1, kern: 0, paragraphSpacing: 0, firstLineIndent: 0,
                alignment: 0, hyphenationFactor: 0
            ),
            osVersionSalt: "test"
        )
        var page = TextPaginationIndex(fingerprint: fingerprint, fileSize: 1)
        page.append(startByteOffset: 0, endByteOffset: 1)
        page.markComplete()
        return page
    }

    func testActivePageStagingSurvivesCleanupAndRevocationPreventsRename() throws {
        let directory = try directory()
        let cache = TextPaginationCache(directory: directory)
        let cleaner = TextPaginationCache(directory: directory, sizeLimit: 0)
        let index = singlePageIndex()
        let token = cache.publicationToken(documentID: index.fingerprint.documentID)
        let published = try cache.store(index, token: token) { data, staged in
            try data.write(to: staged)
            XCTAssertEqual(cleaner.totalSize, 0)
            cleaner.trim()
            cleaner.removeAll()
            XCTAssertEqual(try Data(contentsOf: staged), data)
            cache.revoke(token)
        }
        XCTAssertFalse(published)
        XCTAssertNil(cache.load(index.fingerprint))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testPageTokenCanBeRevokedWhileCacheDoesDiskWork() throws {
        let touching = DispatchSemaphore(value: 0)
        let resumeStore = DispatchSemaphore(value: 0)
        let storeFinished = expectation(description: "cache store finished")
        let revoked = expectation(description: "token revoked without waiting for disk work")
        let cache = TextPaginationCache(directory: try directory()) {
            touching.signal()
            resumeStore.wait()
            return Date()
        }
        let index = singlePageIndex()
        let token = cache.publicationToken(documentID: index.fingerprint.documentID)
        DispatchQueue.global().async {
            defer { storeFinished.fulfill() }
            do { try cache.store(index) } catch { XCTFail("Cache store failed: \(error)") }
        }
        XCTAssertEqual(touching.wait(timeout: .now() + 5), .success)
        DispatchQueue.global().async {
            cache.revoke(token)
            revoked.fulfill()
        }
        wait(for: [revoked], timeout: 5)
        resumeStore.signal()
        wait(for: [storeFinished], timeout: 5)
        XCTAssertFalse(try cache.store(index, token: token))
    }

    func testDisplayStreamKeepsExactOffsetsForCachedAndUncachedChunks() async throws {
        let url = try directory().appendingPathComponent("mixed.txt")
        // A BOM, a two-unit emoji, a truncated UTF-8 prefix, and a real U+FFFD.
        let bytes: [UInt8] = [0xEF, 0xBB, 0xBF, 0x61, 0xF0, 0x9F, 0x98, 0x80, 0xE2, 0x82, 0x0D,
                              0x0A, 0xEF, 0xBF, 0xBD]
        try Data(bytes).write(to: url)
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 3, cache: TextChunkCache())
        for _ in 0..<2 {
            let stream = try await TextDisplayStream.open(loader: loader, reflow: .preserve)
            while !stream.isAtEnd { try await stream.refill() }
            XCTAssertEqual(String(decoding: stream.units, as: UTF16.self), "a😀�\r\n�")
            XCTAssertEqual(stream.offsets, [3, 4, 4, 8, 10, 11, 12])
        }
        await loader.close()
    }

    func testTinyChunkLookbehindKeepsLineAndByteOrderAcrossAReflowGrid() async throws {
        let url = try directory().appendingPathComponent("lines.txt")
        let grid = TextDisplayStream.segmentBytes
        let text = String(repeating: "x", count: Int(grid)) + "\r\nalpha\n" +
            String(repeating: "b", count: 4096) + "\nlast"
        try Data(text.utf8).write(to: url)
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 1)
        let target = grid + 8 + 4096
        let (stream, beginsParagraph) = try await TextDisplayStream.open(loader: loader, reflow: .removeBreaks, at: target)
        while !stream.isAtEnd { try await stream.refill() }
        XCTAssertFalse(beginsParagraph)
        XCTAssertEqual(String(decoding: stream.units, as: UTF16.self), " last")
        XCTAssertEqual(stream.offsets, Array(target..<(target + 5)))
        await loader.close()
    }

    func testShortLinesJoinAcrossTheReflowGridAndReopenAtTheSameBytes() async throws {
        let url = try directory().appendingPathComponent("wrapped.txt")
        let grid = TextDisplayStream.segmentBytes
        let first = "This sentence wraps in the middle of a"
        let second = "phrase across the segment."
        let prefix = String(repeating: "x", count: Int(grid) - first.utf8.count - 3) + "\n\n"
        let source = prefix + first + "\r\n" + second
        try Data(source.utf8).write(to: url)
        let loader = try FileTextChunkLoader(fileURL: url, chunkSize: 1024)
        for plan in [TextReflow.Plan.hardWrapped(width: 30), .removeBreaks, .preserve] {
            let whole = try await TextDisplayStream.open(loader: loader, reflow: plan)
            while !whole.isAtEnd { try await whole.refill() }
            let expected = plan == .preserve ? source : prefix + first + " " + second
            XCTAssertEqual(String(decoding: whole.units, as: UTF16.self), expected)
            XCTAssertEqual(whole.offsets, whole.offsets.sorted())
            let seam = try XCTUnwrap(whole.offsets.firstIndex(of: grid))
            XCTAssertEqual(whole.units[seam], plan == .preserve ? 0x0A : 0x20)
            for target in (grid - 2)...(grid + 2) {
                let index = try XCTUnwrap(whole.offsets.firstIndex { $0 >= target })
                let (reopened, begins) = try await TextDisplayStream.open(loader: loader, reflow: plan, at: target)
                while !reopened.isAtEnd { try await reopened.refill() }
                XCTAssertEqual(reopened.units, Array(whole.units[index...]), "\(plan) at \(target)")
                XCTAssertEqual(reopened.offsets, Array(whole.offsets[index...]), "\(plan) at \(target)")
                XCTAssertEqual(begins, TextStreamingPaginator.beginsParagraph(after: index, in: whole.units))
            }
        }
        await loader.close()
    }
}
