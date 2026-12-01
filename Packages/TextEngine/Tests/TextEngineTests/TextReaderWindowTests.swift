import Foundation
import TextEngine
import XCTest

final class TextReaderWindowTests: XCTestCase {
    func testAutoScrollReusesOnlyTheInteriorOfALineInTheSameLayout() {
        var cache = TextScrollLineCache<Int>()
        var lookups = 0
        func step(_ y: CGFloat, _ revision: Int, _ top: CGFloat, _ character: Int) -> Int {
            cache.character(at: y, layout: revision) {
                lookups += 1
                return (CGRect(x: 0, y: top, width: 200, height: 12), character)
            }
        }
        XCTAssertEqual(step(2, 1, 0, 0), 0)
        XCTAssertEqual(step(9, 1, 0, 0), 0)
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(step(12, 1, 12, 8), 8)
        XCTAssertEqual(step(16, 1, 12, 8), 8)
        XCTAssertEqual(step(16, 2, 14, 5), 5)
        XCTAssertEqual(step(51, 2, 50, 23), 23)
        XCTAssertEqual(step(30, 2, 14, 5), 5)
        XCTAssertEqual(step(18, 2, 17, 9), 9)
    }

    private struct FixedFitter: TextPageFitting {
        let units: Int
        func pageLength(of text: String, beginsParagraph: Bool) throws -> Int { min(units, text.utf16.count) }
    }

    private func file(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("trw-\(UUID().uuidString).txt")
        try Data(text.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fingerprint(_ size: UInt64, reflow: String) -> TextPaginationFingerprint {
        TextPaginationFingerprint(
            documentID: "doc", fileSize: size, contentIdentity: "x", encodingID: "utf8", lineBreakMode: reflow,
            typesetting: TextPageTypesettingKey(
                cutter: "fixed", pageWidth: 1, pageHeight: 1, fontName: "", fontSize: 17, lineHeightMultiple: 1,
                kern: 0, paragraphSpacing: 0, firstLineIndent: 0, alignment: 0, hyphenationFactor: 0
            ),
            osVersionSalt: "test"
        )
    }

    /// Hard-wrapped paragraphs long enough that pages end inside them.
    private func sample() -> String {
        var text = ""
        for paragraph in 0..<60 {
            for line in 0..<6 {
                text += "문단 \(paragraph)의 \(line)번째 줄은 줄바꿈으로 끊긴 긴 문단의 일부이고 다음 줄로 이어집니다\n"
            }
            text += "\n"
        }
        return text
    }

    private func wholeStream(_ loader: FileTextChunkLoader, _ plan: TextReflow.Plan) async throws -> TextDisplayStream {
        let whole = try await TextDisplayStream.open(loader: loader, reflow: plan)
        while !whole.isAtEnd { try await whole.refill() }
        return whole
    }

    /// An indexed window's last page lays out with units past the window's end. A word read aloud
    /// there belongs to the following window: it must not count as this window's, or speech runs
    /// on while the page and highlight stay behind.
    func testSpokenWordInLayoutContextBelongsToTheNextWindow() async throws {
        let text = sample()
        let url = try file(text)
        let size = UInt64(text.utf8.count)
        let index = try await TextStreamingPaginator.paginate(
            fileURL: url, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint(size, reflow: "preserve"),
            fitter: FixedFitter(units: 37)
        )
        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 1024)
        defer { Task { await loader.close() } }
        let last = index.pages[6]
        let window = try await TextDisplayWindow.read(
            loader: loader, reflow: .preserve, from: index.pages[0].startByteOffset, to: last.endByteOffset,
            layoutPageStart: last.startByteOffset
        )
        XCTAssertLessThan(window.navigableCount, window.units.count, "the last page carries layout context")
        let lookahead = window.offsets[window.navigableCount]
        XCTAssertEqual(lookahead, last.endByteOffset)
        // The context is in the loaded text, yet it is the next page's and the next window's.
        XCTAssertTrue((window.offsets.first!...window.offsets.last!).contains(lookahead))
        XCTAssertFalse(window.navigates(lookahead))
        XCTAssertFalse(window.navigates(window.offsets.last!))
        XCTAssertTrue(window.navigates(last.startByteOffset))
        XCTAssertEqual(index.pageIndex(forByteOffset: lookahead), 7)
        // Navigable units end exactly at the last page's end.
        XCTAssertTrue(window.offsets[..<window.navigableCount].allSatisfy { $0 < last.endByteOffset })
    }

    /// A provisional window (any line start to a later one) and an indexed window (page starts)
    /// must show the same display units for the same bytes, with line breaks removed: the joins
    /// are the whole stream's, never decided at the window's own edges.
    func testProvisionalAndIndexedWindowsJoinTheSameWay() async throws {
        let text = sample()
        let url = try file(text)
        let size = UInt64(text.utf8.count)
        for plan in [TextReflow.Plan.removeBreaks, .hardWrapped(width: 20)] {
            let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 1500)
            let whole = try await wholeStream(loader, plan)
            func expected(_ range: Range<UInt64>) -> [UInt16] {
                zip(whole.units, whole.offsets).filter { range.contains($0.1) }.map(\.0)
            }
            let index = try await TextStreamingPaginator.paginate(
                fileURL: url, encoding: .utf8, reflow: plan, fingerprint: fingerprint(size, reflow: "\(plan)"),
                fitter: FixedFitter(units: 41)
            )
            // Raw line starts, as a provisional window aligns to them.
            let bytes = Array(text.utf8)
            let lineStarts = bytes.indices.dropFirst().filter { bytes[$0 - 1] == 0x0A }.map { UInt64($0) }
            for (startLine, endLine) in [(3, 40), (17, 90), (101, 230)] {
                let range = lineStarts[startLine]..<lineStarts[endLine]
                let provisional = try await TextDisplayWindow.read(loader: loader, reflow: plan, from: range.lowerBound, to: range.upperBound)
                XCTAssertEqual(provisional.units, expected(range), "\(plan) lines \(startLine)..<\(endLine)")
                XCTAssertEqual(provisional.navigableCount, provisional.units.count)
                // The indexed window over the same place has the same units for every shared byte.
                let first = index.pageIndex(forByteOffset: range.lowerBound)!
                let last = index.pageIndex(forByteOffset: range.upperBound - 1)!
                let exact = try await TextDisplayWindow.read(
                    loader: loader, reflow: plan, from: index.pages[first].startByteOffset,
                    to: index.pages[last].endByteOffset, layoutPageStart: index.pages[last].startByteOffset
                )
                let shared = zip(exact.units, exact.offsets).filter { range.contains($0.1) }.map(\.0)
                XCTAssertEqual(shared, provisional.units, "\(plan) lines \(startLine)..<\(endLine)")
            }
            // Joining is real here: hard-wrap removal turned breaks into spaces.
            XCTAssertLessThan(whole.units.filter { $0 == 0x0A }.count, text.utf8.filter { $0 == 0x0A }.count)
            await loader.close()
        }
    }

    /// Leaving the reader while a turn's window is published but not yet shown keeps the position
    /// last confirmed on screen; the window's landing report is then saved whatever it is.
    func testPendingTurnKeepsTheConfirmedPositionUntilItLands() {
        var tracker = TextReadingPositionTracker()
        tracker.publish(displayID: 1, awaitsLanding: false)
        XCTAssertEqual(tracker.position(reportedAt: 100, displayID: 1, userMoved: false, finishesBook: false, saved: 100, fileSize: 1000), 100)
        // A backward turn is published as display 2; nothing is saved until it reports.
        tracker.request(opensAt: nil)
        tracker.publish(displayID: 2, awaitsLanding: true)
        XCTAssertEqual(tracker.awaitingLanding, 2)
        // Close now: the saved position is still 100 (the model saves nothing on publication).
        // The landing report of the last page's start is saved, even over a finished book.
        XCTAssertEqual(tracker.position(reportedAt: 640, displayID: 2, userMoved: false, finishesBook: false, saved: 1000, fileSize: 1000), 640)
        XCTAssertNil(tracker.awaitingLanding)
        // Later layout reports at the saved end of the book do not move it.
        XCTAssertNil(tracker.position(reportedAt: 640, displayID: 2, userMoved: false, finishesBook: false, saved: 1000, fileSize: 1000))
        XCTAssertEqual(tracker.position(reportedAt: 900, displayID: 2, userMoved: false, finishesBook: true, saved: 640, fileSize: 1000), 1000)
    }

    /// Fast reading that stops mid-page, or at the end of the shown text, is saved as that cursor:
    /// not the page start (which would repeat text on reopening) and not the last unit's byte.
    func testRSVPExitCursorIsSavedApartFromThePageStart() async throws {
        let text = sample()
        let url = try file(text)
        let loader = try FileTextChunkLoader(fileURL: url, encodingOverride: .utf8, chunkSize: 1024)
        defer { Task { await loader.close() } }
        let window = try await TextDisplayWindow.read(loader: loader, reflow: .removeBreaks, from: 0, to: 2000, layoutPageStart: 1800)
        XCTAssertEqual(window.sourceByte(atCursor: window.navigableCount), 2000, "the end is exclusive, not the last byte")
        XCTAssertEqual(window.sourceByte(atCursor: window.units.count + 5), 2000)
        XCTAssertEqual(window.sourceByte(atCursor: 10), window.offsets[10])
        XCTAssertLessThan(window.offsets[window.navigableCount - 1], 2000)

        var tracker = TextReadingPositionTracker()
        let cursor = window.sourceByte(atCursor: 300)
        tracker.pin(cursor)
        // The jump opens on the cursor: the pin survives that request, but not another one.
        tracker.request(opensAt: cursor)
        XCTAssertEqual(tracker.cursor, cursor)
        tracker.publish(displayID: 5, awaitsLanding: true)
        // The page holding the cursor lands at its own start, before the cursor.
        XCTAssertEqual(tracker.position(reportedAt: cursor - 120, displayID: 5, userMoved: false, finishesBook: false, saved: cursor, fileSize: 9000), cursor)
        // A relayout that keeps the cursor on screen keeps it saved.
        XCTAssertEqual(tracker.position(reportedAt: cursor - 40, displayID: 5, userMoved: false, finishesBook: false, saved: cursor, fileSize: 9000), cursor)
        // Reading on past it (a turn, speech or auto-scroll moving on) saves the page as usual.
        XCTAssertEqual(tracker.position(reportedAt: cursor + 500, displayID: 5, userMoved: false, finishesBook: false, saved: cursor, fileSize: 9000), cursor + 500)
        XCTAssertNil(tracker.cursor)

        tracker.pin(cursor)
        tracker.request(opensAt: cursor + 1)
        XCTAssertNil(tracker.cursor, "another destination drops the cursor")
        tracker.pin(cursor)
        XCTAssertEqual(tracker.position(reportedAt: cursor - 120, displayID: 5, userMoved: true, finishesBook: false, saved: cursor, fileSize: 9000), cursor - 120)
        XCTAssertNil(tracker.cursor, "a turn back by the reader moves the position")
    }

    /// Fast reading that stops halfway through the book's final page lands there with the final
    /// line on screen: the cursor stays saved (not the end of the book) and is where reading
    /// resumes, until the reader moves on.
    func testRSVPExitOnTheFinalPageIsNotTheEndOfTheBook() {
        var tracker = TextReadingPositionTracker()
        tracker.publish(displayID: 1, awaitsLanding: false)
        tracker.pin(950)
        tracker.request(opensAt: 950)
        tracker.publish(displayID: 2, awaitsLanding: true)
        XCTAssertNil(tracker.confirmedCursor(shownStart: 900, in: 0...1000), "not before the landing")
        XCTAssertEqual(tracker.position(reportedAt: 900, displayID: 2, userMoved: false, finishesBook: true, saved: 950, fileSize: 1000), 950)
        // A later passive report of the fully visible final page (a relayout) keeps it too.
        XCTAssertEqual(tracker.position(reportedAt: 880, displayID: 2, userMoved: false, finishesBook: true, saved: 950, fileSize: 1000), 950)
        // Reopening fast reading starts at the cursor, not the page start.
        XCTAssertEqual(tracker.confirmedCursor(shownStart: 880, in: 0...1000), 950)
        XCTAssertNil(tracker.confirmedCursor(shownStart: 960, in: 0...1000))
        XCTAssertNil(tracker.confirmedCursor(shownStart: 880, in: 1001...2000))
        // The reader's own move finishes the book.
        XCTAssertEqual(tracker.position(reportedAt: 880, displayID: 2, userMoved: true, finishesBook: true, saved: 950, fileSize: 1000), 1000)
        XCTAssertNil(tracker.confirmedCursor(shownStart: 880, in: 0...1000))

        // Fast reading that read to the end saves the end of the book, and it stays.
        tracker.pin(1000)
        XCTAssertEqual(tracker.position(reportedAt: 900, displayID: 2, userMoved: false, finishesBook: true, saved: 1000, fileSize: 1000), 1000)
    }
}
