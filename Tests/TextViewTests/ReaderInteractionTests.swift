import ReaderCore
import TextEngine
import XCTest
@testable import TextView

final class ReaderInteractionTests: XCTestCase {
    func testPDFPageRangesAgreeWithEveryTurnAndScrubberStop() {
        for cover in [true, false] {
            let spread = PDFPageSpread(displaysAsBook: cover)
            for count in 1...20 {
                var visited: [Int] = []
                for slot in 0...spread.slot(for: count - 1) {
                    let page = spread.firstPage(forSlot: slot)
                    let visible = spread.position(at: page, pageCount: count)
                    XCTAssertTrue(visible.isExact)
                    XCTAssertEqual(visible.index, page)
                    for other in visible.index...visible.lastIndex {
                        visited.append(other)
                        XCTAssertEqual(spread.slot(for: other), slot)
                        XCTAssertEqual(spread.position(at: other, pageCount: count), visible)
                        if slot > 0 {
                            XCTAssertEqual(spread.turnTarget(from: other, step: -1), spread.firstPage(forSlot: slot - 1))
                        }
                        let next = spread.turnTarget(from: other, step: 1)
                        XCTAssertEqual(next, spread.firstPage(forSlot: slot + 1))
                        XCTAssertEqual(next >= count, visible.lastIndex == count - 1)
                    }
                }
                XCTAssertEqual(visited, Array(0..<count))
            }
        }
    }

    @MainActor
    func testChangingQueryDropsALateAnswerAndSearchesOnlyTheLatestTerm() async throws {
        let controller = ReaderSearchController<Int>()
        let old = PausedSearch()
        controller.update("첫째") { _ in
            await old.waitForRelease()
            return ReaderSearchResults(hits: [], isTruncated: true)
        }
        try await waitUntil { old.isWaiting }
        controller.update("둘째") { _ in
            XCTFail("A superseded term should never reach the document")
            return ReaderSearchResults(hits: [], isTruncated: false)
        }
        controller.update("  기차  ") { term in
            XCTAssertEqual(term, "기차")
            let hit = ReaderSearchHit(
                id: 0, location: 7, label: "8쪽", snippet: SearchExcerpt(term, match: NSRange(location: 0, length: 2))
            )
            return ReaderSearchResults(hits: [hit], isTruncated: false)
        }
        old.release()
        try await waitUntil {
            if case .results = controller.state { return true }
            return false
        }
        guard case let .results(results) = controller.state else { return XCTFail("No results") }
        XCTAssertEqual(results.hits.map(\.location), [7])
        XCTAssertFalse(controller.isTruncated)
    }

    @MainActor
    func testSearchCanRetryAfterFailureAndResetsTruncationOnClear() async throws {
        let controller = ReaderSearchController<Int>()
        controller.update("등대") { _ in throw CocoaError(.fileReadCorruptFile) }
        try await waitUntil {
            if case .failed = controller.state { return true }
            return false
        }
        controller.update("등대") { _ in ReaderSearchResults(hits: [], isTruncated: true) }
        try await waitUntil { controller.isTruncated }
        controller.reset()
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.isTruncated)
        guard case .idle = controller.state else { return XCTFail("Reset should clear the results") }
    }

    @MainActor
    func testSubmittingSkipsThePendingDelayWithoutRestartingAnActiveSearch() async throws {
        let controller = ReaderSearchController<Int>()
        let gate = PausedSearch()
        controller.update("바다") { _ in
            XCTFail("The pending typing request should be superseded")
            return ReaderSearchResults(hits: [], isTruncated: false)
        }
        controller.update("바다", immediately: true) { term in
            XCTAssertEqual(term, "바다")
            await gate.waitForRelease()
            return ReaderSearchResults(hits: [], isTruncated: true)
        }
        try await waitUntil { gate.isWaiting }
        controller.update("  바다 ", immediately: true) { _ in
            XCTFail("The same term is already running")
            return ReaderSearchResults(hits: [], isTruncated: false)
        }
        gate.release()
        try await waitUntil { controller.isTruncated }
        controller.update("바다  ") { _ in
            XCTFail("Formatting-only edits must not discard a completed search")
            return ReaderSearchResults(hits: [], isTruncated: false)
        }
        XCTAssertEqual(controller.query, "바다  ")
        XCTAssertEqual(controller.term, "바다")
        XCTAssertTrue(controller.isTruncated)
        controller.update("  ") { _ in
            XCTFail("Whitespace-only queries must not launch a scan")
            return ReaderSearchResults(hits: [], isTruncated: false)
        }
        XCTAssertEqual(controller.term, "")
        guard case .idle = controller.state else { return XCTFail("Blank search is not idle") }
    }

    @MainActor
    func testResetWhileInFlightDropsLateResultsAndPendingReplacement() async throws {
        let controller = ReaderSearchController<Int>()
        let gate = PausedSearch()
        controller.update("A", immediately: true) { _ in
            await gate.waitForRelease()
            return ReaderSearchResults(hits: [], isTruncated: true)
        }
        try await waitUntil { gate.isWaiting }
        controller.update("B", immediately: true) { _ in
            XCTFail("Reset must drop pending work")
            return ReaderSearchResults(hits: [], isTruncated: true)
        }
        controller.reset()
        XCTAssertEqual(controller.term, "")
        gate.release()
        controller.update("C", immediately: true) { _ in
            let hit = ReaderSearchHit(id: 0, location: 3, label: "3쪽",
                                      snippet: SearchExcerpt("C", match: NSRange(location: 0, length: 1)))
            return ReaderSearchResults(hits: [hit], isTruncated: false)
        }
        try await waitUntil {
            if case .results = controller.state { return true }
            return false
        }
        guard case let .results(result) = controller.state else { return XCTFail("Missing final result") }
        XCTAssertEqual(result.hits.map(\.location), [3])
        XCTAssertFalse(controller.isTruncated)
    }

    @MainActor
    private func waitUntil(_ ready: () -> Bool) async throws {
        let timeout = ContinuousClock().now.advanced(by: .seconds(5))
        while !ready() {
            guard ContinuousClock().now < timeout else { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class PausedSearch {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }

    func waitForRelease() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}
