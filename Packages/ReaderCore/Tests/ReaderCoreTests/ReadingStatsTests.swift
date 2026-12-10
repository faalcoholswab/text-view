import Foundation
import ReaderCore
import XCTest

final class ReadingStatsTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }()

    func testSummaryAggregatesTodayAndThePreviousSixDays() {
        var stats = ReadingStats()
        let today = date(2026, 9, 10)
        stats.record(seconds: 25, endingAt: today, calendar: calendar)
        stats.record(seconds: 150, endingAt: date(2026, 9, 3), calendar: calendar)
        stats.record(seconds: 120, endingAt: date(2026, 9, 4), calendar: calendar)
        stats.record(seconds: 40, endingAt: date(2026, 9, 9), calendar: calendar)
        stats.record(seconds: 20, endingAt: date(2026, 9, 9), calendar: calendar)

        let summary = stats.summary(now: today, calendar: calendar)
        XCTAssertEqual(summary.todaySeconds, 25)
        XCTAssertEqual(summary.last7DaysSeconds, 205)
        XCTAssertEqual(summary.totalSeconds, 355)
        XCTAssertEqual(stats.logs.map(\.day.key), ["2026-09-03", "2026-09-04", "2026-09-09", "2026-09-10"])
    }

    func testFinishingKeepsTheFirstRecordedDateEvenWhenCalledAgainWithAnEarlierDate() {
        var stats = ReadingStats()
        let first = UUID()
        let second = UUID()
        let today = date(2026, 9, 10)
        stats.markFinished(bookID: first, at: date(2026, 9, 9), calendar: calendar)
        stats.markFinished(bookID: first, at: date(2026, 9, 4), calendar: calendar)
        stats.markFinished(bookID: first, at: today, calendar: calendar)
        stats.markFinished(bookID: second, at: today, calendar: calendar)

        XCTAssertEqual(stats.logs.map(\.day.key), ["2026-09-09", "2026-09-10"])
        XCTAssertEqual(stats.logs.map(\.finishedBookIDs), [[first], [second]])
        XCTAssertEqual(stats.summary(now: today, calendar: calendar).finishedBookCount, 2)
    }

    func testSplitsAtLocalMidnightAndDoesNotCreateAnEmptyDayAtAnExactMidnight() {
        var stats = ReadingStats()
        stats.record(seconds: 60, endingAt: date(2026, 1, 1, hour: 0), calendar: calendar)
        XCTAssertEqual(stats.logs.map(\.day.key), ["2025-12-31"])
        stats.record(seconds: 300, endingAt: date(2026, 1, 1, hour: 0, minute: 2), calendar: calendar)

        XCTAssertEqual(stats.logs.map(\.day.key), ["2025-12-31", "2026-01-01"])
        XCTAssertEqual(stats.logs.map(\.seconds), [240, 120])
    }

    func testMidnightSplitUsesElapsedTimeAcrossDaylightSavingChange() {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        let end = newYork.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 4))!
        var stats = ReadingStats()
        stats.record(seconds: 14_400, endingAt: end, calendar: newYork)

        XCTAssertEqual(stats.logs.map(\.day.key), ["2026-03-07", "2026-03-08"])
        XCTAssertEqual(stats.logs.map(\.seconds), [3_600, 10_800])
    }

    func testFallBackDayKeepsItsTwentyFifthHourThroughReloadAndCloudMerge() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let noon = try XCTUnwrap(newYork.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12)))
        let day = try XCTUnwrap(newYork.dateInterval(of: .day, for: noon))
        XCTAssertEqual(day.duration, 90_000)
        var owner = CloudReadingStatsState()
        var elapsed: TimeInterval = 0
        while elapsed < day.duration {
            let session = min(ReadingStats.maxSessionSeconds, day.duration - elapsed)
            elapsed += session
            owner.recordLocal(seconds: session, endingAt: day.start.addingTimeInterval(elapsed), calendar: newYork, isPrivate: false)
        }
        let key = "2026-11-01"
        XCTAssertEqual(owner.local.logs.map(\.day.key), [key])
        XCTAssertEqual(owner.local.logs.map(\.seconds), [90_000])
        let decoded = try JSONDecoder().decode(ReadingStats.self, from: JSONEncoder().encode(owner.local))
        XCTAssertEqual(decoded.logs.map(\.seconds), [90_000])
        XCTAssertEqual(decoded.summary(now: noon, calendar: newYork).todaySeconds, 90_000)
        owner = try JSONDecoder().decode(CloudReadingStatsState.self, from: JSONEncoder().encode(owner))

        let upload = owner.prepareOwnContribution(deviceID: "A", capturedAt: day.end) { _ in nil }
        XCTAssertEqual(upload.secondsByDay, [key: 90_000])
        let earlier = try CloudSyncEnvelope.make(
            .readingStats, key: "A", payload: CloudReadingStatsContribution(deviceID: "A", secondsByDay: [key: 3_600]),
            updatedAt: day.start, deviceID: "A"
        )
        let latest = try CloudSyncEnvelope.make(.readingStats, key: "A", payload: upload, updatedAt: day.end, deviceID: "A")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        for merged in [CloudSyncConflictResolver.preferred(earlier, latest), CloudSyncConflictResolver.preferred(latest, earlier)] {
            let contribution = try XCTUnwrap(CloudReadingStatsContribution(envelope: merged))
            XCTAssertEqual(contribution.secondsByDay, [key: 90_000])
            var peer = CloudReadingStatsState()
            peer.merge(contribution, localDeviceID: "B")
            peer = try JSONDecoder().decode(CloudReadingStatsState.self, from: JSONEncoder().encode(peer))
            XCTAssertEqual(peer.displayStats(calendar: newYork).logs.map(\.seconds), [90_000])
            XCTAssertEqual(peer.displayStats(calendar: utc).logs.map(\.day.key), [key])
            XCTAssertEqual(peer.displayStats(calendar: utc).logs.map(\.seconds), [90_000])
        }
    }

    func testIgnoresInvalidSessionsAndCapsSessionAndDayIndependently() {
        var stats = ReadingStats()
        let end = date(2026, 1, 1)
        for seconds: Double in [.nan, .infinity, -.infinity, -1, 0] {
            stats.record(seconds: seconds, endingAt: end, calendar: calendar)
        }
        XCTAssertTrue(stats.logs.isEmpty)

        stats.record(seconds: .greatestFiniteMagnitude, endingAt: end, calendar: calendar)
        XCTAssertEqual(stats.logs.map(\.seconds), [14_400])
        for _ in 0..<6 {
            stats.record(seconds: 14_400, endingAt: end, calendar: calendar)
        }
        XCTAssertEqual(stats.logs.map(\.seconds), [86_400])
        XCTAssertEqual(stats.summary(now: end, calendar: calendar).totalSeconds, 86_400)
    }

    func testStreakUsesTheThresholdAndContinuesFromYesterdayUntilThereIsAGap() {
        var stats = ReadingStats()
        for day in [1, 2, 3, 5, 6] {
            stats.record(seconds: 60, endingAt: date(2026, 1, day), calendar: calendar)
        }
        stats.record(seconds: 59.5, endingAt: date(2026, 1, 7), calendar: calendar)

        XCTAssertEqual(stats.summary(now: date(2026, 1, 6), calendar: calendar).currentStreakDays, 2)
        let belowThreshold = stats.summary(now: date(2026, 1, 7), calendar: calendar)
        XCTAssertEqual(belowThreshold.currentStreakDays, 2)
        XCTAssertEqual(belowThreshold.longestStreakDays, 3)
        let afterGap = stats.summary(now: date(2026, 1, 8), calendar: calendar)
        XCTAssertEqual(afterGap.currentStreakDays, 0)
        XCTAssertEqual(afterGap.longestStreakDays, 3)
    }

    func testFutureLogsDoNotChangeCurrentOrLongestStreak() {
        var stats = ReadingStats()
        stats.record(seconds: 60, endingAt: date(2026, 1, 1), calendar: calendar)
        stats.record(seconds: 60, endingAt: date(2026, 1, 2), calendar: calendar)
        for day in 4...8 {
            stats.record(seconds: 60, endingAt: date(2026, 1, day), calendar: calendar)
        }

        let summary = stats.summary(now: date(2026, 1, 3), calendar: calendar)
        XCTAssertEqual(summary.todaySeconds, 0)
        XCTAssertEqual(summary.last7DaysSeconds, 120)
        XCTAssertEqual(summary.currentStreakDays, 2)
        XCTAssertEqual(summary.longestStreakDays, 2)
    }

    func testStreakContinuesAcrossYearBoundaryButFinishAloneDoesNotExtendIt() {
        var stats = ReadingStats()
        stats.record(seconds: 90, endingAt: date(2025, 12, 31), calendar: calendar)
        stats.record(seconds: 90, endingAt: date(2026, 1, 1), calendar: calendar)
        let finish = date(2026, 1, 2)
        stats.markFinished(bookID: UUID(), at: finish, calendar: calendar)

        XCTAssertEqual(stats.summary(now: finish, calendar: calendar).currentStreakDays, 2)
        XCTAssertEqual(stats.summary(now: date(2026, 1, 3), calendar: calendar).currentStreakDays, 0)
    }

    func testVersionOneReadingStatsFileDecodesWithoutGoalOrIdleFields() throws {
        let book = "00000000-0000-0000-0000-000000000001"
        let data = Data("""
        {"version":1,
         "logs":[{"day":{"year":2026,"month":1,"day":2},"seconds":95.5,"finishedBookIDs":["\(book)"]}],
         "archive":{"through":{"year":2026,"month":1,"day":1},"seconds":150,"finishedBookIDs":[],
                    "lastStreakDay":{"year":2026,"month":1,"day":1},"tailStreakDays":1,"longestStreakDays":1}}
        """.utf8)
        let stats = try JSONDecoder().decode(ReadingStats.self, from: data)
        let summary = stats.summary(now: date(2026, 1, 2), calendar: calendar)
        XCTAssertEqual(stats.version, 1)
        XCTAssertEqual(summary.todaySeconds, 95.5)
        XCTAssertEqual(summary.totalSeconds, 245.5)
        XCTAssertEqual(summary.finishedBookCount, 1)
        XCTAssertEqual(summary.currentStreakDays, 2)
        XCTAssertEqual(try JSONDecoder().decode(ReadingStats.self, from: JSONEncoder().encode(stats)), stats)
    }

    func testIdleTimeIsCappedEvenWhenCheckpointIsLateAndNextTouchResumes() {
        var tracker = ReadingIdleTracker()
        _ = tracker.interact(at: 100)
        _ = tracker.setActive(true, at: 100)
        XCTAssertEqual(tracker.checkpoint(at: 160)?.seconds, 60)
        let expired = tracker.checkpoint(at: 320)
        XCTAssertEqual(expired?.seconds, 60)
        XCTAssertEqual(expired?.endUptime, 220)
        XCTAssertNil(tracker.checkpoint(at: 400))
        XCTAssertNil(tracker.interact(at: 410))
        XCTAssertEqual(tracker.checkpoint(at: 445)?.seconds, 35)
    }

    func testInteractionExtendsTheDeadlineWithoutIncludingObstructedTime() {
        var tracker = ReadingIdleTracker()
        _ = tracker.interact(at: 0)
        _ = tracker.setActive(true, at: 0)
        XCTAssertNil(tracker.interact(at: 110))
        XCTAssertEqual(tracker.setActive(false, at: 200)?.seconds, 200)
        XCTAssertNil(tracker.setActive(true, at: 400))
        XCTAssertNil(tracker.checkpoint(at: 420))
        XCTAssertNil(tracker.interact(at: 430))
        XCTAssertEqual(tracker.setActive(false, at: 440)?.seconds, 10)
    }

    func testFirstInteractionAfterAnUncheckedDeadlineDoesNotBackfillIdleTime() {
        var tracker = ReadingIdleTracker()
        _ = tracker.interact(at: 0)
        _ = tracker.setActive(true, at: 1)
        let expired = tracker.interact(at: 300)
        XCTAssertEqual(expired?.seconds, 119)
        XCTAssertEqual(expired?.endUptime, 120)
        XCTAssertEqual(tracker.checkpoint(at: 301)?.seconds, 1)
    }

    func testPruningPreservesACompletedHistoricalStreakAndBookCountAcrossReload() throws {
        var stats = ReadingStats()
        let start = date(2010, 1, 1)
        let book = UUID()
        stats.markFinished(bookID: book, at: start, calendar: calendar)
        for offset in 0..<5 {
            stats.record(seconds: 60, endingAt: addingDays(offset, to: start), calendar: calendar)
        }
        let end = addingDays(3_705, to: start)
        for offset in 6...3_705 {
            stats.record(seconds: 1, endingAt: addingDays(offset, to: start), calendar: calendar)
        }
        XCTAssertLessThan(stats.logs.count, 3_705)
        XCTAssertNotEqual(stats.logs.first?.day, ReadingDay(date: start, calendar: calendar))

        var restored = try JSONDecoder().decode(ReadingStats.self, from: JSONEncoder().encode(stats))
        XCTAssertEqual(restored, stats)
        restored.markFinished(bookID: book, at: end, calendar: calendar)
        let summary = restored.summary(now: end, calendar: calendar)
        XCTAssertEqual(summary.totalSeconds, 4_000)
        XCTAssertEqual(summary.finishedBookCount, 1)
        XCTAssertEqual(summary.currentStreakDays, 0)
        XCTAssertEqual(summary.longestStreakDays, 5)

        restored.resetAll()
        XCTAssertEqual(restored, ReadingStats())
    }

    func testActiveStreakCanCrossTheArchiveBoundary() {
        var stats = ReadingStats()
        let start = date(2010, 1, 1)
        for offset in 0..<3_700 {
            stats.record(seconds: 60, endingAt: addingDays(offset, to: start), calendar: calendar)
        }
        XCTAssertLessThan(stats.logs.count, 3_700)

        let summary = stats.summary(now: addingDays(3_700, to: start), calendar: calendar)
        XCTAssertEqual(summary.currentStreakDays, 3_700)
        XCTAssertEqual(summary.longestStreakDays, 3_700)
    }

    func testLenientDecodingNormalizesValuesAndMergesUnsortedLogs() throws {
        let first = "00000000-0000-0000-0000-000000000001"
        let second = "00000000-0000-0000-0000-000000000002"
        let json = """
        {"version":999,"future":{"unrecognized":true},"archive":"invalid","logs":[
          {"day":{"year":2026,"month":1,"day":5},"seconds":"NaN"},
          {"day":{"year":2026,"month":1,"day":2},"seconds":85000,"finishedBookIDs":[false,"\(first)","\(first)"]},
          20,{"day":{"year":2026,"month":1,"day":-10},"seconds":900},
          {"day":{"year":2026,"month":1,"day":2},"seconds":2000,"finishedBookIDs":["\(second)"]},
          {"day":{"year":2026,"month":1,"day":3},"seconds":-10,"finishedBookIDs":["\(first)","invalid"]},
          {"day":{"year":2026,"month":1,"day":4}},
          {"day":{"year":2026,"month":1,"day":6},"seconds":1e100}
        ]}
        """
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        let stats = try decoder.decode(ReadingStats.self, from: Data(json.utf8))

        XCTAssertEqual(stats.logs.map(\.day.key), [
            "2026-01-02", "2026-01-03", "2026-01-04", "2026-01-05", "2026-01-06",
        ])
        XCTAssertEqual(stats.logs.map(\.seconds), [87_000, 0, 0, 0, 90_000])
        XCTAssertEqual(stats.logs.map(\.finishedBookIDs), [[UUID(uuidString: first)!, UUID(uuidString: second)!], [], [], [], []])
        let encoded = try JSONEncoder().encode(stats)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(stats.version, ReadingStats.currentVersion)
        XCTAssertEqual(try JSONDecoder().decode(ReadingStats.self, from: encoded), stats)
    }

    func testLenientDecodingDefaultsMissingOrWrongTypedTopLevelFields() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(ReadingStats.self, from: Data("{}".utf8)), ReadingStats())
        let wrongTypes = Data(#"{"version":{},"logs":false,"archive":[]}"#.utf8)
        XCTAssertEqual(try decoder.decode(ReadingStats.self, from: wrongTypes), ReadingStats())
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func addingDays(_ days: Int, to date: Date) -> Date {
        calendar.date(byAdding: .day, value: days, to: date)!
    }
}
