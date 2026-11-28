@testable import ArchiveKit
import Foundation
import XCTest

/// Thread-safe counters and gates the computations under test report to.
private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var priorities: [TaskPriority] = []
    private var open = false
    private var current: UInt64 = 0
    private var highest: UInt64 = 0
    var peak: UInt64 { lock.withLock { highest } }

    func bump(_ name: String) { lock.withLock { counts[name, default: 0] += 1 } }
    func count(_ name: String) -> Int { lock.withLock { counts[name, default: 0] } }
    func record(_ priority: TaskPriority) { lock.withLock { priorities.append(priority) } }
    var recorded: [TaskPriority] { lock.withLock { priorities } }
    func release() { lock.withLock { open = true } }
    var isOpen: Bool { lock.withLock { open } }

    func hold(_ bytes: UInt64) {
        lock.withLock {
            current += bytes
            highest = max(highest, current)
        }
    }

    func drop(_ bytes: UInt64) { lock.withLock { current -= bytes } }

    /// Suspends until `release`, or until the calling task is cancelled.
    func waitForRelease() async throws {
        while !isOpen {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

final class EPUBCoalescingCacheTests: XCTestCase {
    private func makeCache(maxCost: Int = 100, maxEntries: Int = 4) -> EPUBCoalescingCache<Int, String> {
        EPUBCoalescingCache(maxCost: maxCost, maxEntries: maxEntries, cost: { $0.utf8.count })
    }

    private func waitUntil(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 where !condition() {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    func testConcurrentCallersShareOneComputationAndLaterCallsHitTheCache() async throws {
        let cache = makeCache()
        let probe = Probe()
        let compute: @Sendable () async throws -> String = {
            probe.bump("compute")
            try await probe.waitForRelease()
            return "chapter"
        }
        let first = Task { try await cache.value(for: 1, compute: compute) }
        let second = Task { try await cache.value(for: 1, compute: compute) }
        await waitUntil { probe.count("compute") == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        probe.release()
        let values = try await [first.value, second.value]
        XCTAssertEqual(values, ["chapter", "chapter"])
        let cached = try await cache.value(for: 1, compute: compute)
        XCTAssertEqual(cached, "chapter")
        XCTAssertEqual(probe.count("compute"), 1)
    }

    /// A memory warning during a chapter load used to cancel the load the web view was waiting for.
    func testPurgeDuringComputationAnswersWaitingCallersButStoresNothing() async throws {
        let cache = makeCache()
        let probe = Probe()
        let compute: @Sendable () async throws -> String = {
            probe.bump("compute")
            try await probe.waitForRelease()
            return "fresh"
        }
        let waiting = Task { try await cache.value(for: 7, compute: compute) }
        await waitUntil { probe.count("compute") == 1 }
        cache.purge()
        probe.release()
        let value = try await waiting.value
        XCTAssertEqual(value, "fresh")
        _ = try await cache.value(for: 7, compute: compute)
        XCTAssertEqual(probe.count("compute"), 2, "a value computed across a purge must not be cached")
    }

    func testCancellingTheOnlyCallerCancelsItsComputationPromptly() async throws {
        let cache = makeCache()
        let probe = Probe()
        let caller = Task {
            try await cache.value(for: 3) {
                probe.bump("compute")
                do {
                    try await probe.waitForRelease()
                } catch {
                    probe.bump("cancelled")
                    throw error
                }
                return "never"
            }
        }
        await waitUntil { probe.count("compute") == 1 }
        let start = Date()
        caller.cancel()
        do {
            _ = try await caller.value
            XCTFail("a cancelled caller got a value")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await waitUntil { probe.count("cancelled") == 1 }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testCancellingOneOfTwoCallersKeepsTheSharedComputation() async throws {
        let cache = makeCache()
        let probe = Probe()
        let compute: @Sendable () async throws -> String = {
            probe.bump("compute")
            do {
                try await probe.waitForRelease()
            } catch {
                probe.bump("cancelled")
                throw error
            }
            return "shared"
        }
        let leaving = Task { try await cache.value(for: 5, compute: compute) }
        let staying = Task { try await cache.value(for: 5, compute: compute) }
        await waitUntil { probe.count("compute") == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        leaving.cancel()
        try await Task.sleep(nanoseconds: 20_000_000)
        probe.release()
        let value = try await staying.value
        XCTAssertEqual(value, "shared")
        do {
            _ = try await leaving.value
            XCTFail("a cancelled caller got a value")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(probe.count("cancelled"), 0)
        XCTAssertEqual(probe.count("compute"), 1)
    }

    /// Prefetches used to run at user-initiated priority, competing with the chapter on screen.
    func testComputationRunsAtThePriorityOfTheCallerThatStartedIt() async throws {
        let cache = makeCache()
        let probe = Probe()
        let recorded = expectation(description: "priority recorded")
        let caller = Task.detached(priority: .utility) {
            try await cache.value(for: 9) {
                probe.record(Task.currentPriority)
                recorded.fulfill()
                return "prefetched"
            }
        }
        await fulfillment(of: [recorded], timeout: 5)
        XCTAssertEqual(probe.recorded, [.utility])
        _ = try await caller.value
    }

    func testEvictsLeastRecentlyUsedByCountAndCostAndSkipsOversizedValues() async throws {
        let cache = makeCache(maxCost: 10, maxEntries: 2)
        let probe = Probe()
        func value(_ key: Int, _ text: String) async throws -> String {
            try await cache.value(for: key) {
                probe.bump("\(key)")
                return text
            }
        }
        _ = try await value(1, "aaaa")
        _ = try await value(2, "bbbb")
        _ = try await value(1, "aaaa")       // 1 is now the most recent
        _ = try await value(3, "cccc")       // the count limit evicts 2
        _ = try await value(1, "aaaa")
        _ = try await value(2, "bbbb")
        XCTAssertEqual(probe.count("1"), 1)
        XCTAssertEqual(probe.count("2"), 2)
        _ = try await value(4, "ddddddd")    // cost 7 + 4 > 10 evicts the oldest
        _ = try await value(5, String(repeating: "e", count: 11))
        _ = try await value(5, String(repeating: "e", count: 11))
        XCTAssertEqual(probe.count("5"), 2, "a value above the whole budget is never stored")
    }
}

final class EPUBByteBudgetTests: XCTestCase {
    func testConcurrentReservationsStayWithinTheBudget() async throws {
        let budget = EPUBByteBudget(capacity: 10)
        let probe = Probe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<24 {
                group.addTask {
                    try await budget.withReservation(of: 4) {
                        probe.hold(4)
                        Thread.sleep(forTimeInterval: 0.002)
                        probe.drop(4)
                    }
                }
            }
            try await group.waitForAll()
        }
        XCTAssertLessThanOrEqual(probe.peak, 10)
        XCTAssertGreaterThan(probe.peak, 0)
    }

    func testOversizedReservationRunsAlone() async throws {
        let budget = EPUBByteBudget(capacity: 10)
        let value = try await budget.withReservation(of: 1_000) { 42 }
        XCTAssertEqual(value, 42)
        let whole = try await budget.withReservation(of: 10) { 1 }
        XCTAssertEqual(whole, 1)
    }

    func testCancelledWaiterLeavesTheQueueWithoutLeakingBytes() async throws {
        let budget = EPUBByteBudget(capacity: 10)
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "holder started")
        let holder = Task.detached {
            try await budget.withReservation(of: 10) {
                started.fulfill()
                gate.wait()
            }
        }
        await fulfillment(of: [started], timeout: 5)
        let waiter = Task.detached { try await budget.withReservation(of: 6) { "ran" } }
        let behind = Task.detached { try await budget.withReservation(of: 3) { "behind" } }
        try await Task.sleep(nanoseconds: 50_000_000)
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("a cancelled waiter ran")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        gate.signal()
        try await holder.value
        let behindValue = try await behind.value
        XCTAssertEqual(behindValue, "behind")
        let whole = try await budget.withReservation(of: 10) { "whole" }
        XCTAssertEqual(whole, "whole", "the cancelled waiter's bytes were not returned")
    }
}

#if compiler(>=6.0)
/// Runs the jobs of tasks that prefer it only when pumped, so a test decides what happens
/// between a continuation's resumption and the code after it.
@available(macOS 15.0, iOS 18.0, *)
private final class PumpedExecutor: TaskExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [UnownedJob] = []

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        lock.withLock { jobs.append(job) }
    }

    /// Runs queued jobs, and the jobs they queue, until none is left.
    func drain() {
        while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) {
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
    }
}
#endif

final class EPUBByteReservationTests: XCTestCase {
    func testReservationHoldsItsBytesUntilReleasedOrDeallocated() async throws {
        let budget = EPUBByteBudget(capacity: 10)
        let probe = Probe()
        var held: EPUBByteReservation? = try await budget.reserve(8)
        let waiter = Task.detached {
            let reservation = try await budget.reserve(4)
            probe.bump("granted")
            return reservation.bytes
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(probe.count("granted"), 0, "bytes still held by a reservation were handed out")
        held?.release()
        held?.release()
        let granted = try await waiter.value
        XCTAssertEqual(granted, 4)
        held = nil
        // Only the first release counted: all ten bytes are free once the second reservation is gone.
        let whole = try await budget.reserve(10)
        XCTAssertEqual(whole.bytes, 10)
        whole.release()
        var dropped: EPUBByteReservation? = try await budget.reserve(10)
        XCTAssertNotNil(dropped)
        dropped = nil
        let again = try await budget.withReservation(of: 10) { 1 }
        XCTAssertEqual(again, 1, "a deallocated reservation kept its bytes")
    }

    #if compiler(>=6.0)
    /// A waiter whose grant was dequeued, then cancelled before it resumed, used to read anyway.
    func testWaiterCancelledAfterItsGrantGivesTheBytesBackUnread() async throws {
        guard #available(macOS 15.0, iOS 18.0, *) else { throw XCTSkip("needs task executors") }
        let budget = EPUBByteBudget(capacity: 10)
        let probe = Probe()
        let executor = PumpedExecutor()
        let holding = try await budget.reserve(10)
        let waiter = Task(executorPreference: executor) {
            do {
                try await budget.withReservation(of: 6) { probe.bump("read") }
                probe.bump("finished")
            } catch {
                probe.bump(error is CancellationError ? "cancelled" : "failed")
            }
        }
        executor.drain()             // the waiter is now queued in the budget
        holding.release()            // dequeues it and grants its bytes
        waiter.cancel()              // before its resumption runs
        executor.drain()
        await waiter.value
        XCTAssertEqual(probe.count("read"), 0)
        XCTAssertEqual(probe.count("cancelled"), 1)
        let whole = try await budget.withReservation(of: 10) { 1 }
        XCTAssertEqual(whole, 1, "the cancelled waiter's grant was not returned")
    }
    #endif
}

final class EPUBLargeBookSupportTests: XCTestCase {
    /// The isolated-scalar scan of a long text stops for cancellation; plain normalization does not.
    func testIsolatedScanChecksForCancellation() async throws {
        let text = String(repeating: "가나다라", count: 50_000)
        let scan = Task.detached { () -> (Bool, String) in
            withUnsafeCurrentTask { $0?.cancel() }
            let thrown: Bool
            do {
                _ = try EPUBSearchEngine.cancellablyNormalized(text)
                thrown = false
            } catch {
                thrown = error is CancellationError
            }
            return (thrown, EPUBSearchEngine.normalized(text))
        }
        let (thrown, plain) = await scan.value
        XCTAssertTrue(thrown)
        XCTAssertEqual(plain, text)
        var checkpoints = 0
        XCTAssertTrue(MarkupText.isIsolatedText(text) { checkpoints += 1 })
        XCTAssertEqual(checkpoints, text.unicodeScalars.count / 0x10000)
    }

    func testDeclaredSizeAndTypeWithoutReading() throws {
        let book = try openEPUB(EPUBFixture.epub3Book())
        XCTAssertEqual(book.declaredSize(atPath: "OEBPS/images/fig1.png"), UInt64(EPUBFixture.pngBytes.count))
        XCTAssertEqual(book.declaredSize(atPath: "OEBPS/images/한글.png"), UInt64(EPUBFixture.pngBytes.count))
        XCTAssertEqual(book.mimeType(atPath: "OEBPS/images/fig1.png"), "image/png")
        XCTAssertEqual(book.mimeType(atPath: "OEBPS/text/ch1.xhtml"), "application/xhtml+xml")
        XCTAssertNil(book.declaredSize(atPath: "OEBPS/missing.png"))
        XCTAssertNil(book.mimeType(atPath: "../escape.png"))
    }

    /// Every scalar the NFC shortcut returns unchanged is one Foundation's NFC also leaves alone.
    func testNormalizationShortcutAgreesWithFoundation() {
        var scalars = String.UnicodeScalarView()
        for value in UInt32(1)...0xFFFF {
            if let scalar = Unicode.Scalar(value), MarkupText.isIsolatedScalar(scalar) { scalars.append(scalar) }
        }
        let isolated = String(scalars)
        XCTAssertTrue(isolated.unicodeScalars.elementsEqual(isolated.precomposedStringWithCanonicalMapping.unicodeScalars))
        XCTAssertTrue(EPUBSearchEngine.normalized(isolated).unicodeScalars.elementsEqual(isolated.unicodeScalars))
        // A conjoining jamo or a combining mark is not isolated, so Foundation decides.
        for text in ["\u{AC00}\u{11A8}", "가나e\u{301}"] {
            XCTAssertTrue(EPUBSearchEngine.normalized(text).unicodeScalars
                .elementsEqual(text.precomposedStringWithCanonicalMapping.unicodeScalars), text)
        }
        XCTAssertEqual(Array(EPUBSearchEngine.normalized("e\u{301}").unicodeScalars), ["\u{E9}"])
    }

    /// Text of isolated scalars takes the extractor's scalar path; U+E000 (a single-scalar
    /// `Character` outside that set) sends the same text down the `Character` path instead.
    func testIsolatedScalarTextExtractsLikeTheCharacterPath() throws {
        let alphabet = ["x", "x", "가", "한", "b", " ", " ", "\t", "\n", "\r", "\r\n", "\u{A0}", "“", "。"]
        var seed: UInt64 = 0x5EED
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        for round in 0..<400 {
            let text = (0..<next(40)).map { _ in alphabet[next(alphabet.count)] }.joined()
            let marked = text.replacingOccurrences(of: "x", with: "\u{E000}")
            let element = round % 2 == 0 ? "p" : "pre"
            let limit = round % 3 == 0 ? next(30) : 4_000_000
            func extract(_ body: String) throws -> [String] {
                try EPUBTextExtractor.paragraphs(fromMarkup: "<\(element)>\(body)</\(element)><p>z \(body)</p>",
                                                 maxCharacters: limit)
            }
            let expected = try extract(marked).map { $0.replacingOccurrences(of: "\u{E000}", with: "x") }
            XCTAssertEqual(try extract(text), expected, "\(round): \(text.debugDescription)")
        }
    }
}
