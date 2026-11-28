import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class RemoteProgressMappingTests: XCTestCase {
    private let past = Date(timeIntervalSince1970: 100)
    private let observed = Date(timeIntervalSince1970: 1_000)

    private func book(_ format: BookFormat, vault: Bool = false) -> Book {
        Book(title: "Fixture", format: format, relativePath: "fixture", fileSizeBytes: 10_000, isSecretVault: vault)
    }

    private func remote(page: Int?, count: Int? = 20, date: Date?, completed: Bool = false,
                        version: String? = nil) -> RemoteProgressState {
        .init(pageCount: count, position: .init(pageIndex: page, completed: completed, updatedAt: date, serverVersion: version))
    }

    func testPullRequiresAnAheadPositionAndProtectsNewerLocalWork() throws {
        let book = book(.comicArchive)
        let local = ReadingProgress(bookID: book.id, pageIndex: 4, pageCount: 20, updatedAt: past)
        let remoteDate = past.addingTimeInterval(30)
        let seed = try XCTUnwrap(RemoteProgressMapping.seed(remote(page: 7, date: remoteDate),
                                                            book: book, local: local, observedAt: observed))
        XCTAssertEqual(seed.pageIndex, 7)
        XCTAssertEqual(seed.fraction, 0.4)
        XCTAssertEqual(seed.updatedAt, remoteDate)
        XCTAssertNil(RemoteProgressMapping.seed(remote(page: 3, date: remoteDate), book: book, local: local, observedAt: observed))
        XCTAssertNil(RemoteProgressMapping.seed(remote(page: 7, date: past), book: book, local: local, observedAt: observed))
        XCTAssertNil(RemoteProgressMapping.seed(remote(page: 7, date: nil), book: book, local: local, observedAt: observed))

        let justSaved = ReadingProgress(bookID: book.id, pageIndex: 5, pageCount: 20, updatedAt: observed.addingTimeInterval(1))
        XCTAssertNil(RemoteProgressMapping.seed(remote(page: 18, date: observed.addingTimeInterval(60)),
                                                book: book, local: justSaved, observedAt: observed))
    }

    func testSeedEPUBFromRemotePageFractionAndPortablyEncodeLocalFraction() throws {
        for format: BookFormat in [.epub, .markdown, .fb2, .docx, .mobi] {
            let book = book(format)
            let seed = try XCTUnwrap(RemoteProgressMapping.seed(remote(page: 15, date: past), book: book,
                                                                local: nil, chapterCount: 10, observedAt: observed))
            XCTAssertEqual(seed.epubLocation, .init(chapterIndex: 7, chapterProgress: 0.5))
            XCTAssertEqual(seed.fraction, 0.75)
            let payload = try XCTUnwrap(RemoteProgressMapping.push(seed, book: book, against: .init(pageCount: 20, position: nil)))
            XCTAssertEqual(RemoteProgressMapping.komgaPayload(payload), .init(page: 16))
            XCTAssertEqual(RemoteProgressMapping.kavitaPage(payload, pageCount: 20), 15)
        }
    }

    func testPushCompletionUsesEachServerConventionAndProtectsNewerRemote() throws {
        let book = book(.pdf)
        let local = ReadingProgress(bookID: book.id, pageIndex: 9, pageCount: 10, updatedAt: past)
        let state = remote(page: 7, count: 10, date: past.addingTimeInterval(-30))
        let payload = try XCTUnwrap(RemoteProgressMapping.push(local, book: book, against: state))
        XCTAssertEqual(RemoteProgressMapping.komgaPayload(payload), .init(completed: true))
        XCTAssertEqual(RemoteProgressMapping.kavitaPage(payload, pageCount: 10), 10)
        XCTAssertNil(RemoteProgressMapping.push(local, book: book, against: remote(page: 1, date: observed)))
        XCTAssertNil(RemoteProgressMapping.kavitaPage(payload, pageCount: nil))
    }

    func testPushNeverMovesAnotherClientsPositionBackwards() throws {
        let book = book(.comicArchive)
        // Another client read to page 15 earlier; this device missed the pull and turned one page later.
        let ahead = remote(page: 15, date: past, version: "other-client")
        let behind = ReadingProgress(bookID: book.id, pageIndex: 6, pageCount: 20, updatedAt: observed)
        XCTAssertNil(RemoteProgressMapping.push(behind, book: book, against: ahead))
        XCTAssertNil(RemoteProgressMapping.push(behind, book: book, against: remote(page: 3, date: past, completed: true)))
        XCTAssertEqual(RemoteProgressMapping.push(behind, book: book, against: ahead, allowsRegression: true)?.pageIndex, 6)
        let further = ReadingProgress(bookID: book.id, pageIndex: 16, pageCount: 20, updatedAt: observed)
        XCTAssertEqual(RemoteProgressMapping.push(further, book: book, against: ahead)?.pageIndex, 16)
    }

    func testWriteIsDroppedWhenTheServerMovedSinceTheDecisionRead() throws {
        let decided = remote(page: 4, date: past, version: "v1")
        XCTAssertTrue(RemoteProgressMapping.isUnchanged(since: decided, now: remote(page: 4, date: past, version: "v1")))
        // Another client wrote between the decision read and the write.
        XCTAssertFalse(RemoteProgressMapping.isUnchanged(since: decided, now: remote(page: 9, date: observed, version: "v2")))
        XCTAssertFalse(RemoteProgressMapping.isUnchanged(since: decided, now: remote(page: 4, date: past, version: "v2")))
        XCTAssertFalse(RemoteProgressMapping.isUnchanged(since: decided, now: remote(page: 4, count: 30, date: past, version: "v1")))
        XCTAssertFalse(RemoteProgressMapping.isUnchanged(since: .init(pageCount: 20, position: nil), now: decided))
    }

    func testVaultBooksHaveNeitherPullNorPush() {
        let book = book(.comicArchive, vault: true)
        let local = ReadingProgress(bookID: book.id, pageIndex: 6, pageCount: 20, updatedAt: observed)
        XCTAssertNil(RemoteProgressMapping.seed(remote(page: 7, date: past), book: book, local: nil, observedAt: observed))
        XCTAssertNil(RemoteProgressMapping.push(local, book: book, against: .init(pageCount: 20, position: nil)))
    }

    func testOwnPushEchoNeverSuppressesNewerLocalPosition() throws {
        let book = book(.comicArchive)
        let sent = RemoteProgressState.Position(pageIndex: 5, completed: false, updatedAt: past)
        let before = remote(page: 4, date: past, version: "before-write")
        // The server stamped our page-5 write after the page turn saved during the round-trip.
        let echoed = remote(page: 5, date: observed.addingTimeInterval(30), version: "acknowledged")
        let pushed = try XCTUnwrap(RemoteProgressEcho.acknowledge(sent, before: before, after: echoed))
        let turned = ReadingProgress(bookID: book.id, pageIndex: 6, pageCount: 20, updatedAt: observed)
        XCTAssertNil(RemoteProgressMapping.push(turned, book: book, against: echoed))
        let next = try XCTUnwrap(RemoteProgressMapping.push(turned, book: book, against: echoed, lastPushed: pushed))
        XCTAssertEqual(next.pageIndex, 6)

        let unchanged = ReadingProgress(bookID: book.id, pageIndex: 5, pageCount: 20, updatedAt: observed)
        XCTAssertNil(RemoteProgressMapping.push(unchanged, book: book, against: echoed, lastPushed: pushed))
        // Another device moved on: the remote no longer matches our echo and stays protected.
        XCTAssertNil(RemoteProgressMapping.push(turned, book: book, against: remote(page: 9, date: observed.addingTimeInterval(30)),
                                                lastPushed: pushed))
        let samePageEdit = remote(page: 5, date: observed.addingTimeInterval(31), version: "other-device")
        XCTAssertNil(RemoteProgressMapping.push(turned, book: book, against: samePageEdit, lastPushed: pushed))

        let wentBack = ReadingProgress(bookID: book.id, pageIndex: 2, pageCount: 20, updatedAt: past)
        XCTAssertNotNil(RemoteProgressMapping.seed(echoed, book: book, local: wentBack, observedAt: observed))
        XCTAssertNil(RemoteProgressMapping.seed(echoed, book: book, local: wentBack, observedAt: observed, lastPushed: pushed))
        XCTAssertNotNil(RemoteProgressMapping.seed(samePageEdit, book: book, local: wentBack,
                                                    observedAt: observed, lastPushed: pushed))
    }

    func testReadBackAcknowledgesOnlyAFreshMatchingWirePosition() throws {
        let sent = RemoteProgressState.Position(pageIndex: 9, completed: true, updatedAt: past)
        let before = remote(page: 3, count: 10, date: past, version: "old")
        let complete = remote(page: 9, count: 10, date: observed, completed: true, version: "new")
        let pushed = try XCTUnwrap(RemoteProgressEcho.acknowledge(sent, before: before, after: complete))
        let reloaded = try JSONDecoder().decode(RemoteProgressEcho.self, from: JSONEncoder().encode(pushed))
        XCTAssertTrue(reloaded.matches(try XCTUnwrap(complete.position)))
        XCTAssertNil(RemoteProgressEcho.acknowledge(sent, before: before,
            after: remote(page: 9, count: 10, date: observed, completed: true)))
        XCTAssertNil(RemoteProgressEcho.acknowledge(sent, before: before,
            after: remote(page: 9, count: 10, date: observed, completed: true, version: "old")))
        XCTAssertNil(RemoteProgressEcho.acknowledge(sent, before: before,
            after: remote(page: 8, count: 10, date: observed, completed: false, version: "new")))
        let legacy = try JSONDecoder().decode(RemoteProgressEcho.self, from: Data(#"{"pageIndex":9,"completed":true}"#.utf8))
        XCTAssertFalse(legacy.matches(try XCTUnwrap(complete.position)))
    }

    func testKomgaFinalPagePatchAcknowledgesImplicitCompletion() throws {
        let book = book(.epub)
        let before = remote(page: 7, count: 10, date: past, version: "before-write")
        let nearEnd = ReadingProgress(bookID: book.id, location: .init(chapterIndex: 3, chapterProgress: 0.8),
                                      chapterCount: 4, updatedAt: past.addingTimeInterval(1))
        let sent = try XCTUnwrap(RemoteProgressMapping.push(nearEnd, book: book, against: before))
        let payload = try XCTUnwrap(RemoteProgressMapping.komgaPayload(sent))
        XCTAssertEqual(payload, .init(page: 10))

        let confirmed = remote(page: 9, count: 10, date: observed, completed: true, version: "after-write")
        let echo = try XCTUnwrap(RemoteProgressEcho.acknowledge(komga: payload, before: before, after: confirmed))
        XCTAssertNil(RemoteProgressEcho.acknowledge(komga: .init(page: 9), before: before, after: confirmed))

        let wentBack = ReadingProgress(bookID: book.id, location: .init(chapterIndex: 2, chapterProgress: 0.5),
                                       chapterCount: 4, updatedAt: past.addingTimeInterval(2))
        XCTAssertEqual(RemoteProgressMapping.push(wentBack, book: book, against: confirmed, lastPushed: echo)?.pageIndex, 6)
    }

    func testServerDatesKeepFractionsWithoutFormatterFractionSupport() throws {
        let whole = try XCTUnwrap(RemoteProgressDate.parse("2024-03-05T10:20:30Z"))
        XCTAssertEqual(whole.timeIntervalSince1970, 1_709_634_030)
        let kavita = try XCTUnwrap(RemoteProgressDate.parse("2024-03-05T10:20:30.1234567"))
        XCTAssertEqual(kavita.timeIntervalSince(whole), 0.1234567, accuracy: 1e-6)
        let komga = try XCTUnwrap(RemoteProgressDate.parse("2024-03-05T19:20:30.5+09:00"))
        XCTAssertEqual(komga.timeIntervalSince(whole), 0.5, accuracy: 1e-6)
        XCTAssertNil(RemoteProgressDate.parse("2024-03-05T10:20:30."))
        XCTAssertNil(RemoteProgressDate.parse("2024-03-05"))
    }

    func testServerDateRejectsControlBytesIncludingPairedCRLF() {
        // 19 bytes, but only 18 Swift Characters; unchecked indexing used to trap.
        XCTAssertNil(RemoteProgressDate.parse("2024-03-05T10:20:\r\n"))
        XCTAssertNil(RemoteProgressDate.parse("2024-03-05T10:20:30Z\u{7F}"))
        XCTAssertNil(RemoteProgressDate.parse("2024-03-05T10:20:30Ztrailing"))
    }
}
