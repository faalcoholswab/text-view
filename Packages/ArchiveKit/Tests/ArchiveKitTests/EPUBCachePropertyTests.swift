@testable import ArchiveKit
import Foundation
import XCTest

final class EPUBCachePropertyTests: XCTestCase {
    func testPurgingAnInFlightChapterKeepsItsWaiterButPreventsRecaching() async throws {
        for key in 0...2 {
            for purges in 0...2 {
                let cache = EPUBCoalescingCache<Int, String>(maxCost: 100, maxEntries: 4, cost: { $0.utf8.count })
                let started = expectation(description: "The requested chapter started loading")
                let (gate, release) = AsyncStream<Void>.makeStream()
                let loading = Task {
                    try await cache.value(for: key) {
                        started.fulfill()
                        var iterator = gate.makeAsyncIterator()
                        _ = await iterator.next()
                        try Task.checkCancellation()
                        return "original \(key)"
                    }
                }
                await fulfillment(of: [started], timeout: 5)
                for _ in 0..<purges { cache.purge() }
                release.finish()
                let label = "key=\(key) purges=\(purges)"
                let first = try await loading.value
                XCTAssertEqual(first, "original \(key)", label)
                let after = try await cache.value(for: key) { "updated \(key)" }
                XCTAssertEqual(after, purges == 0 ? "original \(key)" : "updated \(key)", label)
            }
        }
    }
}
