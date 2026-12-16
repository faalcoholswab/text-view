import Foundation
import XCTest
@testable import ReaderCore

final class SharedEcosystemSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    func testVaultCandidateIsNotEncodedAndPublicRecentBookWins() throws {
        let older = book("Older", age: 60)
        let recent = book("Public", age: 30)
        let vault = book("Private title", age: 0, vault: true)
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: [vault, older, recent].map {
                .init(book: $0, progress: ReadingProgress(bookID: $0.id, byteOffset: 3, fraction: 0.3, updatedAt: $0.lastOpenedAt!))
            }, publicActivity: .init(todaySeconds: 450, streakDays: 2), dailyGoalMinutes: 15,
            generatedAt: now, thumbnailBookID: vault.id
        )
        let data = try SharedEcosystemStore.encode(snapshot)
        let disk = try SharedEcosystemStore.decode(data)
        XCTAssertEqual(disk.currentBook?.id, recent.id)
        XCTAssertEqual(disk.currentBook?.author, "Author")
        XCTAssertEqual(disk.currentBook?.progress, 0.3)
        XCTAssertNil(disk.currentBook?.coverThumbnailFileName)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Private title"))
        XCTAssertEqual(disk.todayReadingMinutes, 7)
        XCTAssertEqual(disk.goalProgress, 0.5)
        XCTAssertEqual(disk.streakDays, 2)
        XCTAssertEqual(disk.generatedAt, now)
    }

    func testBookRemovedFromRecentsDoesNotOutrankOpenedBook() {
        let opened = book("Opened", age: 600)
        var removed = book("Removed", age: 0)
        removed.lastOpenedAt = nil
        let candidates: [SharedEcosystemSnapshot.Candidate] = [
            .init(book: opened, progress: nil),
            .init(book: removed, progress: ReadingProgress(bookID: removed.id, byteOffset: 3, fraction: 0.4, updatedAt: now))
        ]
        XCTAssertEqual(SharedEcosystemSnapshot.Candidate.mostRecentPublic(in: candidates)?.book.id, opened.id)
        XCTAssertEqual(SharedEcosystemSnapshot.Candidate.mostRecentPublic(in: [candidates[1]])?.book.id, removed.id)
    }

    func testVaultOnlyHasNoCurrentBook() {
        let vault = book("Private", age: 0, vault: true)
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: [.init(book: vault, progress: nil)], publicActivity: .init(),
            dailyGoalMinutes: 20, thumbnailBookID: vault.id
        )
        XCTAssertNil(snapshot.currentBook)
    }

    func testWidgetReadsPublishedV1StatsWithoutACurrentBook() throws {
        let data = Data("""
        {"version":1,"todayReadingMinutes":12,"streakDays":3,"dailyGoalMinutes":24,"goalProgress":0.5,"generatedAt":0}
        """.utf8)
        let snapshot = try SharedEcosystemStore.decode(data)
        XCTAssertNil(snapshot.currentBook)
        XCTAssertEqual(snapshot.todayReadingMinutes, 12)
        XCTAssertEqual(snapshot.goalProgress, 0.5)
    }

    func testStoreRejectsUnsupportedVersionAndUnsafeCoverPath() throws {
        let publicBook = book("Public", age: 0)
        let original = SharedEcosystemSnapshot.build(
            candidates: [.init(book: publicBook, progress: nil)], publicActivity: .init(),
            dailyGoalMinutes: 20, thumbnailBookID: publicBook.id
        )
        let data = try SharedEcosystemStore.encode(original)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["version"] = 99
        XCTAssertThrowsError(try SharedEcosystemStore.decode(JSONSerialization.data(withJSONObject: json)))
        json["version"] = 1
        var currentBook = try XCTUnwrap(json["currentBook"] as? [String: Any])
        currentBook["coverThumbnailFileName"] = "../vault.jpg"
        json["currentBook"] = currentBook
        XCTAssertThrowsError(try SharedEcosystemStore.decode(JSONSerialization.data(withJSONObject: json)))
    }

    func testPublicMinutesAndStreakDoNotCountVaultOrRestoredTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var stats = CloudReadingStatsState()
        let yesterday = now.addingTimeInterval(-86_400)
        let twoDaysAgo = now.addingTimeInterval(-172_800)
        stats.recordLocal(seconds: 180, endingAt: now, calendar: calendar, isPrivate: false)
        stats.recordLocal(seconds: 300, endingAt: now, calendar: calendar, isPrivate: true)
        stats.recordLocal(seconds: 120, endingAt: yesterday, calendar: calendar, isPrivate: true)
        stats.recordLocal(seconds: 120, endingAt: twoDaysAgo, calendar: calendar, isPrivate: false)
        XCTAssertEqual(EcosystemReadingActivity(publicTimeIn: stats, now: now, calendar: calendar),
                       .init(todaySeconds: 180, streakDays: 1))
        stats.restore(stats.local)
        XCTAssertEqual(EcosystemReadingActivity(publicTimeIn: stats, now: now, calendar: calendar), .init())
    }

    func testFallBackDayReportsAllTwentyFiveHours() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let noon = try XCTUnwrap(newYork.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12)))
        let day = try XCTUnwrap(newYork.dateInterval(of: .day, for: noon))
        var stats = CloudReadingStatsState()
        var elapsed: TimeInterval = 0
        while elapsed < day.duration {
            let session = min(ReadingStats.maxSessionSeconds, day.duration - elapsed)
            elapsed += session
            stats.recordLocal(seconds: session, endingAt: day.start.addingTimeInterval(elapsed), calendar: newYork, isPrivate: false)
        }
        let activity = EcosystemReadingActivity(publicTimeIn: stats, now: noon, calendar: newYork)
        XCTAssertEqual(activity.todaySeconds, 90_000)
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: [], publicActivity: activity, dailyGoalMinutes: 30, generatedAt: noon
        )
        XCTAssertEqual(try SharedEcosystemStore.decode(SharedEcosystemStore.encode(snapshot)).todayReadingMinutes, 1_500)
    }

    func testVaultMoveRevokesOnlyTheAffectedCoverAndItsPublishedSnapshot() {
        let moving = book("Moving", age: 0)
        let other = book("Other", age: 0)
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: [.init(book: moving, progress: nil)], publicActivity: .init(),
            dailyGoalMinutes: 20, generatedAt: now, thumbnailBookID: moving.id
        )
        let blocked = Set([moving.id])
        let plan = EcosystemPublicationPlan.Revocation(moving: blocked, published: snapshot)
        XCTAssertTrue(plan.removeSnapshot)
        XCTAssertEqual(plan.thumbnailFileNames, ["\(moving.id.uuidString).jpg"])
        XCTAssertFalse(EcosystemPublicationPlan.mayPublish(snapshot, blockedBooks: blocked))
        XCTAssertTrue(EcosystemPublicationPlan.mayPublish(snapshot, blockedBooks: []))

        let otherSnapshot = SharedEcosystemSnapshot.build(
            candidates: [.init(book: other, progress: nil)], publicActivity: .init(),
            dailyGoalMinutes: 20, generatedAt: now, thumbnailBookID: other.id
        )
        XCTAssertFalse(EcosystemPublicationPlan.Revocation(moving: blocked, published: otherSnapshot).removeSnapshot)
        XCTAssertTrue(EcosystemPublicationPlan.Revocation(moving: blocked, published: nil).removeSnapshot)
    }

    func testWidgetAtLocalMidnightClearsDailyStatsButKeepsYesterdayStreak() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let before = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 23, minute: 59)))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 2)))
        let dayAfter = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3)))
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: [], publicActivity: .init(todaySeconds: 600, streakDays: 4),
            dailyGoalMinutes: 20, generatedAt: before
        )
        let today = WidgetDayStats(snapshot: snapshot, at: before, calendar: calendar)
        XCTAssertTrue(today.hasTodayStats)
        XCTAssertEqual(today.streak, 4)
        XCTAssertEqual(WidgetDayStats.nextRefresh(after: before, calendar: calendar), midnight)
        let yesterday = WidgetDayStats(snapshot: snapshot, at: midnight, calendar: calendar)
        XCTAssertFalse(yesterday.hasTodayStats)
        XCTAssertEqual(yesterday.streak, 4)
        XCTAssertEqual(WidgetDayStats(snapshot: snapshot, at: dayAfter, calendar: calendar).streak, 0)
        XCTAssertNil(WidgetDayStats(snapshot: nil, at: before, calendar: calendar).streak)
    }

    func testWidgetDoesNotCarryAStreakThroughAnUnreadDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let snapshot = SharedEcosystemSnapshot.build(
            candidates: [], publicActivity: .init(todaySeconds: 0, streakDays: 4),
            dailyGoalMinutes: 20, generatedAt: now
        )
        let tomorrow = now.addingTimeInterval(86_400)
        XCTAssertEqual(WidgetDayStats(snapshot: snapshot, at: tomorrow, calendar: calendar).streak, 0)
    }

    private func book(_ title: String, age: TimeInterval, vault: Bool = false) -> Book {
        Book(title: title, format: .epub, relativePath: "book.epub", fileSizeBytes: 10,
             lastOpenedAt: now.addingTimeInterval(-age), author: "Author", isSecretVault: vault)
    }
}
