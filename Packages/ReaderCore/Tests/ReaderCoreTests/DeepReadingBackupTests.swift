import Foundation
import ReaderCore
import XCTest

final class DeepReadingBackupTests: XCTestCase {
    func testReadingHistoryWithMissingOrUnknownProvenanceDecodesConservatively() throws {
        let base = LibraryBackupSnapshot(
            exportedAt: Date(timeIntervalSince1970: 0), books: [], viewerSettings: .init(), readingStats: ReadingStats()
        )
        let data = try base.encodedJSON()
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: data)
        XCTAssertNotNil(decoded.readingStats)
        XCTAssertNil(decoded.readingStatsProvenance)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["readingStatsProvenance"] = "futureKind"
        let future = try LibraryBackupSnapshot.decode(fromJSON: JSONSerialization.data(withJSONObject: json))
        XCTAssertNotNil(future.readingStats)
        XCTAssertNil(future.readingStatsProvenance)
    }

    func testLockedRemappingKeepsOnlyPublicMatchesAcrossDailyAndCompactedHistory() throws {
        let archivedMatch = UUID()
        let dailyMatch = UUID()
        let unmatched = UUID()
        let otherUnmatched = UUID()
        let archivedDestination = UUID()
        let dailyDestination = UUID()
        let json = """
        {"version":1,
         "archive":{"through":{"year":2024,"month":3,"day":1},"seconds":900,
                    "finishedBookIDs":["\(archivedMatch)","\(unmatched)"]},
         "logs":[{"day":{"year":2024,"month":3,"day":2},"seconds":60,
                  "finishedBookIDs":["\(dailyMatch)","\(otherUnmatched)"]}]}
        """
        let source = try JSONDecoder().decode(ReadingStats.self, from: Data(json.utf8))
        let remapped = source.remappingFinishedBooks(
            [archivedMatch: archivedDestination, dailyMatch: dailyDestination], keepingOnlyMapped: true
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 2)))
        XCTAssertEqual(remapped.logs.first?.finishedBookIDs, [dailyDestination])
        let summary = remapped.summary(now: date, calendar: calendar)
        XCTAssertEqual(summary.totalSeconds, 960)
        XCTAssertEqual(summary.finishedBookCount, 2)
        XCTAssertEqual(remapped.excludingFinishedBooks([archivedDestination])
            .summary(now: date, calendar: calendar).finishedBookCount, 1)
    }

    func testOldV1JSONDecodesAndSupplementalKeysStayAbsentWhenReencoded() throws {
        let id = UUID()
        let data = Data("""
            {"version":1,"exportedAt":"2024-03-04T03:04:05Z",
             "viewerSettings":{"theme":"dark","reader":{}},
             "books":[{"bookID":"\(id.uuidString)","title":"Old","fileSizeBytes":12,"bookmarks":[]}]}
            """.utf8)
        let snapshot = try LibraryBackupSnapshot.decode(fromJSON: data)
        XCTAssertEqual(snapshot.version, 1)
        XCTAssertEqual(snapshot.books.first?.bookID, id)
        XCTAssertEqual(snapshot.viewerSettings.theme, .dark)
        XCTAssertNil(snapshot.books.first?.archiveFilePath)
        XCTAssertNil(snapshot.readingStats)
        XCTAssertNil(snapshot.readingStatsProvenance)
        XCTAssertNil(snapshot.customThemePresets)
        let reencoded = try snapshot.encodedJSON()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        let books = try XCTUnwrap(object["books"] as? [[String: Any]])
        XCTAssertNil(books[0]["archiveFilePath"])
        XCTAssertNil(object["readingStats"])
        XCTAssertNil(object["readingStatsProvenance"])
        XCTAssertNil(object["customThemePresets"])
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: reencoded), snapshot)
    }

    func testV1FullArchiveRoundTripPreservesReadingStatsPresetsAndFilePath() throws {
        struct OlderV1Reader: Decodable {
            struct Entry: Decodable { let bookID: UUID; let title: String }
            struct Settings: Decodable { let theme: String }
            let version: Int
            let books: [Entry]
            let viewerSettings: Settings
        }

        let id = UUID()
        let date = Date(timeIntervalSinceReferenceDate: 123_456.123456789)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var stats = ReadingStats()
        stats.record(seconds: 82.5, endingAt: date, calendar: calendar)
        stats.markFinished(bookID: id, at: date, calendar: calendar)
        let saved = CustomThemePreset(name: "Night", colors: .default, createdAt: date)
        let snapshot = LibraryBackupSnapshot(
            exportedAt: date,
            books: [.init(bookID: id, title: "Archive title", fileSizeBytes: 246, preferredEncodingID: nil,
                          progress: nil, bookmarks: [], format: .epub, archiveFilePath: "books/책.epub")],
            viewerSettings: .init(theme: .dark, customThemePresets: [saved]),
            readingStats: stats, customThemePresets: [], readingStatsProvenance: .publicOnly
        )
        let data = try snapshot.encodedJSON()
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.customThemePresets, [])
        let older = try JSONDecoder().decode(OlderV1Reader.self, from: data)
        XCTAssertEqual(older.version, 1)
        XCTAssertEqual(older.books.first?.bookID, id)
        XCTAssertEqual(older.books.first?.title, "Archive title")
        XCTAssertEqual(older.viewerSettings.theme, "dark")

        var withStandalonePresets = snapshot
        withStandalonePresets.customThemePresets = [saved]
        XCTAssertEqual(
            try LibraryBackupSnapshot.decode(fromJSON: withStandalonePresets.encodedJSON()), withStandalonePresets
        )
    }
}
