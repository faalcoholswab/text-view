import Foundation
import XCTest
@testable import TextEngine

final class TextPaginationIndexTests: XCTestCase {
    private func fingerprint(
        documentID: String = "8F7B6C1E-0000-4000-8000-000000000001", fileSize: UInt64 = 1000,
        osVersionSalt: String = "Version 17.5 (Build 21F79)"
    ) -> TextPaginationFingerprint {
        TextPaginationFingerprint(
            documentID: documentID, fileSize: fileSize, contentIdentity: "sha256:ab12", encodingID: "cp949",
            lineBreakMode: "preserve",
            typesetting: TextPageTypesettingKey(
                cutter: "textkit1", pageWidth: 335.5, pageHeight: 612.25, fontName: "AppleSDGothicNeo-Regular",
                fontSize: 18, lineHeightMultiple: 1.5, kern: 0, paragraphSpacing: 8, firstLineIndent: 18,
                alignment: 3, hyphenationFactor: 0
            ),
            osVersionSalt: osVersionSalt
        )
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tpx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func index(_ fingerprint: TextPaginationFingerprint, pageSize: UInt64) -> TextPaginationIndex {
        var index = TextPaginationIndex(fingerprint: fingerprint, fileSize: fingerprint.fileSize)
        var start: UInt64 = 0
        while start < fingerprint.fileSize {
            let end = min(start + pageSize, fingerprint.fileSize)
            index.append(startByteOffset: start, endByteOffset: end)
            start = end
        }
        index.markComplete()
        return index
    }

    func testSHA256MatchesPublishedVectors() {
        XCTAssertEqual(TextSHA256.hexDigest(of: Array("".utf8)),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(TextSHA256.hexDigest(of: Array("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(TextSHA256.hexDigest(of: Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        var million = TextSHA256()
        let block = Data(repeating: UInt8(ascii: "a"), count: 1000)
        for _ in 0..<1000 { million.update(block) }
        XCTAssertEqual(million.hexDigest(), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testSHA256StreamingSplitsMatchOneShot() {
        let bytes = (0..<777).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let oneShot = TextSHA256.hexDigest(of: bytes)
        for split in [1, 55, 63, 64, 65, 300] {
            var hash = TextSHA256()
            hash.update(Data(bytes[..<split]))
            hash.update(bytes[split...])
            XCTAssertEqual(hash.hexDigest(), oneShot, "split \(split)")
        }
    }

    func testFingerprintKeyIsDeterministicAndDetectsEveryLayoutInput() {
        let base = fingerprint()
        XCTAssertEqual(base.cacheKey, fingerprint().cacheKey)
        XCTAssertEqual(base.cacheKey.count, 64)
        XCTAssertEqual(base.cacheKey, TextSHA256.hexDigest(of: base.canonicalDescription.utf8))
        var changes: [(String, TextPaginationFingerprint)] = []
        func change(_ name: String, _ edit: (inout TextPaginationFingerprint) -> Void) {
            var copy = base
            edit(&copy)
            changes.append((name, copy))
        }
        change("os") { $0.osVersionSalt = "Version 17.6 (Build 21G80)" }
        change("size") { $0.fileSize += 1 }
        change("content") { $0.contentIdentity = "sha256:ab13" }
        change("encoding") { $0.encodingID = "utf8" }
        change("breaks") { $0.lineBreakMode = "removeBreaks" }
        change("doc") { $0.documentID = "other" }
        change("cutter") { $0.typesetting.cutter = "coretext-vertical" }
        // Page geometry is keyed to the bit: a fraction of a point is another page area.
        change("width") { $0.typesetting.pageWidth = 335.5.nextUp }
        change("height") { $0.typesetting.pageHeight -= 0.25 }
        change("font") { $0.typesetting.fontName = "NanumMyeongjo" }
        change("pt") { $0.typesetting.fontSize = 18.000001 }
        change("lh") { $0.typesetting.lineHeightMultiple = 1.6 }
        change("kern") { $0.typesetting.kern = 0.18 }
        change("ps") { $0.typesetting.paragraphSpacing = 9 }
        change("indent") { $0.typesetting.firstLineIndent = 0 }
        change("align") { $0.typesetting.alignment = 0 }
        change("hyph") { $0.typesetting.hyphenationFactor = 1 }
        change("ws") { $0.typesetting.wordSpacing = 1.8 }
        var keys = Set([base.cacheKey])
        for (name, changed) in changes {
            XCTAssertNotEqual(changed.cacheKey, base.cacheKey, name)
            keys.insert(changed.cacheKey)
        }
        XCTAssertEqual(keys.count, changes.count + 1)
        // Field boundaries are length-prefixed: moving text between fields changes the key.
        var shifted = base
        shifted.typesetting.cutter = "a;"
        var other = base
        other.typesetting.cutter = "a"
        other.typesetting.fontName = ";" + base.typesetting.fontName
        XCTAssertNotEqual(shifted.cacheKey, other.cacheKey)
    }

    func testCheckpointBinarySearch() {
        var index = TextPaginationIndex(fingerprint: fingerprint(fileSize: 100), fileSize: 100)
        index.append(startByteOffset: 3, endByteOffset: 10)
        index.append(startByteOffset: 10, endByteOffset: 25)
        index.append(startByteOffset: 25, endByteOffset: 26)
        index.append(startByteOffset: 30, endByteOffset: 40) // not contiguous: ignored
        index.append(startByteOffset: 26, endByteOffset: 100)
        XCTAssertEqual(index.pageCount, 4)
        index.markComplete()
        XCTAssertTrue(index.isComplete)
        let expectations: [(UInt64, Int)] = [(0, 0), (2, 0), (3, 0), (9, 0), (10, 1), (24, 1), (25, 2), (26, 3), (99, 3), (100, 3), (5000, 3)]
        for (offset, page) in expectations {
            XCTAssertEqual(index.pageIndex(forByteOffset: offset), page, "offset \(offset)")
        }
        XCTAssertEqual(index.page(forByteOffset: 12), TextPageCheckpoint(pageIndex: 1, startByteOffset: 10, endByteOffset: 25))
        XCTAssertNil(TextPaginationIndex(fingerprint: fingerprint(), fileSize: 1000).pageIndex(forByteOffset: 4))

        let big = self.index(fingerprint(fileSize: 1_000_000), pageSize: 997)
        for offset in stride(from: UInt64(0), to: 1_000_000, by: 4_999) {
            XCTAssertEqual(big.pageIndex(forByteOffset: offset), Int(offset / 997))
        }
    }

    func testIncompleteIndexCannotBeMarkedCompleteEarly() {
        var index = TextPaginationIndex(fingerprint: fingerprint(fileSize: 50), fileSize: 50)
        index.append(startByteOffset: 0, endByteOffset: 20)
        index.markComplete()
        XCTAssertFalse(index.isComplete)
    }

    func testEncodingRoundTripsAndRejectsDamageOrMismatch() throws {
        let original = index(fingerprint(), pageSize: 33)
        let data = original.encoded()
        XCTAssertEqual(TextPaginationIndex(decoding: data, expecting: fingerprint()), original)
        XCTAssertNil(TextPaginationIndex(decoding: data, expecting: fingerprint(osVersionSalt: "Version 18.0")))
        XCTAssertNil(TextPaginationIndex(decoding: data.prefix(data.count - 1), expecting: fingerprint()))
        XCTAssertNil(TextPaginationIndex(decoding: Data(), expecting: fingerprint()))
        XCTAssertNil(TextPaginationIndex(decoding: Data("garbage that is long enough to pass the size check......".utf8), expecting: fingerprint()))
        for position in [0, 5, data.count / 2, data.count - 1] {
            var damaged = data
            damaged[position] ^= 0x40
            XCTAssertNil(TextPaginationIndex(decoding: damaged, expecting: fingerprint()), "byte \(position)")
        }
    }

    func testCacheStoresLoadsAndRecoversFromCorruptFiles() throws {
        let cache = TextPaginationCache(directory: try temporaryDirectory())
        let print = fingerprint()
        XCTAssertNil(cache.load(print))
        let stored = index(print, pageSize: 50)
        try cache.store(stored)
        XCTAssertEqual(cache.load(print), stored)
        XCTAssertNil(cache.load(fingerprint(osVersionSalt: "other OS")))

        let url = cache.fileURL(for: print)
        var bytes = try Data(contentsOf: url)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: url)
        XCTAssertNil(cache.load(print))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "a damaged index is removed")
        try Data("not an index".utf8).write(to: url)
        XCTAssertNil(cache.load(print))
        try cache.store(stored)
        XCTAssertEqual(cache.load(print), stored)
    }

    func testCachedChapterDetectionIsOnlyReusedForTheSameInputs() throws {
        let directory = try temporaryDirectory()
        let cache = TextPaginationCache(directory: directory)
        func key(
            documentID: String = "book", content: String = "original", encoding: TextEncodingKind = .utf8,
            rules: String = "Part", os: String = "OS 1"
        ) -> TextChapterCacheKey {
            TextChapterCacheKey(
                documentID: documentID, contentIdentity: content, encoding: encoding, keywords: rules, osVersionSalt: os
            )
        }
        let result = TextChapterDetection(
            chapters: [TextChapter(title: "Part 1", byteOffset: 3, depth: 0)], slowRules: ["re:example"]
        )
        XCTAssertTrue(try cache.storeChapters(result, for: key(), token: cache.publicationToken(documentID: "book")))

        let reopened = TextPaginationCache(directory: directory)
        let token = reopened.publicationToken(documentID: "book")
        defer { reopened.revoke(token) }
        XCTAssertEqual(reopened.loadChapters(key(), token: token), result)
        XCTAssertNil(reopened.loadChapters(key(content: "edited"), token: token))
        XCTAssertNil(reopened.loadChapters(key(encoding: .cp949), token: token))
        XCTAssertNil(reopened.loadChapters(key(rules: "Section"), token: token))
        XCTAssertNil(reopened.loadChapters(key(os: "OS 2"), token: token))
        let other = reopened.publicationToken(documentID: "other")
        defer { reopened.revoke(other) }
        XCTAssertNil(reopened.loadChapters(key(documentID: "other"), token: other))
        try reopened.purge(documentID: "book")
        let afterPurge = reopened.publicationToken(documentID: "book")
        defer { reopened.revoke(afterPurge) }
        XCTAssertNil(reopened.loadChapters(key(), token: afterPurge))
        XCTAssertFalse(try reopened.storeChapters(result, for: key(), token: token))
    }

    func testCacheEvictsLeastRecentlyUsedAboveSizeLimit() throws {
        final class Clock: @unchecked Sendable {
            var time = Date(timeIntervalSince1970: 1_700_000_000)
            func tick() -> Date { time += 10; return time }
        }
        let clock = Clock()
        let a = index(fingerprint(documentID: "A"), pageSize: 10)
        let b = index(fingerprint(documentID: "B"), pageSize: 10)
        let c = index(fingerprint(documentID: "C"), pageSize: 10)
        let entrySize = a.encoded().count
        let cache = TextPaginationCache(directory: try temporaryDirectory(), sizeLimit: entrySize * 2 + entrySize / 2) { clock.tick() }
        try cache.store(a)
        try cache.store(b)
        XCTAssertNotNil(cache.load(a.fingerprint)) // A is now more recent than B.
        try cache.store(c)
        XCTAssertLessThanOrEqual(cache.totalSize, cache.sizeLimit)
        XCTAssertNotNil(cache.load(a.fingerprint))
        XCTAssertNil(cache.load(b.fingerprint))
        XCTAssertNotNil(cache.load(c.fingerprint))

        cache.removeAll(documentID: "A")
        XCTAssertNil(cache.load(a.fingerprint))
        XCTAssertNotNil(cache.load(c.fingerprint))
    }

    func testAnIndexComputedBeforeAPurgeIsNeverPublished() throws {
        let cache = TextPaginationCache(directory: try temporaryDirectory())
        let a = index(fingerprint(documentID: "A"), pageSize: 10)
        let b = index(fingerprint(documentID: "B"), pageSize: 10)
        let tokenA = cache.publicationToken(documentID: "A")
        let tokenB = cache.publicationToken(documentID: "B")
        cache.removeAll(documentID: "A")
        XCTAssertFalse(try cache.store(a, token: tokenA))
        XCTAssertNil(cache.load(a.fingerprint))
        XCTAssertTrue(try cache.store(b, token: tokenB), "another document's purge does not matter")
        XCTAssertFalse(try cache.store(b, token: tokenA), "a token belongs to one document")
        XCTAssertTrue(try cache.store(a, token: cache.publicationToken(documentID: "A")))
        let stale = cache.publicationToken(documentID: "B")
        cache.removeAll()
        XCTAssertFalse(try cache.store(b, token: stale))
        XCTAssertEqual(cache.totalSize, 0)
    }

    func testThrowingPurgesRejectUnsafePathsInsteadOfReportingAnEmptyCache() throws {
        let files = FileManager.default
        let parent = try temporaryDirectory()
        let actual = parent.appendingPathComponent("actual")
        let cachePath = parent.appendingPathComponent("cache")
        try files.createDirectory(at: actual, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: cachePath, withDestinationURL: actual)
        let cache = TextPaginationCache(directory: cachePath)
        let actualCache = TextPaginationCache(directory: actual)
        let pageIndex = index(fingerprint(), pageSize: 10)
        try actualCache.store(pageIndex)

        XCTAssertThrowsError(try cache.purge(documentID: pageIndex.fingerprint.documentID))
        XCTAssertThrowsError(try cache.purge())
        XCTAssertEqual(actualCache.load(pageIndex.fingerprint), pageIndex, "a purge never follows the cache symlink")

        let blockedIndex = index(fingerprint(documentID: "blocked"), pageSize: 10)
        try files.createDirectory(at: actualCache.fileURL(for: blockedIndex.fingerprint), withIntermediateDirectories: false)
        XCTAssertThrowsError(try actualCache.purge(documentID: "blocked"))
        XCTAssertThrowsError(try actualCache.purge(), "a failed unlink must also fail the global purge")
        XCTAssertNoThrow(try TextPaginationCache(directory: parent.appendingPathComponent("absent")).purge())
    }

    func testVaultEntryBlocksOldReaderLeasesThroughCommitAndAfterExit() throws {
        let directory = try temporaryDirectory()
        let cache = TextPaginationCache(directory: directory)
        let purger = TextPaginationCache(directory: directory)
        let a = index(fingerprint(documentID: "A"), pageSize: 10)
        let oldReader = try XCTUnwrap(cache.readerLease(documentID: "A"))
        let outstandingJob = try XCTUnwrap(cache.publicationToken(for: oldReader))
        try cache.store(a)

        let transition = purger.beginVaultTransition(documentIDs: ["A", "not-moved"])
        try purger.purge(documentID: "A")
        XCTAssertNil(cache.load(a.fingerprint))
        XCTAssertFalse(try cache.store(a, token: outstandingJob))
        XCTAssertNil(cache.publicationToken(for: oldReader))
        XCTAssertNil(cache.readerLease(documentID: "A"))

        purger.endVaultTransition(transition, movedDocumentIDs: ["A"])
        XCTAssertNotNil(cache.readerLease(documentID: "not-moved"), "uncommitted IDs are not left fenced")
        XCTAssertNil(cache.readerLease(documentID: "A"))
        XCTAssertNil(cache.publicationToken(for: oldReader), "a late conversion cannot acquire a new job token")
        XCTAssertFalse(try cache.store(a, token: cache.publicationToken(documentID: "A")))

        purger.leaveVault(documentIDs: ["A"])
        XCTAssertNil(cache.publicationToken(for: oldReader), "leaving the vault does not resurrect old readers")
        let newReader = try XCTUnwrap(cache.readerLease(documentID: "A"))
        let newJob = try XCTUnwrap(cache.publicationToken(for: newReader))
        XCTAssertTrue(try cache.store(a, token: newJob))
        XCTAssertEqual(cache.load(a.fingerprint), a)
    }

    func testARevokedTokenNeverPublishesAndATokenPublishesOnce() throws {
        let cache = TextPaginationCache(directory: try temporaryDirectory())
        let a = index(fingerprint(documentID: "A"), pageSize: 10)
        // A job cancelled after its last cancellation check: the revocation wins.
        let cancelled = cache.publicationToken(documentID: "A")
        cache.revoke(cancelled)
        cache.revoke(cancelled)
        XCTAssertFalse(try cache.store(a, token: cancelled))
        XCTAssertNil(cache.load(a.fingerprint))
        let token = cache.publicationToken(documentID: "A")
        XCTAssertTrue(try cache.store(a, token: token))
        cache.removeAll(documentID: "A")
        XCTAssertFalse(try cache.store(a, token: token), "a used token does not publish again")
        cache.revoke(token)
    }
}

final class TextStreamingPaginatorTests: XCTestCase {
    private struct FixedFitter: TextPageFitting {
        let units: Int
        let seen: Box

        final class Box: @unchecked Sendable {
            var texts: [(String, Bool)] = []
        }

        func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
            seen.texts.append((text, beginsParagraph))
            return min(units, text.utf16.count)
        }
    }

    private func file(_ bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tsp-\(UUID().uuidString).txt")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fingerprint(_ size: UInt64) -> TextPaginationFingerprint {
        TextPaginationFingerprint(
            documentID: "doc", fileSize: size, contentIdentity: "x", encodingID: "utf8", lineBreakMode: "preserve",
            typesetting: TextPageTypesettingKey(
                cutter: "fixed", pageWidth: 1, pageHeight: 1, fontName: "", fontSize: 17, lineHeightMultiple: 1,
                kern: 0, paragraphSpacing: 0, firstLineIndent: 0, alignment: 0, hyphenationFactor: 0
            ),
            osVersionSalt: "test"
        )
    }

    /// Greedy cuts of `units` UTF-16 units over the whole decoded text, never inside a surrogate pair.
    private func expectedStarts(_ text: String, prefix: UInt64, units: Int) -> [UInt64] {
        var offsets: [UInt64] = []
        var byte = prefix
        for scalar in text.unicodeScalars {
            offsets.append(byte)
            if scalar.value > 0xFFFF { offsets.append(byte) }
            byte += UInt64(UTF8.width(scalar))
        }
        var starts: [UInt64] = [0]
        var cursor = 0
        while true {
            var next = cursor + units
            guard next < offsets.count else { break }
            while next < offsets.count, offsets[next] == offsets[next - 1] { next += 1 }
            guard next < offsets.count else { break }
            starts.append(offsets[next])
            cursor = next
        }
        return starts
    }

    func testPagesCoverTheWholeFileContiguouslyAcrossTinyChunks() async throws {
        let line = "한국어 문장과 English words, 絵文字😀も混ぜた行です。\n"
        let text = String(repeating: line, count: 40) + "마지막 줄"
        let bytes = [0xEF, 0xBB, 0xBF] + Array(text.utf8)
        let url = try file(bytes)
        for chunkSize in [5, 17, 4096] {
            let fitter = FixedFitter(units: 23, seen: .init())
            let index = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint(UInt64(bytes.count)),
                fitter: fitter, chunkSize: chunkSize
            )
            XCTAssertTrue(index.isComplete, "chunk \(chunkSize)")
            XCTAssertEqual(index.pages.first?.startByteOffset, 3)
            XCTAssertEqual(index.pages.last?.endByteOffset, UInt64(bytes.count))
            for (page, nextPage) in zip(index.pages, index.pages.dropFirst()) {
                XCTAssertEqual(page.endByteOffset, nextPage.startByteOffset)
                XCTAssertLessThan(page.startByteOffset, page.endByteOffset)
            }
            var expected = expectedStarts(text, prefix: 3, units: 23)
            expected[0] = 3
            XCTAssertEqual(index.pages.map(\.startByteOffset), expected, "chunk \(chunkSize)")
            // Page text never starts with a lone low surrogate.
            for (seen, _) in fitter.seen.texts {
                XCTAssertFalse(seen.unicodeScalars.contains("\u{FFFD}"))
            }
        }
    }

    func testRemovedBreaksJoinLinesAndContinuationPagesAreMarked() async throws {
        let paragraph = (0..<12).map { "이것은 꽤 긴 줄이 이어지는 문단의 \($0)번째 줄이고 계속" }.joined(separator: "\n")
        let text = paragraph + "\n\n" + paragraph + "\n"
        let bytes = Array(text.utf8)
        let url = try file(bytes)
        let fitter = FixedFitter(units: 40, seen: .init())
        let index = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .removeBreaks, fingerprint: fingerprint(UInt64(bytes.count)),
            fitter: fitter, chunkSize: 64
        )
        XCTAssertTrue(index.isComplete)
        XCTAssertEqual(index.pages.last?.endByteOffset, UInt64(bytes.count))
        let shown = fitter.seen.texts.map(\.0)
        XCTAssertTrue(shown.allSatisfy { !$0.contains("계속\n이것은") }, "single breaks are joined")
        XCTAssertTrue(shown.contains { $0.contains("계속 이것은") })
        XCTAssertTrue(fitter.seen.texts.first?.1 == true)
        XCTAssertTrue(fitter.seen.texts.contains { !$0.1 }, "pages inside a paragraph begin no paragraph")
    }

    func testInMemoryWindowPagesMatchTheFileIndex() async throws {
        let text = String(repeating: "縦書きの文章です。改行もあります😀。\n二行目は少し長めの行になっています。\n", count: 20)
        let bytes = Array(text.utf8)
        let url = try file(bytes)
        let index = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint(UInt64(bytes.count)),
            fitter: FixedFitter(units: 31, seen: .init())
        )
        let units = Array(text.utf16)
        var starts: [Int] = []
        var position = 0
        while position < units.count {
            starts.append(position)
            position += try TextStreamingPaginator.pageLength(
                in: units, from: position, beginsParagraph: TextStreamingPaginator.beginsParagraph(after: position, in: units),
                estimate: 8, fitter: FixedFitter(units: 31, seen: .init())
            )
        }
        let byteStarts = starts.map { UInt64(String(decoding: units[..<$0], as: UTF16.self).utf8.count) }
        XCTAssertEqual(byteStarts, index.pages.map(\.startByteOffset))
    }

    /// Mixed text that crosses several 64 KB segments: hard-wrapped paragraphs, blank lines, CRLF,
    /// a long run with no line break, and surrogate pairs.
    private func segmentedSample() -> String {
        var text = ""
        var paragraph = 0
        while text.utf8.count < 300_000 {
            paragraph += 1
            for line in 0..<(3 + paragraph % 5) {
                text += "문단 \(paragraph)의 \(line)번째 줄은 줄바꿈으로 끊긴 문단의 일부이고 이어집니다😀"
                text += paragraph % 7 == 0 ? "\r\n" : "\n"
            }
            text += paragraph % 3 == 0 ? "\n" : "   \n"
            if paragraph == 40 { text += String(repeating: "끊김없는긴줄", count: 14_000) + "\n" }
        }
        return text
    }

    func testPersistedCheckpointResumesWithoutRecuttingAndMatchesAFreshIndex() async throws {
        let bytes = [0xEF, 0xBB, 0xBF] + Array(segmentedSample().utf8)
        let url = try file(bytes)
        var fingerprint = fingerprint(UInt64(bytes.count))
        fingerprint.lineBreakMode = "removeBreaks"
        let directory = url.appendingPathExtension("cache")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let cache = TextPaginationCache(directory: directory)
        let firstToken = cache.publicationToken(documentID: fingerprint.documentID)
        let firstFitter = FixedFitter(units: 257, seen: .init())
        let stoppedPage = 120
        do {
            _ = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: .removeBreaks, fingerprint: fingerprint,
                fitter: firstFitter, chunkSize: 4096, checkpoint: { prefix in
                    if prefix.pageCount == stoppedPage {
                        XCTAssertTrue(try cache.storeCheckpoint(prefix, token: firstToken))
                        throw CancellationError()
                    }
                }
            )
            XCTFail("Expected cancellation at the saved page")
        } catch is CancellationError {}
        cache.revoke(firstToken)
        XCTAssertNil(cache.load(fingerprint), "The exact-index cache must not publish partial results")

        let reopened = TextPaginationCache(directory: directory)
        let token = reopened.publicationToken(documentID: fingerprint.documentID)
        let checkpoint = try XCTUnwrap(reopened.loadForPagination(fingerprint, token: token))
        XCTAssertEqual(checkpoint.pageCount, stoppedPage)
        XCTAssertFalse(checkpoint.isComplete)
        var edited = fingerprint
        edited.contentIdentity = "edited"
        XCTAssertNil(reopened.loadForPagination(edited, token: token))

        let resumedFitter = FixedFitter(units: 257, seen: .init())
        let resumed = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .removeBreaks, fingerprint: fingerprint,
            fitter: resumedFitter, chunkSize: 4096, resumeFrom: checkpoint
        )
        let freshFitter = FixedFitter(units: 257, seen: .init())
        let fresh = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .removeBreaks, fingerprint: fingerprint,
            fitter: freshFitter, chunkSize: 4096
        )
        XCTAssertTrue(resumed.isComplete)
        XCTAssertEqual(resumed, fresh)
        let expectedMeasurements = freshFitter.seen.texts.dropFirst(firstFitter.seen.texts.count)
        XCTAssertEqual(resumedFitter.seen.texts.map(\.0), expectedMeasurements.map(\.0))
        XCTAssertEqual(resumedFitter.seen.texts.map(\.1), expectedMeasurements.map(\.1))
        XCTAssertTrue(try reopened.store(resumed, token: token))
        let lateToken = reopened.publicationToken(documentID: fingerprint.documentID)
        defer { reopened.revoke(lateToken) }
        XCTAssertFalse(try reopened.storeCheckpoint(checkpoint, token: lateToken))
        XCTAssertEqual(reopened.load(fingerprint), fresh)
    }

    func testDisplayStreamOpenedAtAnyPositionMatchesTheWholeStream() async throws {
        let text = segmentedSample()
        let url = try file(Array(text.utf8))
        for plan in [TextReflow.Plan.removeBreaks, .hardWrapped(width: 20), .preserve] {
            for chunkSize in [4096, 777] {
                let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: chunkSize)
                let whole = try await TextDisplayStream.open(loader: loader, reflow: plan)
                while !whole.isAtEnd { try await whole.refill() }
                XCTAssertEqual(whole.offsets, whole.offsets.sorted(), "\(plan)")
                if plan != .preserve { XCTAssertLessThan(whole.units.count, text.utf16.count, "\(plan) joins lines") }
                let units = whole.units
                let offsets = whole.offsets
                // Unit starts that a page may begin at: a later source byte than the unit before.
                var samples = stride(from: 1, to: units.count, by: units.count / 23).map { $0 }
                samples += [units.count - 1]
                for sample in samples {
                    var index = sample
                    while index < units.count, offsets[index] <= offsets[index - 1] { index += 1 }
                    guard index < units.count else { continue }
                    let (window, begins) = try await TextDisplayStream.open(loader: loader, reflow: plan, at: offsets[index])
                    while window.units.count < 6000, !window.isAtEnd { try await window.refill() }
                    let count = min(window.units.count, units.count - index)
                    XCTAssertGreaterThan(count, 0)
                    XCTAssertEqual(Array(window.units.prefix(count)), Array(units[index..<(index + count)]), "\(plan) at \(index)")
                    XCTAssertEqual(Array(window.offsets.prefix(count)), Array(offsets[index..<(index + count)]), "\(plan) at \(index)")
                    XCTAssertEqual(begins, TextStreamingPaginator.beginsParagraph(after: index, in: units), "\(plan) at \(index)")
                }
                await loader.close()
            }
        }
    }

    func testLookaheadRechecksChunkFinalCRAndFindsAnEarlierBreakOnTheNextPage() async throws {
        let firstLine = String(repeating: "a", count: 1600) + "\n"
        let firstChunk = firstLine + String(repeating: "b", count: 2494) + "\r"
        for continuation in ["", "\n"] {
            let bytes = Array((firstChunk + continuation + "tail").utf8)
            let url = try file(bytes)
            let fitter = FixedFitter(units: 256, seen: .init())
            _ = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint(UInt64(bytes.count)),
                fitter: fitter, chunkSize: firstChunk.utf8.count
            )
            let offers = fitter.seen.texts.prefix(2).map(\.0)
            XCTAssertEqual(offers, [firstChunk + continuation, String(firstLine.dropFirst(256))])
        }
    }

    func testDistantBreakDoesNotMoveThePageCutIntoASurrogatePair() throws {
        let prefix = String(repeating: "x", count: TextStreamingPaginator.maximumSpanUnits - 1)
        let units = Array((prefix + "😀\u{2029}tail").utf16)
        let length = try TextStreamingPaginator.pageLength(
            in: units, from: 0, beginsParagraph: true, fitter: FixedFitter(units: .max, seen: .init())
        )
        XCTAssertEqual(length, prefix.utf16.count)
        XCTAssertEqual(TextStreamingPaginator.paragraphEnd(in: units, atOrAfter: 0), prefix.utf16.count + 3)
    }

    func testTextWithoutLineBreaksIsMeasuredInBoundedSpans() async throws {
        let text = String(repeating: "줄바꿈이전혀없는아주긴글😀", count: 12_000)
        let bytes = Array(text.utf8)
        let url = try file(bytes)
        final class Widest: TextPageFitting, @unchecked Sendable {
            var longest = 0
            func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
                longest = max(longest, text.utf16.count)
                return text.utf16.count
            }
        }
        let fitter = Widest()
        var paces = 0
        let index = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .removeBreaks, fingerprint: fingerprint(UInt64(bytes.count)),
            fitter: fitter, chunkSize: 4096, pace: { _ in paces += 1 }
        )
        XCTAssertTrue(index.isComplete)
        XCTAssertLessThanOrEqual(fitter.longest, TextStreamingPaginator.maximumSpanUnits)
        // A page that fills its span ends at the span limit; the next continues the paragraph.
        let units = Array(text.utf16)
        XCTAssertEqual(index.pageCount, (units.count + TextStreamingPaginator.maximumSpanUnits - 1) / TextStreamingPaginator.maximumSpanUnits)
        XCTAssertEqual(index.pages[1].startByteOffset,
                       UInt64(String(decoding: units[..<TextStreamingPaginator.maximumSpanUnits], as: UTF16.self).utf8.count))
        // Throttling and cancellation run while the long run is read, not only after pages.
        XCTAssertGreaterThan(paces, index.pageCount * 2)
        var calls = 0
        do {
            _ = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: .removeBreaks, fingerprint: fingerprint(UInt64(bytes.count)),
                fitter: fitter, chunkSize: 4096, pace: { pages in
                    calls += 1
                    if calls == 3 { XCTAssertEqual(pages, 0); throw CancellationError() }
                }
            )
            XCTFail("expected cancellation")
        } catch is CancellationError {}
    }

    /// Greedy line layout like a text system's: lines of at most `width` units broken after the
    /// last space, a line break ends a paragraph, a page holds `lines` lines.
    private struct LineLayoutFitter: TextPageFitting {
        let width: Int
        let lines: Int

        func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
            let units = Array(text.utf16)
            var position = 0
            for _ in 0..<lines {
                guard position < units.count else { break }
                var end = min(position + width, units.count)
                if let newline = units[position..<end].firstIndex(of: 0x0A) {
                    end = newline + 1
                } else if end < units.count, let space = units[position..<end].lastIndex(of: 0x20), space > position {
                    end = space + 1
                }
                position = end
            }
            return position
        }
    }

    func testAPageLaidOutFromItsWindowShowsExactlyItsIndexedRange() async throws {
        let text = segmentedSample()
        let bytes = Array(text.utf8)
        let url = try file(bytes)
        let fitter = LineLayoutFitter(width: 37, lines: 11)
        for plan in [TextReflow.Plan.removeBreaks, .preserve] {
            let index = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: plan, fingerprint: fingerprint(UInt64(bytes.count)),
                fitter: fitter, chunkSize: 2048
            )
            XCTAssertTrue(index.isComplete)
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 4096)
            for page in stride(from: 0, to: index.pageCount, by: max(1, index.pageCount / 40)).map({ index.pages[$0] }) {
                let (window, _) = try await TextDisplayStream.open(loader: loader, reflow: plan, at: page.startByteOffset)
                while !window.isAtEnd, window.units.count < TextStreamingPaginator.maximumSpanUnits + 2 {
                    try await window.refill()
                }
                XCTAssertEqual(window.offsets.first, page.startByteOffset)
                let pageEnd = window.offsets.firstIndex { $0 >= page.endByteOffset } ?? window.units.count
                let layoutEnd = TextStreamingPaginator.layoutEnd(in: window.units, pageStart: 0, pageEnd: pageEnd)
                let shown = String(decoding: window.units[..<layoutEnd], as: UTF16.self)
                XCTAssertEqual(try fitter.pageLength(of: shown, beginsParagraph: true), pageEnd, "\(plan) page \(page.pageIndex)")
            }
            await loader.close()
        }
    }

    /// One line per page of at most `width` units, `indent` fewer on a paragraph's first line; any
    /// line break ends the line, but only LF and U+2029 start a new paragraph (U+2028 does not).
    private struct IndentedLineFitter: TextPageFitting {
        let width: Int
        let indent: Int

        func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
            let units = Array(text.utf16)
            let end = min(units.count, beginsParagraph ? width - indent : width)
            if let lineBreak = units[..<end].firstIndex(where: { [0x0A, 0x0D, 0x2028, 0x2029].contains($0) }) {
                return lineBreak + 1
            }
            return end
        }
    }

    func testAPageAfterALineSeparatorAtASegmentAnchorReopensInsideItsParagraph() async throws {
        // A line separator ends the line that crosses the first segment boundary, so the line after
        // it is the next segment's anchor; it continues the paragraph and has no first-line indent.
        var text = ""
        while text.utf8.count < Int(TextDisplayStream.segmentBytes) - 40 {
            text += String(repeating: "가", count: 20) + "\n"
        }
        text += String(repeating: "a", count: 60) + "\u{2028}"
        let anchorByte = UInt64(text.utf8.count)
        XCTAssertGreaterThan(anchorByte, TextDisplayStream.segmentBytes)
        text += String(repeating: "b", count: 100) + "\u{2028}" + String(repeating: "c", count: 70) + "\n"
        text += String(repeating: "다", count: 30) + "\n"
        let bytes = Array(text.utf8)
        let url = try file(bytes)
        let fitter = IndentedLineFitter(width: 40, indent: 4)
        for plan in [TextReflow.Plan.removeBreaks, .hardWrapped(width: 20), .preserve] {
            let index = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: plan, fingerprint: fingerprint(UInt64(bytes.count)),
                fitter: fitter, chunkSize: 1024
            )
            XCTAssertTrue(index.isComplete)
            let anchorPage = try XCTUnwrap(index.pages.first { $0.startByteOffset == anchorByte }, "\(plan)")
            // Unindented, the anchor's first line holds the full width.
            XCTAssertEqual(anchorPage.endByteOffset - anchorPage.startByteOffset, 40, "\(plan)")
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 1024)
            for page in index.pages where page.startByteOffset + 400 >= anchorByte {
                let (window, begins) = try await TextDisplayStream.open(loader: loader, reflow: plan, at: page.startByteOffset)
                while !window.isAtEnd { try await window.refill() }
                XCTAssertEqual(window.offsets.first, page.startByteOffset)
                if page.startByteOffset == anchorByte { XCTAssertFalse(begins, "\(plan)") }
                let pageEnd = window.offsets.firstIndex { $0 >= page.endByteOffset } ?? window.units.count
                let layoutEnd = TextStreamingPaginator.layoutEnd(in: window.units, pageStart: 0, pageEnd: pageEnd)
                let shown = String(decoding: window.units[..<layoutEnd], as: UTF16.self)
                XCTAssertEqual(try fitter.pageLength(of: shown, beginsParagraph: begins), pageEnd, "\(plan) page \(page.pageIndex)")
            }
            await loader.close()
        }
    }

    func testLayoutEndCoversThePageThroughItsParagraph() {
        let units = Array("가나다라\n마바사아자\n차카".utf16)
        XCTAssertEqual(TextStreamingPaginator.layoutEnd(in: units, pageStart: 0, pageEnd: 2), 5)
        XCTAssertEqual(TextStreamingPaginator.layoutEnd(in: units, pageStart: 0, pageEnd: 5), 5, "a page ending its paragraph")
        XCTAssertEqual(TextStreamingPaginator.layoutEnd(in: units, pageStart: 5, pageEnd: 12), 13)
        XCTAssertEqual(TextStreamingPaginator.layoutEnd(in: units, pageStart: 11, pageEnd: units.count), units.count)
    }

    func testLegacyEncodedFilePaginatesWithByteOffsets() async throws {
        // "한글 소설을 읽고 있습니다. 제1장 새로운 이야기" in CP949, one line per copy.
        let sample = "c7 d1 b1 db 20 bc d2 bc b3 c0 bb 20 c0 d0 b0 ed 20 c0 d6 bd c0 b4 cf b4 d9 2e 20 c1 a6 31 c0 e5 20 bb f5 b7 ce bf ee 20 c0 cc be df b1 e2"
            .split(separator: " ").map { UInt8($0, radix: 16)! }
        var bytes: [UInt8] = []
        for _ in 0..<30 { bytes += sample + [0x0A] }
        let url = try file(bytes)
        let index = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .cp949, reflow: .preserve, fingerprint: fingerprint(UInt64(bytes.count)),
            fitter: FixedFitter(units: 10, seen: .init()), chunkSize: 7
        )
        XCTAssertTrue(index.isComplete)
        // 27 characters and a line break per line: 840 units in 10-unit pages.
        XCTAssertEqual(index.pageCount, 84)
        var scalarStarts = Set<UInt64>()
        var position = 0
        while position < bytes.count {
            scalarStarts.insert(UInt64(position))
            position += TextBoundaries.width(.cp949, in: bytes, at: position)
        }
        for page in index.pages { XCTAssertTrue(scalarStarts.contains(page.startByteOffset), "\(page)") }
        // Every tenth unit: the start of the second page is the 10th character's first byte.
        XCTAssertEqual(index.pages[1].startByteOffset, 17)
    }
}
