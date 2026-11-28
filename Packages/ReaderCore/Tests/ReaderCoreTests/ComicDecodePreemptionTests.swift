import ReaderCore
import XCTest

final class ComicDecodePreemptionTests: XCTestCase {
    func testCacheHitKeepsTheOriginalFlightForImmediateReversal() {
        let originalPage10Token = 101
        let page11Token = 102
        var active = [10: originalPage10Token, 11: page11Token]

        // Page 12 is a cache hit. Both slots are busy: page 11 remains wanted for prefetch,
        // and page 10 falls out of the window but is close enough to keep as an orphan.
        let forwardVictim = ComicDecodePreemption.victim(
            visibleDecodeQueued: false, freeSlots: 0, hasVisibleFlight: false,
            orphan: active[10], prefetch: active[11]
        )
        if let forwardVictim { active = active.filter { $0.value != forwardVictim } }

        // Reverse before either flight completes. Page 10 has the same token to adopt,
        // so it contributes no new visible decode to the queue.
        XCTAssertEqual(active[10], originalPage10Token)
        XCTAssertEqual(active[11], page11Token)
        XCTAssertNil(ComicDecodePreemption.victim(
            visibleDecodeQueued: active[10] == nil, freeSlots: 2 - active.count, hasVisibleFlight: active[10] != nil,
            orphan: nil, prefetch: active[11]
        ))

        // A cache miss, in contrast, may reclaim an occupied slot, preferring the orphan.
        XCTAssertEqual(ComicDecodePreemption.victim(
            visibleDecodeQueued: true, freeSlots: 0, hasVisibleFlight: false,
            orphan: originalPage10Token, prefetch: page11Token
        ), originalPage10Token)
        XCTAssertEqual(ComicDecodePreemption.victim(
            visibleDecodeQueued: true, freeSlots: 0, hasVisibleFlight: false,
            orphan: nil, prefetch: page11Token
        ), page11Token)
        XCTAssertNil(ComicDecodePreemption.victim(
            visibleDecodeQueued: true, freeSlots: 1, hasVisibleFlight: false,
            orphan: originalPage10Token, prefetch: nil
        ))
    }
}
