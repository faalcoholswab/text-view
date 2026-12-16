import Foundation
import ReaderCore
import XCTest

final class LibraryBackupSnapshotTests: XCTestCase {
    func testJSONRoundTripPreservesRestoreMetadataAndUsesISO8601() throws {
        let date = Date(timeIntervalSince1970: 0)
        let bookID = UUID()
        let entry = LibraryBackupSnapshot.BookEntry(
            bookID: bookID, title: "서재", fileSizeBytes: 100, preferredEncodingID: "cp949",
            progress: ReadingProgress(bookID: bookID, byteOffset: 30, fraction: 0.3, updatedAt: date),
            bookmarks: [Bookmark(bookID: bookID, byteOffset: 30, previewText: "미리 보기", createdAt: date)]
        )
        let snapshot = LibraryBackupSnapshot(exportedAt: date, books: [entry], viewerSettings: .init(theme: .dark))

        let data = try snapshot.encodedJSON()
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: data), snapshot)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\n  \"books\""))
        XCTAssertTrue(json.contains("\"1970-01-01T00:00:00.000000000Z\""))
        let books = try XCTUnwrap(json.range(of: "\n  \"books\""))
        let version = try XCTUnwrap(json.range(of: "\n  \"version\""))
        XCTAssertLessThan(books.lowerBound, version.lowerBound)
    }

    func testFractionalTimestampsRoundTripWithoutLosingSubMilliseconds() throws {
        let date = Date(timeIntervalSinceReferenceDate: 123_456.123456789)
        let id = UUID()
        let book = LibraryBackupSnapshot.BookEntry(
            bookID: id, title: "서재", fileSizeBytes: 30, preferredEncodingID: nil,
            progress: ReadingProgress(bookID: id, byteOffset: 3, fraction: 0.1, updatedAt: date),
            bookmarks: [Bookmark(bookID: id, byteOffset: 3, previewText: "책갈피", createdAt: date)]
        )
        let snapshot = LibraryBackupSnapshot(exportedAt: date, books: [book], viewerSettings: .init())
        let data = try snapshot.encodedJSON()
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(".123456789Z"))
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: data)
        let progress = try XCTUnwrap(decoded.books.first?.progress)
        let bookmark = try XCTUnwrap(decoded.books.first?.bookmarks.first)
        for actual in [decoded.exportedAt, progress.updatedAt, bookmark.createdAt] {
            XCTAssertEqual(actual.timeIntervalSinceReferenceDate, date.timeIntervalSinceReferenceDate, accuracy: 0.000000001)
        }
    }

    func testBookEntryKeepsFormatAndTreatsStageOneEntriesAsText() throws {
        let date = Date(timeIntervalSince1970: 0)
        let id = UUID()
        let comic = LibraryBackupSnapshot.BookEntry(
            bookID: id, title: "만화", fileSizeBytes: 4_000, preferredEncodingID: nil,
            progress: ReadingProgress(bookID: id, pageIndex: 2, pageCount: 8, updatedAt: date),
            bookmarks: [Bookmark(bookID: id, pageIndex: 5, previewText: "6쪽", createdAt: date)],
            format: .comicArchive
        )
        let snapshot = LibraryBackupSnapshot(exportedAt: date, books: [comic], viewerSettings: .init())
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: snapshot.encodedJSON())
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.books.first?.format, .comicArchive)

        let stageOne = Data("""
            {"version":1,"exportedAt":"1970-01-01T00:00:00Z","viewerSettings":{},
             "books":[{"bookID":"\(id.uuidString)","title":"텍스트","fileSizeBytes":10,"bookmarks":[]}]}
            """.utf8)
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: stageOne).books.first?.format, .plainText)
    }

    func testDecodesLegacySecondOnlyTimestamp() throws {
        let data = Data(#"{"version":1,"exportedAt":"1970-01-01T00:00:00Z","books":[],"viewerSettings":{}}"#.utf8)
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: data)
        XCTAssertEqual(decoded.exportedAt, Date(timeIntervalSince1970: 0))
    }

    func testBackupAcceptsUTF8BOMButRejectsInvalidUTF8Key() throws {
        let bom = Data([0xEF, 0xBB, 0xBF])
        var data = bom + Data(#"{"version":1,"exportedAt":"1970-01-01T00:00:00Z","books":[],"viewerSettings":{}}"#.utf8)
        XCTAssertNoThrow(try LibraryBackupSnapshot.decode(fromJSON: data))
        data.insert(contentsOf: [0x22, 0xFF, 0x22, 0x3A, 0x31, 0x2C], at: bom.count + 1)
        XCTAssertThrowsError(try LibraryBackupSnapshot.decode(fromJSON: data)) {
            XCTAssertEqual($0 as? LibraryBackupSnapshot.BackupError, .malformed)
        }
    }

    func testRejectsFutureVersionBeforeReadingItsPayload() {
        let next = LibraryBackupSnapshot.currentVersion + 1
        let bytes = Data("{\"version\":\(next),\"futureSchema\":true}".utf8)
        XCTAssertThrowsError(try LibraryBackupSnapshot.decode(fromJSON: bytes)) { error in
            XCTAssertEqual(error as? LibraryBackupSnapshot.BackupError, .unsupportedVersion(next))
        }
    }

    func testRejectsNonJSONAndMalformedCurrentPayload() {
        for input in ["not a backup", "{}", "{\"version\":1,\"books\":{}}"] {
            XCTAssertThrowsError(try LibraryBackupSnapshot.decode(fromJSON: Data(input.utf8))) { error in
                XCTAssertEqual(error as? LibraryBackupSnapshot.BackupError, .malformed)
            }
        }
    }
}
