import Foundation
import XCTest
@testable import TextEngine

final class TextChunkCacheTests: XCTestCase {
    func testByteBudgetEvictsLeastRecentlyUsedRatherThanOldestInserted() {
        let cache = TextChunkCache(byteBudget: 4)
        let url = URL(fileURLWithPath: "/fixture-a")
        let first = entry(url, offset: 0, text: "é")
        let second = entry(url, offset: 2, text: "ab")
        let third = entry(url, offset: 4, text: "cd")
        cache.insert(first.chunk, for: first.key)
        cache.insert(second.chunk, for: second.key)
        XCTAssertEqual(cache.currentCost, 4)
        XCTAssertEqual(cache.chunk(for: first.key), first.chunk)

        cache.insert(third.chunk, for: third.key)
        XCTAssertNil(cache.chunk(for: second.key))
        XCTAssertEqual(cache.chunk(for: first.key), first.chunk)
        XCTAssertEqual(cache.chunk(for: third.key), third.chunk)
        XCTAssertEqual(cache.currentCost, 4)
    }

    func testFileScopedRemovalAndClearRespectBudgetAccounting() {
        let cache = TextChunkCache(byteBudget: 8)
        let firstURL = URL(fileURLWithPath: "/fixture-a")
        let otherURL = URL(fileURLWithPath: "/fixture-b")
        let entries = [entry(firstURL, offset: 0, text: "abc"), entry(firstURL, offset: 3, text: "de"),
                       entry(otherURL, offset: 0, text: "한")]
        for entry in entries { cache.insert(entry.chunk, for: entry.key) }
        XCTAssertEqual(cache.currentCost, 8)
        cache.removeAll(forFile: firstURL)
        XCTAssertNil(cache.chunk(for: entries[0].key))
        XCTAssertNil(cache.chunk(for: entries[1].key))
        XCTAssertEqual(cache.chunk(for: entries[2].key), entries[2].chunk)
        XCTAssertEqual(cache.currentCost, 3)
        cache.removeAll()
        XCTAssertNil(cache.chunk(for: entries[2].key))
        XCTAssertEqual(cache.currentCost, 0)
    }

    func testNewlineDenseChunkChargesItsLineIndexAgainstTheBudget() {
        let text = String(repeating: "\n", count: 64)
        let range: Range<UInt64> = 0..<64
        let starts = (0..<64).map { TextLineStart(byteOffset: UInt64($0), utf16Offset: $0) }
        let chunk = TextChunk(byteRange: range, text: text, encoding: .utf8, lineStarts: starts)
        let key = TextChunkCache.Key(
            snapshotID: UUID(), url: URL(fileURLWithPath: "/fixture-dense"), encoding: .utf8, span: .exact(range)
        )
        let expected = 64 + starts.capacity * MemoryLayout<TextLineStart>.stride

        let tooSmall = TextChunkCache(byteBudget: 64 + 8)
        tooSmall.insert(chunk, for: key)
        XCTAssertNil(tooSmall.chunk(for: key))
        XCTAssertEqual(tooSmall.currentCost, 0)

        let roomy = TextChunkCache(byteBudget: expected)
        roomy.insert(chunk, for: key)
        XCTAssertEqual(roomy.chunk(for: key), chunk)
        XCTAssertEqual(roomy.currentCost, expected)
    }

    private func entry(_ url: URL, offset: UInt64, text: String) -> (key: TextChunkCache.Key, chunk: TextChunk) {
        let range = offset..<(offset + UInt64(text.utf8.count))
        let key = TextChunkCache.Key(
            snapshotID: UUID(), url: url.standardizedFileURL, encoding: .utf8, span: .exact(range)
        )
        // No line index here, so these LRU tests count text bytes only.
        return (key, TextChunk(byteRange: range, text: text, encoding: .utf8, lineStarts: []))
    }
}
