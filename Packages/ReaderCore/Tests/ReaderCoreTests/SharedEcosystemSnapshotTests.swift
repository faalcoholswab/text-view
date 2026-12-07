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

    private func book(_ title: String, age: TimeInterval, vault: Bool = false) -> Book {
        Book(title: title, format: .epub, relativePath: "book.epub", fileSizeBytes: 10,
             lastOpenedAt: now.addingTimeInterval(-age), author: "Author", isSecretVault: vault)
    }
}
