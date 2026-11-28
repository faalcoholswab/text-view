import Foundation
import ReaderCore
import XCTest

final class LibraryOrganizationTests: XCTestCase {
    private let bookID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private let date = Date(timeIntervalSinceReferenceDate: 720_000_000)

    // MARK: Book

    func testVersionOneBookJSONDecodesWithOrganizationDefaults() throws {
        let json = Data("""
            {"id":"\(bookID.uuidString)","title":"첫 번째 책","format":"epub","relativePath":"Library/a.epub",
             "fileSizeBytes":168,"preferredEncodingID":"cp949","addedAt":720000000,"lastOpenedAt":720000100}
            """.utf8)
        let book = try JSONDecoder().decode(Book.self, from: json)
        XCTAssertEqual(book, Book(
            id: bookID, title: "첫 번째 책", format: .epub, relativePath: "Library/a.epub", fileSizeBytes: 168,
            preferredEncodingID: "cp949", addedAt: date, lastOpenedAt: date.addingTimeInterval(100)
        ))
        XCTAssertNil(book.contentSHA256)
        XCTAssertNil(book.folderID)
        XCTAssertEqual(book.tagIDs, [])
        XCTAssertNil(book.seriesTitle)
        XCTAssertNil(book.seriesIndex)
        XCTAssertNil(book.author)
        XCTAssertFalse(book.isSecretVault)
        XCTAssertEqual(book.storageMode, .copied)
        XCTAssertNil(book.customVoiceID)

        let minimal = Data("""
            {"id":"\(bookID.uuidString)","title":"t","format":"pdf","relativePath":"Library/a.pdf",
             "fileSizeBytes":1,"addedAt":0}
            """.utf8)
        let decoded = try JSONDecoder().decode(Book.self, from: minimal)
        XCTAssertNil(decoded.preferredEncodingID)
        XCTAssertNil(decoded.lastOpenedAt)
    }

    func testBookRoundTripsEveryField() throws {
        let book = Book(
            id: bookID, title: "레벨업", format: .comicArchive, relativePath: "Library/b.cbz", fileSizeBytes: 9_000,
            preferredEncodingID: nil, addedAt: date, lastOpenedAt: nil,
            contentSHA256: String(repeating: "ab", count: 32), folderID: UUID(), tagIDs: [UUID(), UUID()],
            seriesTitle: "나 혼자만 레벨업", seriesIndex: 12.5, author: "작가", isSecretVault: true,
            storageMode: .linked, customVoiceID: "com.apple.voice.compact.ko-KR.Yuna"
        )
        XCTAssertEqual(try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book)), book)
    }

    func testBookEncodingKeepsVersionOneKeysAndOmitsUnsetOptionals() throws {
        let book = Book(
            id: bookID, title: "책", format: .plainText, relativePath: "Library/c.txt", fileSizeBytes: 10,
            preferredEncodingID: "utf-8", addedAt: date, lastOpenedAt: date
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(book)) as? [String: Any])
        XCTAssertEqual(json["id"] as? String, bookID.uuidString)
        XCTAssertEqual(json["title"] as? String, "책")
        XCTAssertEqual(json["format"] as? String, "plainText")
        XCTAssertEqual(json["relativePath"] as? String, "Library/c.txt")
        XCTAssertEqual(json["fileSizeBytes"] as? Int, 10)
        XCTAssertEqual(json["preferredEncodingID"] as? String, "utf-8")
        XCTAssertEqual(json["addedAt"] as? Double, 720_000_000)
        XCTAssertEqual(json["lastOpenedAt"] as? Double, 720_000_000)
        XCTAssertEqual(json["tagIDs"] as? [String], [])
        XCTAssertEqual(json["isSecretVault"] as? Bool, false)
        XCTAssertEqual(json["storageMode"] as? String, "copied")
        for key in ["contentSHA256", "folderID", "seriesTitle", "seriesIndex", "author", "customVoiceID"] {
            XCTAssertNil(json[key], key)
        }
    }

    func testUnknownStorageModeReadsAsCopied() throws {
        let json = Data("""
            {"id":"\(bookID.uuidString)","title":"t","format":"pdf","relativePath":"Library/a.pdf",
             "fileSizeBytes":1,"addedAt":0,"storageMode":"cloud"}
            """.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Book.self, from: json).storageMode, .copied)
    }

    // MARK: Folders, tags, collections

    func testFolderDefaultsAndRoundTrip() throws {
        let parent = BookFolder(name: "소설 모음", createdAt: date)
        XCTAssertNil(parent.parentID)
        XCTAssertEqual(parent.sortOrder, 0)
        XCTAssertEqual(parent.updatedAt, date)
        let child = BookFolder(
            name: "판타지", parentID: parent.id, sortOrder: 3, createdAt: date, updatedAt: date.addingTimeInterval(5)
        )
        try assertRoundTrip(parent)
        try assertRoundTrip(child)
        XCTAssertEqual(child.parentID, parent.id)
    }

    func testTagNormalizesColorAndRoundTrips() throws {
        XCTAssertEqual(BookTag(name: "읽는 중", colorHex: " fa0 ").colorHex, "#FFAA00")
        XCTAssertNil(BookTag(name: "기본").colorHex)
        XCTAssertNil(BookTag(name: "잘못된 색", colorHex: "red").colorHex)
        var tag = BookTag(name: "완독", colorHex: "#00ff00", createdAt: date)
        XCTAssertEqual(tag.colorHex, "#00FF00")
        tag.colorHex = "nope"
        XCTAssertNil(tag.colorHex)
        tag.colorHex = "123456"
        try assertRoundTrip(tag)

        let decoded = try JSONDecoder().decode(BookTag.self, from: Data("""
            {"id":"\(bookID.uuidString)","name":"x","colorHex":"abc","createdAt":0}
            """.utf8))
        XCTAssertEqual(decoded.colorHex, "#AABBCC")
    }

    func testCollectionKeepsBookOrder() throws {
        let ids = [UUID(), UUID(), UUID()]
        let collection = BookCollection(name: "추천", bookIDs: ids, createdAt: date)
        XCTAssertEqual(collection.updatedAt, date)
        let decoded = try JSONDecoder().decode(BookCollection.self, from: JSONEncoder().encode(collection))
        XCTAssertEqual(decoded.bookIDs, ids)
        XCTAssertEqual(decoded, collection)
    }

    // MARK: Annotations

    func testHighlightColorHasFiveStableCases() {
        XCTAssertEqual(HighlightColor.allCases.map(\.rawValue), ["yellow", "green", "blue", "pink", "purple"])
    }

    func testAnnotationAnchorsRoundTripWithTypeTag() throws {
        let anchors: [(AnnotationAnchor, String)] = [
            (.textByteRange(start: 10, end: 42), "text"),
            (.epubChapter(chapterIndex: 3, startOffset: 120, endOffset: 160), "epub"),
            (.pdfPage(pageIndex: 7, snippet: "선택한 문장"), "pdf"),
        ]
        for (anchor, type) in anchors {
            try assertRoundTrip(anchor)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor)) as? [String: Any])
            XCTAssertEqual(json["type"] as? String, type)
        }
        let text = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(AnnotationAnchor.textByteRange(start: 1, end: 2))
        ) as? [String: Any])
        XCTAssertEqual(text["start"] as? Int, 1)
        XCTAssertEqual(text["end"] as? Int, 2)
    }

    func testAnnotationAnchorRejectsUnknownOrIncompleteType() {
        for input in [#"{"type":"audio","start":1}"#, #"{"type":"epub","chapterIndex":1}"#, #"{"start":1,"end":2}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(AnnotationAnchor.self, from: Data(input.utf8)), input)
        }
    }

    func testAnnotationDefaultsAndRoundTrip() throws {
        let highlight = BookAnnotation(
            bookID: bookID, kind: .highlight, anchor: .textByteRange(start: 0, end: 12),
            selectedText: "첫 문장", createdAt: date
        )
        XCTAssertEqual(highlight.color, .yellow)
        XCTAssertNil(highlight.noteText)
        XCTAssertEqual(highlight.updatedAt, date)
        let note = BookAnnotation(
            bookID: bookID, kind: .note, anchor: .pdfPage(pageIndex: 2, snippet: "snippet"),
            selectedText: "snippet", noteText: "메모", color: .purple,
            createdAt: date, updatedAt: date.addingTimeInterval(60)
        )
        try assertRoundTrip(highlight)
        try assertRoundTrip(note)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(note)) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "note")
        XCTAssertEqual(json["color"] as? String, "purple")
    }

    // MARK: Backup

    func testVersionOneBackupFixtureDecodesLosslessly() throws {
        let bookmarkID = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
        let fixture = Data("""
            {
              "books" : [
                {
                  "bookID" : "\(bookID.uuidString)",
                  "bookmarks" : [
                    {
                      "bookID" : "\(bookID.uuidString)",
                      "byteOffset" : 5,
                      "createdAt" : "2024-01-02T03:04:05.250000000Z",
                      "id" : "\(bookmarkID.uuidString)",
                      "previewText" : "6쪽"
                    }
                  ],
                  "fileSizeBytes" : 4000,
                  "format" : "comicArchive",
                  "preferredEncodingID" : "cp949",
                  "progress" : {
                    "bookID" : "\(bookID.uuidString)",
                    "byteOffset" : 3,
                    "fraction" : 0.5,
                    "updatedAt" : "2024-01-02T03:04:05.000000000Z"
                  },
                  "title" : "만화"
                }
              ],
              "exportedAt" : "2024-01-02T03:04:05.000000000Z",
              "version" : 1,
              "viewerSettings" : { "theme" : "dark" }
            }
            """.utf8)
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: fixture)
        let exported = try Date("2024-01-02T03:04:05Z", strategy: .iso8601)
        let expected = LibraryBackupSnapshot(
            exportedAt: exported,
            books: [LibraryBackupSnapshot.BookEntry(
                bookID: bookID, title: "만화", fileSizeBytes: 4_000, preferredEncodingID: "cp949",
                progress: ReadingProgress(bookID: bookID, byteOffset: 3, fraction: 0.5, updatedAt: exported),
                bookmarks: [Bookmark(
                    id: bookmarkID, bookID: bookID, byteOffset: 5, previewText: "6쪽",
                    createdAt: exported.addingTimeInterval(0.25)
                )],
                format: .comicArchive
            )],
            viewerSettings: try JSONDecoder().decode(ViewerSettings.self, from: Data(#"{"theme":"dark"}"#.utf8))
        )
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.folders, [])
        XCTAssertEqual(decoded.tags, [])
        XCTAssertEqual(decoded.collections, [])
        XCTAssertEqual(decoded.annotations, [])
        let entry = try XCTUnwrap(decoded.books.first)
        XCTAssertEqual(entry.tagIDs, [])
        XCTAssertFalse(entry.isSecretVault)
        XCTAssertEqual(entry.storageMode, .copied)
        XCTAssertNil(entry.contentSHA256)
        XCTAssertNil(entry.folderID)
        XCTAssertNil(entry.seriesTitle)
        XCTAssertNil(entry.seriesIndex)
        XCTAssertNil(entry.author)
        XCTAssertNil(entry.customVoiceID)
        // Re-exporting a V1 backup keeps everything it held.
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: decoded.encodedJSON()), decoded)
    }

    func testOrganizedBackupRoundTripsAndKeepsVersionOne() throws {
        let folder = BookFolder(name: "다시 읽을 책", createdAt: date)
        let tag = BookTag(name: "완독", colorHex: "#112233", createdAt: date)
        let entry = LibraryBackupSnapshot.BookEntry(
            bookID: bookID, title: "제목", fileSizeBytes: 50, preferredEncodingID: nil, progress: nil, bookmarks: [],
            format: .plainText, contentSHA256: "00ff", folderID: folder.id, tagIDs: [tag.id],
            seriesTitle: "제목", seriesIndex: 2, author: "작가", isSecretVault: true, storageMode: .linked,
            customVoiceID: "voice"
        )
        let snapshot = LibraryBackupSnapshot(
            exportedAt: date, books: [entry], viewerSettings: .init(),
            folders: [folder], tags: [tag],
            collections: [BookCollection(name: "추천", bookIDs: [bookID], createdAt: date)],
            annotations: [BookAnnotation(
                bookID: bookID, kind: .note, anchor: .textByteRange(start: 1, end: 9),
                selectedText: "본문", noteText: "메모", color: .green, createdAt: date
            )]
        )
        let data = try snapshot.encodedJSON()
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: data), snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        for key in ["folders", "tags", "collections", "annotations"] {
            XCTAssertEqual((json[key] as? [Any])?.count, 1, key)
        }
    }

    func testMalformedOrganizationPayloadIsRejected() {
        let input = #"{"version":1,"exportedAt":"1970-01-01T00:00:00Z","books":[],"viewerSettings":{},"folders":{}}"#
        XCTAssertThrowsError(try LibraryBackupSnapshot.decode(fromJSON: Data(input.utf8))) { error in
            XCTAssertEqual(error as? LibraryBackupSnapshot.BackupError, .malformed)
        }
    }

    private func assertRoundTrip<T: Codable & Equatable>(
        _ value: T, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let decoded = try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded, value, file: file, line: line)
    }
}
