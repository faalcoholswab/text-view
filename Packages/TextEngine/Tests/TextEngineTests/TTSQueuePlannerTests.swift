import TextEngine
import XCTest

final class TTSQueuePlannerTests: XCTestCase {
    func testDefaultQueueHasCurrentPlusThreeAndRefillsOneAtATime() {
        var queue = TTSQueuePlanner(sentences: sentences(6))
        let initial = queue.enqueueAvailable()
        XCTAssertEqual(initial.map(\.token.sentenceIndex), [0, 1, 2, 3])
        XCTAssertEqual(initial[0].sentence.sourceRange, 0..<10)
        XCTAssertEqual(queue.enqueueAvailable(), [])

        XCTAssertTrue(queue.didFinish(initial[0].token))
        let fourthAhead = queue.enqueueAvailable()
        XCTAssertEqual(fourthAhead.map(\.token.sentenceIndex), [4])
        XCTAssertTrue(queue.didFinish(initial[1].token))
        let last = queue.enqueueAvailable()
        XCTAssertEqual(last.map(\.token.sentenceIndex), [5])

        for item in initial.dropFirst(2) + fourthAhead + last {
            XCTAssertTrue(queue.didFinish(item.token))
            XCTAssertEqual(queue.enqueueAvailable(), [])
        }
        XCTAssertEqual(queue.sentenceIndex, queue.sentenceCount)
    }

    func testRestartInvalidatesOldGenerationEvenAtSameSentence() {
        var queue = TTSQueuePlanner(sentences: sentences(7), startingAt: 2)
        let stale = queue.enqueueAvailable()
        queue.restart(at: 2)
        let current = queue.enqueueAvailable()

        XCTAssertEqual(queue.generation, stale[0].token.generation + 1)
        XCTAssertEqual(current.map(\.token.sentenceIndex), [2, 3, 4, 5])
        XCTAssertTrue(current.allSatisfy { $0.token.generation == queue.generation })
        XCTAssertFalse(queue.isCurrent(stale[0].token))
        XCTAssertFalse(queue.didFinish(stale[0].token))
        XCTAssertFalse(queue.didFinish(current[1].token)) // Waiting, not speaking.
        XCTAssertTrue(queue.isCurrent(current[0].token))
        XCTAssertTrue(queue.didFinish(current[0].token))
        XCTAssertFalse(queue.didFinish(current[0].token)) // Duplicate.
        XCTAssertEqual(queue.sentenceIndex, 3)
    }

    func testRestartsAtArbitrarySentenceWithOptionalReplacement() {
        var queue = TTSQueuePlanner(sentences: sentences(6), lookahead: 1)
        XCTAssertEqual(queue.enqueueAvailable().map(\.token.sentenceIndex), [0, 1])
        queue.restart(at: 4)
        XCTAssertEqual(queue.enqueueAvailable().map(\.token.sentenceIndex), [4, 5])
        queue.restart(at: 99)
        XCTAssertEqual(queue.enqueueAvailable(), [])
        let nextPage = TTSQueuePlanner.Sentence(text: "New page.", sourceRange: 100..<109)
        queue.restart(at: -1, sentences: [nextPage])
        XCTAssertEqual(queue.enqueueAvailable().map(\.sentence), [nextPage])
    }

    func testZeroLookaheadAndAppendingAfterEnd() {
        var queue = TTSQueuePlanner(lookahead: 0)
        XCTAssertEqual(queue.enqueueAvailable(), [])
        queue.append(sentences(2))
        let initial = queue.enqueueAvailable()
        XCTAssertEqual(initial.map(\.token.sentenceIndex), [0])
        XCTAssertTrue(queue.didFinish(initial[0].token))
        let next = queue.enqueueAvailable()
        XCTAssertEqual(next.map(\.token.sentenceIndex), [1])
        XCTAssertTrue(queue.didFinish(next[0].token))
        queue.append(sentences(1))
        XCTAssertEqual(queue.enqueueAvailable().map(\.token.sentenceIndex), [2])
    }

    private func sentences(_ count: Int) -> [TTSQueuePlanner.Sentence] {
        (0..<count).map { .init(text: "Sentence \($0).", sourceRange: ($0 * 10)..<(($0 + 1) * 10)) }
    }
}
