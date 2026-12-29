import Foundation
import ReaderCore
import XCTest

final class ReaderSearchSessionTests: XCTestCase {
    func testBarAvoidsHitsNearAnEdgeUntilDraggedAndResetsOnDismiss() {
        var state = ReaderInlineSearchState()
        state.activate(query: "등대", totalMatches: 20, selectedIndex: 0)
        state.avoidMatch(at: 0.90)
        XCTAssertTrue(state.barAtTop)
        state.avoidMatch(at: 0.51)
        state.avoidMatch(at: .nan)
        XCTAssertTrue(state.barAtTop)
        state.avoidMatch(at: 0.05)
        XCTAssertFalse(state.barAtTop)
        state.placeBar(atTop: true)
        state.stepNext()
        state.avoidMatch(at: 0.05)
        XCTAssertTrue(state.barAtTop)
        state.dismiss()
        XCTAssertFalse(state.barAtTop)
        state.activate(query: "등대", totalMatches: 20, selectedIndex: 1)
        state.avoidMatch(at: 0.92)
        XCTAssertTrue(state.barAtTop)
        state.activate(query: "기차", totalMatches: 4, selectedIndex: 3)
        XCTAssertFalse(state.barAtTop)
    }

    func testHistoryInitTrimsAndKeepsFirstOccurrenceInOrder() {
        let history = ReaderSearchHistory(entries: [" \nSearch ", "search", "", " \t", "\tText\n"])

        XCTAssertEqual(history.entries, ["Search", "Text"])
    }

    func testRecordTrimsAndPromotesLatestSpelling() {
        var history = ReaderSearchHistory(entries: ["another", "Search"])

        history.record("  SEARCH\n")
        history.record(" \n\t")

        XCTAssertEqual(history.entries, ["SEARCH", "another"])
    }

    func testHistoryPreservesKoreanJapaneseAndChineseQueries() {
        var history = ReaderSearchHistory()

        history.record(" 사과 ")
        history.record("林檎")
        history.record("苹果")
        history.record("사과")

        XCTAssertEqual(history.entries, ["사과", "苹果", "林檎"])
    }

    func testHistoryEvictsOldestEntriesBeyondTwenty() {
        var history = ReaderSearchHistory()
        for index in 1...22 {
            history.record("query \(index)")
        }

        XCTAssertEqual(history.entries, (3...22).reversed().map { "query \($0)" })
    }

    func testHistoryKeepsAtLeastOneEntryWithInvalidLimit() {
        var history = ReaderSearchHistory(entries: ["first", "second"], limit: 0)
        XCTAssertEqual(history.entries, ["first"])

        history.record("third")
        XCTAssertEqual(history.entries, ["third"])
    }

    func testHistoryCapsQueriesAtTwoHundredCharacters() {
        let prefix = String(repeating: "가", count: 200)
        var history = ReaderSearchHistory(entries: ["\(prefix)initial"])
        XCTAssertEqual(history.entries, [prefix])

        history.record(" \(prefix)recorded ")
        XCTAssertEqual(history.entries, [prefix])
    }

    func testRemoveMatchesNormalizedQueryAndClearRemovesAllEntries() {
        var history = ReaderSearchHistory(entries: ["Search", "검색"])

        history.remove("\nSEARCH ")
        XCTAssertEqual(history.entries, ["검색"])

        history.removeAll()
        XCTAssertEqual(history.entries, [])
    }

    func testHistoryCodableRoundTripPreservesOrderAndCustomLimit() throws {
        var history = ReaderSearchHistory(entries: ["가나다", "Search"], limit: 2)
        let data = try JSONEncoder().encode(history)
        history = try JSONDecoder().decode(ReaderSearchHistory.self, from: data)
        XCTAssertEqual(history.entries, ["가나다", "Search"])

        history.record("new")
        XCTAssertEqual(history.entries, ["new", "가나다"])
    }

    func testMalformedHistoryRecoversValidEntriesAndDefaultLimit() throws {
        let json = #"{"entries":[" Search ",null,11,{},"search","검색"],"limit":"bad"}"#
        var history = try JSONDecoder().decode(ReaderSearchHistory.self, from: Data(json.utf8))
        XCTAssertEqual(history.entries, ["Search", "검색"])

        for index in 1...19 {
            history.record("query \(index)")
        }
        XCTAssertEqual(history.entries.last, "Search")
        XCTAssertEqual(history.entries.count, 20)
    }

    func testMissingOrInvalidHistoryFieldsFallBackIndependently() throws {
        let decoder = JSONDecoder()
        for json in ["{}", "[]", #"{"entries":false,"limit":null}"#] {
            let history = try decoder.decode(ReaderSearchHistory.self, from: Data(json.utf8))
            XCTAssertEqual(history, ReaderSearchHistory())
        }

        let json = #"{"limit":1}"#
        var history = try decoder.decode(ReaderSearchHistory.self, from: Data(json.utf8))
        history.record("first")
        history.record("second")
        XCTAssertEqual(history.entries, ["second"])
    }

    func testActivatePresentsSearchAndClampsSelection() {
        var state = ReaderInlineSearchState()

        state.activate(query: "검색", totalMatches: 3, selectedIndex: 9)
        XCTAssertTrue(state.isActive)
        XCTAssertTrue(state.hasMatches)
        XCTAssertEqual(state.displayCounter, "3 / 3")

        state.activate(query: " \n ", totalMatches: 3, selectedIndex: -2)
        XCTAssertTrue(state.isPresented)
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.displayCounter, "1 / 3")
    }

    func testStateClampsDirectAssignmentsAndInitialValues() {
        var state = ReaderInlineSearchState(totalMatches: -3, currentIndex: 5)
        XCTAssertEqual(state.totalMatches, 0)
        XCTAssertEqual(state.currentIndex, 0)

        state.totalMatches = 3
        state.currentIndex = 8
        XCTAssertEqual(state.currentIndex, 2)

        state.currentIndex = -1
        XCTAssertEqual(state.currentIndex, 0)
    }

    func testSteppingWrapsInBothDirections() {
        var state = ReaderInlineSearchState(totalMatches: 3)

        XCTAssertEqual(state.stepPrevious(), 2)
        XCTAssertEqual(state.stepNext(), 0)
        XCTAssertEqual(state.stepNext(), 1)
        XCTAssertEqual(state.stepPrevious(), 0)
    }

    func testSteppingStaysOnTheOnlyMatch() {
        var state = ReaderInlineSearchState(totalMatches: 1)

        XCTAssertEqual(state.stepNext(), 0)
        XCTAssertEqual(state.stepPrevious(), 0)
        XCTAssertEqual(state.displayCounter, "1 / 1")
    }

    func testSteppingReturnsNilWhenThereAreNoMatches() {
        var state = ReaderInlineSearchState()
        state.activate(query: "검색", totalMatches: -1, selectedIndex: 2)

        XCTAssertTrue(state.isActive)
        XCTAssertFalse(state.hasMatches)
        XCTAssertNil(state.stepNext())
        XCTAssertNil(state.stepPrevious())
        XCTAssertEqual(state.displayCounter, "0 / 0")
    }

    func testUpdatingMatchCountClampsCurrentOrPreferredIndex() {
        var state = ReaderInlineSearchState(totalMatches: 5, currentIndex: 4)

        state.updateMatchCount(2)
        XCTAssertEqual(state.displayCounter, "2 / 2")

        state.updateMatchCount(4, preservingIndex: 2)
        XCTAssertEqual(state.displayCounter, "3 / 4")

        state.updateMatchCount(0, preservingIndex: 2)
        XCTAssertEqual(state.currentIndex, 0)
        XCTAssertEqual(state.displayCounter, "0 / 0")
    }

    func testDismissKeepsSearchContextUnlessAskedToClear() {
        var state = ReaderInlineSearchState()
        state.activate(query: "검색", totalMatches: 4, selectedIndex: 2)
        state.dismiss()

        XCTAssertFalse(state.isPresented)
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.query, "검색")
        XCTAssertEqual(state.displayCounter, "3 / 4")

        state.isPresented = true
        XCTAssertTrue(state.isActive)
        state.dismiss(clearQuery: true)
        XCTAssertEqual(state, ReaderInlineSearchState())
    }
}
