import Foundation
import XCTest
@testable import ReaderCore

final class CloudSyncTests: XCTestCase {
    private let base = Date(timeIntervalSinceReferenceDate: 750_000_000)
    private let bookKey = "sha-" + String(repeating: "ab", count: 32)

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private var progressID: String { CloudSyncRecordKind.readingProgress.recordName(key: bookKey) }

    private func progress(_ fraction: Double, at offset: TimeInterval, device: String) throws -> CloudSyncEnvelope {
        let candidate = CloudReadingProgressCandidate(
            deviceID: device, updatedAt: base.addingTimeInterval(offset), byteOffset: UInt64(fraction * 1000), fraction: fraction
        )
        let state = try XCTUnwrap(CloudReadingProgressMerge.state(bookKey: bookKey, candidates: [candidate]))
        return try CloudReadingProgressMerge.envelope(recordID: progressID, state: state)
    }

    private func localProgress(_ fraction: Double, at offset: TimeInterval) throws -> CloudSyncLocalRecord {
        let date = base.addingTimeInterval(offset)
        return try CloudSyncLocalRecord.make(
            .readingProgress, key: bookKey,
            payload: CloudReadingProgressPayload(bookKey: bookKey, byteOffset: UInt64(fraction * 1000), fraction: fraction, updatedAt: date),
            bookKey: bookKey, modifiedAt: date, createdAt: date
        )
    }

    private func winner(_ envelope: CloudSyncEnvelope?) throws -> Double {
        try XCTUnwrap(envelope).decodePayload(CloudReadingProgressPayload.self).fraction
    }

    private func folder(_ name: String, id: UUID, at offset: TimeInterval, device: String) throws -> CloudSyncEnvelope {
        try CloudSyncEnvelope.make(
            .folder, key: CloudSyncEntityKey.make(id), payload: BookFolder(id: id, name: name, createdAt: base),
            updatedAt: base.addingTimeInterval(offset), deviceID: device
        )
    }

    private func folderRecord(_ name: String, id: UUID, modified offset: TimeInterval) throws -> CloudSyncLocalRecord {
        try CloudSyncLocalRecord.make(
            .folder, key: CloudSyncEntityKey.make(id), payload: BookFolder(id: id, name: name, createdAt: base),
            modifiedAt: base.addingTimeInterval(offset), createdAt: base
        )
    }

    private func applied(_ envelope: CloudSyncEnvelope, digest: String?, unresolved: CloudSyncUnresolvedReferences? = nil) -> CloudSyncApplyOutcome {
        CloudSyncApplyOutcome(appliedEnvelope: envelope, localDigest: digest, unresolved: unresolved)
    }

    func testResetForAnOlderLibraryStillWithdrawsVaultBooks() throws {
        let book = Book(title: "Hidden", format: .plainText, relativePath: "a.txt", fileSizeBytes: 4,
                        contentSHA256: String(repeating: "a", count: 64))
        let key = CloudSyncBookKey.make(contentSHA256: book.contentSHA256, bookID: book.id)
        let meta = try CloudSyncEnvelope.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: book, bookKey: key),
            updatedAt: base, deviceID: "A", bookKey: key
        )
        let shared = try folder("Shared", id: UUID(), at: 0, device: "A")
        var journal = CloudSyncJournal()
        journal.receive(meta)
        journal.receive(shared)
        journal.engineState = Data([1])
        _ = journal.captureLocalChanges(
            [], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [], hiddenBookKeys: [key],
            deviceID: "A", now: base
        )
        XCTAssertNotNil(journal.pendingDeletes[meta.recordID])
        let removals = journal.pendingAssetRemovals
        XCTAssertFalse(removals.isEmpty)

        journal.resetKeepingWithdrawals()
        XCTAssertNil(journal.engineState)
        XCTAssertTrue(journal.mirror.isEmpty)
        XCTAssertNotNil(journal.pendingDeletes[meta.recordID])
        XCTAssertEqual(journal.pendingAssetRemovals, removals)
        XCTAssertEqual(journal.receive(meta), .revoked)
        journal.receive(shared)
        XCTAssertNotNil(journal.mirror[shared.recordID])
    }

    func testProgressConvergesInEveryArrivalOrder() throws {
        let saves = [try progress(0.9, at: 0, device: "A"), try progress(0.6, at: 4, device: "B"), try progress(0.3, at: 8, device: "C")]
        let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var results = Set<CloudSyncEnvelope>()
        for order in orders {
            var journal = CloudSyncJournal()
            for index in order { journal.receive(saves[index]) }
            let state = try XCTUnwrap(journal.mirror[progressID]?.envelope)
            XCTAssertEqual(try winner(state), 0.6, "order \(order)")
            results.insert(state)
        }
        XCTAssertEqual(results.count, 1)
        for order in orders {
            let folded = order.dropFirst().reduce(saves[order[0]]) { CloudSyncConflictResolver.preferred($0, saves[$1]) }
            XCTAssertEqual(folded, results.first)
        }
    }

    func testLaterProgressWinsOutsideTieWindow() throws {
        let older = try progress(0.9, at: 0, device: "A")
        let newer = try progress(0.2, at: 30, device: "B")
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: older, remote: newer), .acceptRemote(newer))
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: newer, remote: older), .keepLocal(newer))
    }

    private func positionOnly(_ fraction: Double, at offset: TimeInterval, device: String) throws -> CloudSyncEnvelope {
        let date = base.addingTimeInterval(offset)
        return try CloudSyncEnvelope.make(
            .readingProgress, key: bookKey,
            payload: CloudReadingProgressPayload(bookKey: bookKey, byteOffset: UInt64(fraction * 1000), fraction: fraction, updatedAt: date),
            updatedAt: date, deviceID: device, bookKey: bookKey
        )
    }

    func testPositionWithoutCandidatesJoinsTheMergeFromEitherSide() throws {
        let older = try progress(0.9, at: 0, device: "A")
        for (offset, fraction, expected) in [(30.0, 0.2, 0.2), (3.0, 0.2, 0.9), (3.0, 0.95, 0.95)] {
            let label = "\(fraction) at +\(offset)s"
            let newer = try positionOnly(fraction, at: offset, device: "B")
            let forward = CloudSyncConflictResolver.preferred(older, newer)
            XCTAssertEqual(CloudSyncConflictResolver.preferred(newer, older), forward, label)
            XCTAssertEqual(try winner(forward), expected, label)
            var olderFirst = CloudSyncJournal()
            olderFirst.receive(older)
            olderFirst.receive(newer)
            var newerFirst = CloudSyncJournal()
            newerFirst.receive(newer)
            newerFirst.receive(older)
            XCTAssertEqual(olderFirst.mirror[progressID]?.envelope, forward, label)
            XCTAssertEqual(newerFirst.mirror[progressID]?.envelope, forward, label)
        }

        var journal = CloudSyncJournal()
        journal.receive(try positionOnly(0.2, at: 30, device: "B"))
        let local = try localProgress(0.9, at: 0)
        journal.captureLocalChanges(
            [local], scope: .complete([.readingProgress]), availableBookKeys: [bookKey], deviceID: "A", now: base
        )
        XCTAssertEqual(try winner(journal.batchEnvelope(for: progressID, now: base)), 0.2)
        XCTAssertEqual(journal.applyRequests(availableBookKeys: [bookKey]).map(\.envelope.recordID), [progressID])
    }

    func testPositionsBeforeADeletionStayDeletedInEveryMergeOrder() throws {
        let before = try progress(0.9, at: 0, device: "A")
        let deletion = before.tombstone(at: base.addingTimeInterval(2), deviceID: "A")
        let after = try positionOnly(0.1, at: 4, device: "B")
        let records = [before, deletion, after]
        var results = Set<CloudSyncEnvelope>()
        for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            let folded = order.dropFirst().reduce(records[order[0]]) { CloudSyncConflictResolver.preferred($0, records[$1]) }
            var journal = CloudSyncJournal()
            for index in order { journal.receive(records[index]) }
            XCTAssertEqual(try winner(folded), 0.1, "order \(order)")
            XCTAssertEqual(journal.mirror[progressID]?.envelope, folded, "order \(order)")
            results.insert(folded)
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(CloudSyncConflictResolver.preferred(before, deletion), deletion)

        let legacy = Data(#"{"bookKey":"k","byteOffset":5,"candidates":[],"fraction":0.5,"updatedAt":0}"#.utf8)
        let decoded = try CloudSyncCoding.decode(CloudReadingProgressPayload.self, from: legacy)
        XCTAssertNil(decoded.deletedThrough)
        XCTAssertEqual(try CloudSyncCoding.encode(decoded), legacy)
    }

    func testFurtherProgressWinsWithinFiveSeconds() throws {
        let further = try progress(0.6, at: 0, device: "A")
        let later = try progress(0.4, at: 5, device: "B")
        guard case let .merged(joined) = CloudSyncConflictResolver.resolve(local: later, remote: further) else {
            return XCTFail("expected a merge")
        }
        XCTAssertEqual(try winner(joined), 0.6)
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: further, remote: later), .merged(joined))
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: joined, remote: later), .keepLocal(joined))
    }

    func testSameDeviceNewerPositionReplacesOlderOne() throws {
        let ahead = try progress(0.9, at: 0, device: "A")
        let jumpedBack = try progress(0.1, at: 2, device: "A")
        XCTAssertEqual(try winner(CloudSyncConflictResolver.preferred(ahead, jumpedBack)), 0.1)
    }

    func testProgressTieBrokenByTimeThenDevice() throws {
        let earlier = try progress(0.5, at: 0, device: "Z")
        let later = try progress(0.5, at: 1, device: "A")
        XCTAssertEqual(CloudSyncConflictResolver.preferred(earlier, later).deviceID, "A")
        let fromA = try progress(0.5, at: 3, device: "A")
        let fromB = try progress(0.5, at: 3, device: "B")
        XCTAssertEqual(CloudSyncConflictResolver.preferred(fromA, fromB).deviceID, "B")
        XCTAssertEqual(CloudSyncConflictResolver.preferred(fromB, fromA).deviceID, "B")
    }

    func testLocalCaptureJoinsServerStateAndAppliesWinner() throws {
        var journal = CloudSyncJournal()
        let remote = try progress(0.6, at: 8, device: "B")
        journal.receive(remote)
        let first = try localProgress(0.2, at: 0)
        journal.markApplied(applied(remote, digest: first.digest))
        let local = try localProgress(0.3, at: 10)
        let result = journal.captureLocalChanges(
            [local], scope: .complete([.readingProgress]), availableBookKeys: [bookKey], deviceID: "A", now: base
        )
        XCTAssertEqual(result.queued, [progressID])
        let queued = try XCTUnwrap(journal.batchEnvelope(for: progressID, now: base))
        let state = try queued.decodePayload(CloudReadingProgressPayload.self)
        XCTAssertEqual(state.candidates.map(\.deviceID), ["A", "B"])
        XCTAssertEqual(state.fraction, 0.6)
        XCTAssertEqual(journal.applyRequests(availableBookKeys: [bookKey]).map(\.envelope), [queued])
        XCTAssertEqual(journal.applyRequests(availableBookKeys: [bookKey]).first?.expectedLocalDigest, local.digest)
        XCTAssertEqual(journal.receive(remote), .keepLocal(queued))
    }

    func testTombstoneSurvivesOlderLiveRedelivery() throws {
        let id = UUID()
        let live = try folder("소설", id: id, at: 0, device: "A")
        let deleted = live.tombstone(at: base.addingTimeInterval(10), deviceID: "B")
        var journal = CloudSyncJournal()
        XCTAssertEqual(journal.receive(live), .acceptRemote(live))
        journal.markApplied(applied(live, digest: CloudSyncDigest.hex(of: live.payload)))
        XCTAssertEqual(journal.receive(deleted), .acceptRemote(deleted))
        XCTAssertEqual(journal.applyRequests(availableBookKeys: []).map(\.envelope), [deleted])
        journal.markApplied(applied(deleted, digest: nil))

        XCTAssertEqual(journal.receive(live), .keepLocal(deleted))
        XCTAssertEqual(journal.batchEnvelope(for: live.recordID, now: base), deleted)
        XCTAssertTrue(journal.liveEnvelopes(of: .folder).isEmpty)
        XCTAssertTrue(journal.applyRequests(availableBookKeys: []).isEmpty)
    }

    func testTombstoneWinsTimestampTie() throws {
        let live = try folder("만화", id: UUID(), at: 5, device: "Z")
        let deleted = live.tombstone(at: base.addingTimeInterval(5), deviceID: "A")
        XCTAssertEqual(CloudSyncConflictResolver.preferred(live, deleted), deleted)
        XCTAssertEqual(CloudSyncConflictResolver.preferred(deleted, live), deleted)
    }

    func testLocalDeletionPropagatesAsTombstone() throws {
        let id = UUID()
        var sender = CloudSyncJournal()
        let created = try folderRecord("역사", id: id, modified: 0)
        let scope = CloudSyncCaptureScope.complete([.folder])
        XCTAssertEqual(sender.captureLocalChanges([created], scope: scope, availableBookKeys: [], deviceID: "A", now: base).queued, [created.recordID])
        let sent = try XCTUnwrap(sender.batchEnvelope(for: created.recordID, now: base))
        XCTAssertFalse(sender.acknowledge(sent, serverSystemFields: Data([1])))
        XCTAssertTrue(sender.pending.isEmpty)

        XCTAssertTrue(sender.captureLocalChanges([created], scope: scope, availableBookKeys: [], deviceID: "A", now: base).queued.isEmpty)
        let later = base.addingTimeInterval(60)
        let partial = CloudSyncCaptureScope.partial(bookKeys: [], recordIDs: [created.recordID])
        XCTAssertEqual(sender.captureLocalChanges([], scope: partial, availableBookKeys: [], deviceID: "A", now: later).queued, [created.recordID])
        let tombstone = try XCTUnwrap(sender.batchEnvelope(for: created.recordID, now: later))
        XCTAssertTrue(tombstone.isDeleted)
        XCTAssertEqual(tombstone.updatedAt, later)
        XCTAssertEqual(sender.mirror[created.recordID]?.serverSystemFields, Data([1]))

        var receiver = CloudSyncJournal()
        receiver.receive(sent)
        receiver.markApplied(applied(sent, digest: created.digest))
        XCTAssertEqual(receiver.receive(tombstone), .acceptRemote(tombstone))
        XCTAssertEqual(receiver.applyRequests(availableBookKeys: []).map(\.envelope.isDeleted), [true])
    }

    func testPartialCaptureLeavesUnnamedRecordsAlone() throws {
        var journal = CloudSyncJournal()
        let kept = try folderRecord("그대로", id: UUID(), modified: 0)
        journal.captureLocalChanges([kept], scope: .complete([.folder]), availableBookKeys: [], deviceID: "A", now: base)
        journal.acknowledge(try XCTUnwrap(journal.batchEnvelope(for: kept.recordID, now: base)), serverSystemFields: nil)
        let other = CloudSyncCaptureScope.partial(bookKeys: [bookKey], recordIDs: ["folder.other"])
        XCTAssertTrue(journal.captureLocalChanges([], scope: other, availableBookKeys: [], deviceID: "A", now: base).queued.isEmpty)
        XCTAssertFalse(journal.mirror[kept.recordID]?.envelope.isDeleted ?? true)
    }

    func testBookScopedRecordsOfMissingBooksAreParkedNotDeleted() throws {
        let bookmark = Bookmark(bookID: UUID(), byteOffset: 10, previewText: "첫 장", createdAt: base)
        let record = try CloudSyncLocalRecord.make(
            .bookmark, key: CloudSyncEntityKey.make(bookmark.id), payload: CloudBookmarkPayload(bookmark: bookmark, bookKey: bookKey),
            bookKey: bookKey, createdAt: base
        )
        var journal = CloudSyncJournal()
        let scope = CloudSyncCaptureScope.complete([.bookmark])
        journal.captureLocalChanges([record], scope: scope, availableBookKeys: [bookKey], deviceID: "A", now: base)
        journal.acknowledge(try XCTUnwrap(journal.batchEnvelope(for: record.recordID, now: base)), serverSystemFields: nil)

        let result = journal.captureLocalChanges([], scope: scope, availableBookKeys: [], deviceID: "A", now: base)
        XCTAssertTrue(result.queued.isEmpty)
        XCTAssertFalse(journal.mirror[record.recordID]?.envelope.isDeleted ?? true)
        XCTAssertTrue(journal.applyRequests(availableBookKeys: []).isEmpty)
        XCTAssertEqual(journal.applyRequests(availableBookKeys: [bookKey]).map(\.envelope.recordID), [record.recordID])
    }

    func testProgressOnlyCaptureKeepsTheSameBooksUploadedBookmark() throws {
        let book = Book(title: "책", format: .pdf, relativePath: "Library/a.pdf", fileSizeBytes: 100, addedAt: base)
        let initial = try bookRecords(book, key: bookKey, fraction: 0.5)
        var journal = CloudSyncJournal()
        journal.captureLocalChanges(initial, scope: .partial(bookKeys: [bookKey], recordIDs: []),
                                    availableBookKeys: [bookKey], deviceID: "A", now: base)
        for record in initial {
            journal.acknowledge(try XCTUnwrap(journal.batchEnvelope(for: record.recordID, now: base)), serverSystemFields: nil)
        }
        let later = base.addingTimeInterval(10)
        let progress = try CloudSyncLocalRecord.make(
            .readingProgress, key: bookKey,
            payload: CloudReadingProgressPayload(bookKey: bookKey, byteOffset: 9, fraction: 1, updatedAt: later),
            bookKey: bookKey, modifiedAt: later, createdAt: base
        )
        let updated = journal.captureLocalChanges([progress], scope: .partial(bookKeys: [], recordIDs: [progress.recordID]),
                                                  availableBookKeys: [bookKey], deviceID: "A", now: later)
        XCTAssertEqual(updated.queued, [progress.recordID])
        let mark = try XCTUnwrap(initial.first { $0.kind == .bookmark })
        XCTAssertEqual(journal.liveEnvelopes(of: .bookmark).map(\.recordID), [mark.recordID])
    }

    func testPartialOmissionsQueueInOrderAndParkChildrenWithoutDeletingPreparedStats() throws {
        let book = Book(title: "책", format: .epub, relativePath: "Library/a.epub", fileSizeBytes: 1, addedAt: base)
        let books = try bookRecords(book, key: bookKey, fraction: 0.5)
        let removed = try folderRecord("삭제", id: UUID(), modified: 0)
        let added = try folderRecord("추가", id: UUID(), modified: 1)
        let stats = try CloudSyncLocalRecord.make(
            .readingStats, key: "A", payload: contribution("A", ["2024-03-01": 60]), createdAt: base
        )
        var initial = CloudSyncJournal()
        for n in 0..<256 {
            let unrelated = CloudSyncEnvelope(
                recordID: "folder.unrelated-\(n)", recordKind: .folder, updatedAt: base, deviceID: "B"
            )
            initial.enqueue(unrelated, localDigest: "kept")
        }
        initial.captureLocalChanges(
            books + [removed, stats], scope: .partial(bookKeys: [bookKey], recordIDs: [removed.recordID, stats.recordID]),
            availableBookKeys: [bookKey], deviceID: "A", now: base
        )
        let named: Set<String> = [added.recordID, removed.recordID, stats.recordID, "folder.unknown", books[0].recordID]
        let scopes: [CloudSyncCaptureScope] = [
            .partial(bookKeys: [], recordIDs: named.union(books.map(\.recordID))),
            .partial(bookKeys: [bookKey], recordIDs: named)
        ]
        for scope in scopes {
            var journal = initial
            let result = journal.captureLocalChanges(
                [added], scope: scope, availableBookKeys: [], deviceID: "A", now: base.addingTimeInterval(60),
                statisticsAreSnapshots: true
            )
            XCTAssertEqual(result.queued, [added.recordID, books[0].recordID, removed.recordID])
            let generations = try result.queued.map { try XCTUnwrap(journal.pendingUploadGeneration(for: $0)) }
            XCTAssertEqual(generations, generations.sorted())
            XCTAssertEqual(journal.mirror[books[0].recordID]?.envelope.isDeleted, true)
            XCTAssertEqual(journal.mirror[removed.recordID]?.envelope.isDeleted, true)
            XCTAssertEqual(journal.mirror[stats.recordID], initial.mirror[stats.recordID])
            XCTAssertTrue(journal.applyRequests(availableBookKeys: []).isEmpty)
            XCTAssertEqual(journal.applyRequests(availableBookKeys: [bookKey]).map(\.envelope.recordID),
                           [books[1].recordID, books[2].recordID])
        }
    }

    func testCloudVersionWinsFirstSightingOfUntimestampedRecord() throws {
        let tag = BookTag(name: "원격", createdAt: base)
        let remote = try CloudSyncEnvelope.make(.tag, key: CloudSyncEntityKey.make(tag.id), payload: tag, updatedAt: base, deviceID: "B")
        var journal = CloudSyncJournal()
        journal.receive(remote)
        var renamed = tag
        renamed.name = "로컬"
        let local = try CloudSyncLocalRecord.make(
            .tag, key: CloudSyncEntityKey.make(tag.id), payload: renamed, createdAt: base.addingTimeInterval(100)
        )
        XCTAssertTrue(journal.captureLocalChanges([local], scope: .complete([.tag]), availableBookKeys: [], deviceID: "A", now: base).queued.isEmpty)
        XCTAssertEqual(journal.applyRequests(availableBookKeys: []), [CloudSyncApplyRequest(envelope: remote, expectedLocalDigest: local.digest)])
    }

    func testUnappliedLocalEditIsResolvedAgainstFetchedVersion() throws {
        let id = UUID()
        var journal = CloudSyncJournal()
        let scope = CloudSyncCaptureScope.complete([.folder])
        let original = try folderRecord("원래", id: id, modified: 0)
        journal.captureLocalChanges([original], scope: scope, availableBookKeys: [], deviceID: "A", now: base)
        journal.acknowledge(try XCTUnwrap(journal.batchEnvelope(for: original.recordID, now: base)), serverSystemFields: nil)
        let remote = try folder("원격", id: id, at: 20, device: "B")
        XCTAssertEqual(journal.receive(remote), .acceptRemote(remote))

        let staleEdit = try folderRecord("로컬", id: id, modified: 10)
        XCTAssertTrue(journal.captureLocalChanges([staleEdit], scope: scope, availableBookKeys: [], deviceID: "A", now: base).queued.isEmpty)
        XCTAssertEqual(journal.applyRequests(availableBookKeys: []).first?.expectedLocalDigest, staleEdit.digest)
        let newerEdit = try folderRecord("로컬 최신", id: id, modified: 30)
        XCTAssertEqual(
            journal.captureLocalChanges([newerEdit], scope: scope, availableBookKeys: [], deviceID: "A", now: base).queued,
            [newerEdit.recordID]
        )
        XCTAssertTrue(journal.applyRequests(availableBookKeys: []).isEmpty)
    }

    func testApplyOfSupersededVersionIsNotAcknowledged() throws {
        let id = UUID()
        var journal = CloudSyncJournal()
        let first = try folder("첫째", id: id, at: 0, device: "B")
        let second = try folder("둘째", id: id, at: 5, device: "B")
        journal.receive(first)
        let request = try XCTUnwrap(journal.applyRequests(availableBookKeys: []).first)
        journal.receive(second)
        XCTAssertFalse(journal.markApplied(applied(request.envelope, digest: "x")))
        XCTAssertEqual(journal.applyRequests(availableBookKeys: []).map(\.envelope), [second])
        XCTAssertTrue(journal.markApplied(applied(second, digest: "y")))
        XCTAssertTrue(journal.applyRequests(availableBookKeys: []).isEmpty)
    }

    private func bookRecords(_ book: Book, key: String, fraction: Double) throws -> [CloudSyncLocalRecord] {
        let mark = Bookmark(bookID: book.id, byteOffset: 1, previewText: "표시", createdAt: base)
        return [
            try CloudSyncLocalRecord.make(.bookMeta, key: key, payload: CloudBookMetaPayload(book: book, bookKey: key), bookKey: key, createdAt: base),
            try CloudSyncLocalRecord.make(
                .readingProgress, key: key,
                payload: CloudReadingProgressPayload(bookKey: key, byteOffset: 5, fraction: fraction, updatedAt: base),
                bookKey: key, modifiedAt: base, createdAt: base
            ),
            try CloudSyncLocalRecord.make(
                .bookmark, key: CloudSyncEntityKey.make(mark.id), payload: CloudBookmarkPayload(bookmark: mark, bookKey: key),
                bookKey: key, createdAt: base
            ),
        ]
    }

    func testMovingIntoVaultWithdrawsQueuedAndUploadedRecords() throws {
        let digest = String(repeating: "cd", count: 32)
        let book = Book(title: "비밀", format: .epub, relativePath: "Library/a.epub", fileSizeBytes: 1, addedAt: base, contentSHA256: digest)
        let key = CloudSyncBookKey.make(contentSHA256: digest, bookID: book.id)
        let records = try bookRecords(book, key: key, fraction: 0.2)
        let scope = CloudSyncCaptureScope.partial(bookKeys: [key], recordIDs: [])
        var journal = CloudSyncJournal()
        XCTAssertEqual(journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], deviceID: "A", now: base).queued.count, 3)
        let meta = try XCTUnwrap(journal.batchEnvelope(for: records[0].recordID, now: base))
        journal.acknowledge(meta, serverSystemFields: Data([7]))
        _ = journal.recordFailure(recordID: records[2].recordID, now: base)

        let collection = BookCollection(name: "목록", bookIDs: [], createdAt: base, updatedAt: base)
        let remote = try CloudSyncEnvelope.make(
            .collection, key: CloudSyncEntityKey.make(collection.id),
            payload: CloudCollectionPayload(collection: collection, bookKeys: [key, "public"]), updatedAt: base, deviceID: "B"
        )
        journal.receive(remote)
        journal.markApplied(applied(remote, digest: "local", unresolved: CloudSyncUnresolvedReferences(bookKeys: [key])))
        let result = journal.captureLocalChanges(
            [], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base
        )
        XCTAssertEqual(result.deletes, records.map(\.recordID).sorted())
        XCTAssertEqual(result.queued, [remote.recordID])
        let scrubbed = try XCTUnwrap(journal.batchEnvelope(for: remote.recordID, now: base))
        XCTAssertEqual(try scrubbed.decodePayload(CloudCollectionPayload.self).bookKeys, ["public"])
        XCTAssertNil(journal.mirror[remote.recordID]?.unresolved)
        journal.acknowledge(scrubbed, serverSystemFields: nil)
        XCTAssertTrue(journal.pending.isEmpty)
        for record in records {
            XCTAssertNil(journal.batchEnvelope(for: record.recordID, now: base.addingTimeInterval(3600)))
            XCTAssertNil(journal.mirror[record.recordID])
            XCTAssertTrue(journal.isDeleteDue(record.recordID, now: base))
        }
        XCTAssertEqual(journal.pendingAssetRemovals, [digest + ".epub"])
        XCTAssertEqual(journal.receive(meta), .revoked)
        XCTAssertNil(journal.mirror[meta.recordID])
        XCTAssertTrue(journal.applyRequests(availableBookKeys: [key]).isEmpty)

        for id in result.deletes { journal.acknowledgeDelete(recordID: id) }
        let back = journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], hiddenBookKeys: [], deviceID: "A", now: base)
        XCTAssertEqual(back.queued.count, 3)
    }

    func testServerDeletionStopsSyncingBookWithoutLocalChanges() throws {
        let book = Book(title: "공유", format: .epub, relativePath: "Library/b.epub", fileSizeBytes: 1, addedAt: base)
        let key = CloudSyncBookKey.make(contentSHA256: nil, bookID: book.id)
        let records = try bookRecords(book, key: key, fraction: 0.4)
        let scope = CloudSyncCaptureScope.partial(bookKeys: [key], recordIDs: [])
        var journal = CloudSyncJournal()
        journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], deviceID: "B", now: base)
        let meta = try XCTUnwrap(journal.batchEnvelope(for: records[0].recordID, now: base))

        journal.receiveServerDeletion(recordID: records[0].recordID)
        XCTAssertEqual(journal.stoppedBookKeys, [key])
        XCTAssertTrue(journal.pending.isEmpty)
        XCTAssertTrue(records.allSatisfy { journal.mirror[$0.recordID] == nil })
        XCTAssertTrue(journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], deviceID: "B", now: base).queued.isEmpty)
        XCTAssertTrue(journal.applyRequests(availableBookKeys: [key]).isEmpty)

        var republished = meta
        republished.deviceID = "A"
        republished.updatedAt = base.addingTimeInterval(100)
        journal.receive(republished)
        XCTAssertTrue(journal.stoppedBookKeys.isEmpty)
        XCTAssertFalse(journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], deviceID: "B", now: base).queued.isEmpty)
    }

    func testServerDeletionOfNeverFetchedBookStopsItBeforeCapture() throws {
        let book = Book(title: "처음", format: .epub, relativePath: "Library/n.epub", fileSizeBytes: 1, addedAt: base)
        let key = CloudSyncBookKey.make(contentSHA256: nil, bookID: book.id)
        let records = try bookRecords(book, key: key, fraction: 0.3)
        var journal = CloudSyncJournal()
        journal.receiveServerDeletion(recordID: CloudSyncRecordKind.bookMeta.recordName(key: key))
        XCTAssertEqual(journal.stoppedBookKeys, [key])
        let scope = CloudSyncCaptureScope.partial(bookKeys: [key], recordIDs: [])
        XCTAssertTrue(journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], deviceID: "B", now: base).queued.isEmpty)
        XCTAssertTrue(journal.pending.isEmpty)
        var other = CloudSyncJournal()
        other.receiveServerDeletion(recordID: records[2].recordID)
        XCTAssertTrue(other.stoppedBookKeys.isEmpty)
    }

    func testOwnWithdrawalEchoDoesNotStopBookAfterLeavingVault() throws {
        let book = Book(title: "왕복", format: .epub, relativePath: "Library/r.epub", fileSizeBytes: 1, addedAt: base)
        let key = CloudSyncBookKey.make(contentSHA256: nil, bookID: book.id)
        let records = try bookRecords(book, key: key, fraction: 0.5)
        let scope = CloudSyncCaptureScope.partial(bookKeys: [key], recordIDs: [])
        var journal = CloudSyncJournal()
        journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], deviceID: "A", now: base)
        journal.captureLocalChanges([], scope: scope, availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base)
        let back = journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], hiddenBookKeys: [], deviceID: "A", now: base)
        XCTAssertEqual(back.queued.count, 3)
        journal.receiveServerDeletion(recordID: records[0].recordID)
        XCTAssertTrue(journal.stoppedBookKeys.isEmpty)
        let meta = try XCTUnwrap(journal.batchEnvelope(for: records[0].recordID, now: base))
        journal.acknowledge(meta, serverSystemFields: nil)
        journal.receiveServerDeletion(recordID: records[0].recordID)
        XCTAssertTrue(journal.stoppedBookKeys.isEmpty)
        let check = try XCTUnwrap(journal.pendingDeletionChecks[records[0].recordID])
        journal.resolveDeletionCheck(recordID: records[0].recordID, generation: check, exists: false)
        XCTAssertEqual(journal.stoppedBookKeys, [key])
    }

    func testIncomingMetaOfHiddenBookQueuesAssetRemoval() throws {
        let digest = String(repeating: "ef", count: 32)
        let book = Book(title: "남의 것", format: .plainText, relativePath: "Library/o.txt", fileSizeBytes: 1, addedAt: base, contentSHA256: digest)
        let key = CloudSyncBookKey.make(contentSHA256: digest, bookID: book.id)
        var journal = CloudSyncJournal()
        journal.captureLocalChanges([], scope: .complete([]), availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base)
        XCTAssertTrue(journal.pendingAssetRemovals.isEmpty)
        let remote = try CloudSyncEnvelope.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: book, bookKey: key), updatedAt: base, deviceID: "B", bookKey: key
        )
        XCTAssertEqual(journal.receive(remote), .revoked)
        XCTAssertEqual(journal.pendingAssetRemovals, [digest + ".txt"])
        XCTAssertTrue(journal.isDeleteDue(remote.recordID, now: base))
    }

    func testOnlyHexDigestsAndSanitizedExtensionsBecomeAssetRemovals() throws {
        func removals(digest: String, fileExtension: String = "epub") throws -> (received: Set<String>, retracted: Set<String>) {
            let book = Book(title: "남의 것", format: .epub, relativePath: "Library/o.epub", fileSizeBytes: 1, addedAt: base)
            let key = CloudSyncBookKey.make(contentSHA256: digest, bookID: book.id)
            var payload = CloudBookMetaPayload(book: book, bookKey: key)
            payload.contentSHA256 = digest
            payload.fileExtension = fileExtension
            let remote = try CloudSyncEnvelope.make(.bookMeta, key: key, payload: payload, updatedAt: base, deviceID: "B", bookKey: key)

            var hidden = CloudSyncJournal()
            hidden.captureLocalChanges([], scope: .complete([]), availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base)
            XCTAssertEqual(hidden.receive(remote), .revoked)
            XCTAssertTrue(hidden.isDeleteDue(remote.recordID, now: base))

            var shared = CloudSyncJournal()
            shared.receive(remote)
            let withdrawal = shared.captureLocalChanges(
                [], scope: .complete([]), availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base
            )
            XCTAssertEqual(withdrawal.deletes, [remote.recordID])
            return (hidden.pendingAssetRemovals, shared.pendingAssetRemovals)
        }

        let hex63 = String(repeating: "a", count: 63)
        let malformed = [
            "", ".", "..", "/", hex63, hex63 + "a0", hex63 + "/", "../" + String(repeating: "a", count: 61),
            "/" + hex63, hex63 + "\n", hex63 + "\u{0}", String(repeating: "g", count: 64),
            String(repeating: "\u{FF10}", count: 64), "../../Documents/Library",
        ]
        for digest in malformed {
            XCTAssertNil(CloudSyncBookKey.assetFileName(contentSHA256: digest, fileExtension: "epub"), digest.debugDescription)
            let observed = try removals(digest: digest)
            XCTAssertTrue(observed.received.isEmpty, digest.debugDescription)
            XCTAssertTrue(observed.retracted.isEmpty, digest.debugDescription)
        }

        let digest = String(repeating: "AB", count: 32)
        let expected: Set<String> = [digest.lowercased() + ".epub"]
        for fileExtension in ["EPUB", "../e/p.u\u{0}b", "\u{0D4E}/e\u{0D4E}.pub"] {
            let observed = try removals(digest: digest, fileExtension: fileExtension)
            XCTAssertEqual(observed.received, expected, fileExtension.debugDescription)
            XCTAssertEqual(observed.retracted, expected, fileExtension.debugDescription)
        }
    }

    func testRecordsOfOtherSchemaVersionsAreIgnored() throws {
        var journal = CloudSyncJournal()
        for version in [1, CloudSyncEnvelope.currentVersion + 1] {
            var envelope = try folder("옛것", id: UUID(), at: 0, device: "B")
            envelope.version = version
            XCTAssertEqual(journal.receive(envelope), .unchanged)
            XCTAssertNil(journal.mirror[envelope.recordID])
        }
        XCTAssertTrue(journal.applyRequests(availableBookKeys: []).isEmpty)
        XCTAssertTrue(journal.pending.isEmpty)
    }

    func testOlderServerVersionIsOverwrittenNewerNever() throws {
        let envelope = try folder("새 형식", id: UUID(), at: 0, device: "A")
        var journal = CloudSyncJournal()
        journal.enqueue(envelope, localDigest: nil)
        XCTAssertTrue(journal.resolveForeignVersion(recordID: envelope.recordID, serverVersion: 1, serverSystemFields: Data([4]), now: base))
        XCTAssertEqual(journal.mirror[envelope.recordID]?.serverSystemFields, Data([4]))
        XCTAssertNotNil(journal.batchEnvelope(for: envelope.recordID, now: base))
        XCTAssertFalse(journal.resolveForeignVersion(
            recordID: envelope.recordID, serverVersion: CloudSyncEnvelope.currentVersion + 1, serverSystemFields: Data([5]), now: base
        ))
        XCTAssertEqual(journal.mirror[envelope.recordID]?.serverSystemFields, Data([4]))
        XCTAssertNil(journal.batchEnvelope(for: envelope.recordID, now: base))
        XCTAssertFalse(journal.resolveForeignVersion(recordID: envelope.recordID, serverVersion: nil, serverSystemFields: Data(), now: base))
    }

    func testCollectionArrivingBeforeItsBooksKeepsMissingMembers() throws {
        let collection = BookCollection(name: "여름", bookIDs: [], createdAt: base, updatedAt: base)
        let present = "sha-" + String(repeating: "11", count: 32)
        let missing = "sha-" + String(repeating: "22", count: 32)
        let added = "sha-" + String(repeating: "33", count: 32)
        let remote = try CloudSyncEnvelope.make(
            .collection, key: CloudSyncEntityKey.make(collection.id),
            payload: CloudCollectionPayload(collection: collection, bookKeys: [present, missing]), updatedAt: base, deviceID: "B"
        )
        var journal = CloudSyncJournal()
        journal.receive(remote)
        let request = try XCTUnwrap(journal.applyRequests(availableBookKeys: [present]).first)
        var appliedCollection = collection
        appliedCollection.updatedAt = base
        let local = try CloudSyncLocalRecord.make(
            .collection, key: CloudSyncEntityKey.make(collection.id),
            payload: CloudCollectionPayload(collection: appliedCollection, bookKeys: [present]), modifiedAt: base, createdAt: base
        )
        journal.markApplied(applied(request.envelope, digest: local.digest, unresolved: CloudSyncUnresolvedReferences(bookKeys: [missing])))
        XCTAssertTrue(journal.applyRequests(availableBookKeys: [present]).isEmpty)

        appliedCollection.updatedAt = base.addingTimeInterval(60)
        let edited = try CloudSyncLocalRecord.make(
            .collection, key: CloudSyncEntityKey.make(collection.id),
            payload: CloudCollectionPayload(collection: appliedCollection, bookKeys: [present, added]),
            modifiedAt: appliedCollection.updatedAt, createdAt: base
        )
        let result = journal.captureLocalChanges(
            [edited], scope: .complete([.collection]), availableBookKeys: [present, added], deviceID: "A", now: base
        )
        XCTAssertEqual(result.queued, [edited.recordID])
        let sent = try XCTUnwrap(journal.batchEnvelope(for: edited.recordID, now: base)).decodePayload(CloudCollectionPayload.self)
        XCTAssertEqual(sent.bookKeys, [present, added, missing])

        XCTAssertEqual(journal.applyRequests(availableBookKeys: [present, added, missing]).map(\.envelope.recordID), [edited.recordID])
    }

    func testBookFolderArrivingLaterIsKeptAndReapplied() throws {
        let folderID = UUID()
        var book = Book(title: "책", format: .epub, relativePath: "Library/c.epub", fileSizeBytes: 1, addedAt: base)
        book.folderID = folderID
        let key = CloudSyncBookKey.make(contentSHA256: nil, bookID: book.id)
        let remote = try CloudSyncEnvelope.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: book, bookKey: key), updatedAt: base, deviceID: "B", bookKey: key
        )
        var journal = CloudSyncJournal()
        journal.receive(remote)
        var local = book
        local.folderID = nil
        let localRecord = try CloudSyncLocalRecord.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: local, bookKey: key), bookKey: key, createdAt: base
        )
        journal.markApplied(applied(remote, digest: localRecord.digest, unresolved: CloudSyncUnresolvedReferences(folderID: folderID)))
        local.title = "새 제목"
        let renamed = try CloudSyncLocalRecord.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: local, bookKey: key), bookKey: key, createdAt: base
        )
        journal.captureLocalChanges([renamed], scope: .partial(bookKeys: [key], recordIDs: []), availableBookKeys: [key], deviceID: "A", now: base)
        let sent = try XCTUnwrap(journal.batchEnvelope(for: renamed.recordID, now: base)).decodePayload(CloudBookMetaPayload.self)
        XCTAssertEqual(sent.title, "새 제목")
        XCTAssertEqual(sent.folderID, folderID)
        XCTAssertTrue(journal.applyRequests(availableBookKeys: [key]).isEmpty)

        let folderRecord = try folderRecord("나중", id: folderID, modified: 0)
        journal.captureLocalChanges([folderRecord], scope: .complete([.folder]), availableBookKeys: [key], deviceID: "A", now: base)
        XCTAssertEqual(journal.applyRequests(availableBookKeys: [key]).map(\.envelope.recordID), [renamed.recordID])
    }

    func testQueueCoalescesAndAcknowledgementReportsNewerEdits() throws {
        let id = UUID()
        var journal = CloudSyncJournal()
        let first = try folder("하나", id: id, at: 0, device: "A")
        let second = try folder("둘", id: id, at: 1, device: "A")
        journal.enqueue(first, localDigest: nil)
        journal.enqueue(second, localDigest: nil)
        XCTAssertEqual(journal.pending.count, 1)
        XCTAssertTrue(journal.acknowledge(first, serverSystemFields: Data([8])))
        XCTAssertEqual(journal.batchEnvelope(for: first.recordID, now: base), second)
        XCTAssertFalse(journal.acknowledge(second, serverSystemFields: Data([9])))
        XCTAssertTrue(journal.pending.isEmpty)
        XCTAssertEqual(journal.mirror[second.recordID]?.serverSystemFields, Data([9]))
    }

    func testFailedSendsBackOffExponentiallyUpToCap() throws {
        let envelope = try folder("재시도", id: UUID(), at: 0, device: "A")
        var journal = CloudSyncJournal()
        journal.enqueue(envelope, localDigest: nil)
        let delays = (1...12).map { _ -> TimeInterval in
            let retry = journal.recordFailure(recordID: envelope.recordID, now: base)
            return retry?.timeIntervalSince(base) ?? -1
        }
        XCTAssertEqual(Array(delays.prefix(5)), [2, 4, 8, 16, 32])
        XCTAssertEqual(delays.last, CloudSyncJournal.maxRetryDelay)
        XCTAssertTrue(delays.allSatisfy { $0 <= CloudSyncJournal.maxRetryDelay })
        XCTAssertNil(journal.batchEnvelope(for: envelope.recordID, now: base))
        XCTAssertEqual(journal.nextRetryDate, base.addingTimeInterval(CloudSyncJournal.maxRetryDelay))
        XCTAssertNil(journal.recordFailure(recordID: "folder.unknown", now: base))
        XCTAssertEqual(CloudSyncJournal.retryDelay(afterAttempts: 1_000), CloudSyncJournal.maxRetryDelay)
    }

    func testPromotionConsumesDeadlineAndKeepsAttempts() throws {
        let envelope = try folder("승격", id: UUID(), at: 0, device: "A")
        var journal = CloudSyncJournal()
        journal.enqueue(envelope, localDigest: nil)
        XCTAssertEqual(journal.promoteDue(now: base).saves, [envelope.recordID])
        journal.recordFailure(recordID: envelope.recordID, now: base)
        XCTAssertTrue(journal.promoteDue(now: base.addingTimeInterval(1)).isEmpty)
        XCTAssertNil(journal.batchEnvelope(for: envelope.recordID, now: base.addingTimeInterval(1)))
        let fresh = try folder("새것", id: UUID(), at: 0, device: "A")
        journal.enqueue(fresh, localDigest: nil)
        XCTAssertEqual(journal.promoteDue(now: base.addingTimeInterval(2), includingFresh: false).saves, [envelope.recordID])
        XCTAssertNil(journal.nextRetryDate)
        XCTAssertEqual(journal.pending[envelope.recordID]?.attempts, 1)
        XCTAssertNotNil(journal.batchEnvelope(for: envelope.recordID, now: base.addingTimeInterval(2)))
        let retry = journal.recordFailure(recordID: envelope.recordID, now: base.addingTimeInterval(2))
        XCTAssertEqual(retry, base.addingTimeInterval(6))
    }

    func testServerRetryAfterIsHonored() throws {
        let envelope = try folder("서버", id: UUID(), at: 0, device: "A")
        var journal = CloudSyncJournal()
        journal.enqueue(envelope, localDigest: nil)
        XCTAssertEqual(journal.recordFailure(recordID: envelope.recordID, now: base, retryAfter: 120), base.addingTimeInterval(120))
        XCTAssertEqual(journal.recordFailure(recordID: envelope.recordID, now: base, retryAfter: 1), base.addingTimeInterval(4))
    }

    func testNewerVersionKeepsRunningRetryDeadline() throws {
        let id = UUID()
        var journal = CloudSyncJournal()
        journal.enqueue(try folder("하나", id: id, at: 0, device: "A"), localDigest: nil)
        let retry = try XCTUnwrap(journal.recordFailure(recordID: CloudSyncRecordKind.folder.recordName(key: CloudSyncEntityKey.make(id)), now: base))
        let newer = try folder("둘", id: id, at: 1, device: "A")
        journal.enqueue(newer, localDigest: nil)
        XCTAssertNil(journal.batchEnvelope(for: newer.recordID, now: base.addingTimeInterval(1)))
        XCTAssertEqual(journal.nextRetryDate, retry)
        XCTAssertEqual(journal.pending[newer.recordID]?.attempts, 1)
        XCTAssertEqual(journal.batchEnvelope(for: newer.recordID, now: retry), newer)

        let stats = try CloudSyncEnvelope.make(
            .readingStats, key: "A", payload: contribution("A", ["2024-03-01": 10]), updatedAt: base, deviceID: "A"
        )
        journal.enqueue(stats, localDigest: nil)
        let statsRetry = try XCTUnwrap(journal.recordFailure(recordID: stats.recordID, now: base))
        let fetched = try CloudSyncEnvelope.make(
            .readingStats, key: "A", payload: contribution("A", ["2024-03-02": 5]), updatedAt: base.addingTimeInterval(2), deviceID: "A"
        )
        guard case .merged = journal.receive(fetched) else { return XCTFail("expected a merge") }
        XCTAssertEqual(journal.pending[stats.recordID]?.notBefore, statsRetry)
    }

    func testRepeatedRecoveryFailuresBackOff() throws {
        let envelope = try folder("영역", id: UUID(), at: 0, device: "A")
        var journal = CloudSyncJournal()
        journal.enqueue(envelope, localDigest: nil)
        XCTAssertTrue(journal.recordRecovery(recordID: envelope.recordID, now: base))
        XCTAssertNotNil(journal.batchEnvelope(for: envelope.recordID, now: base))
        XCTAssertFalse(journal.recordRecovery(recordID: envelope.recordID, now: base))
        XCTAssertEqual(journal.nextRetryDate, base.addingTimeInterval(4))
        XCTAssertNil(journal.batchEnvelope(for: envelope.recordID, now: base))
        _ = journal.promoteDue(now: base.addingTimeInterval(4), includingFresh: false)
        XCTAssertFalse(journal.recordRecovery(recordID: envelope.recordID, now: base.addingTimeInterval(4), retryAfter: 60))
        XCTAssertEqual(journal.nextRetryDate, base.addingTimeInterval(64))
        XCTAssertFalse(journal.recordRecovery(recordID: "folder.unknown", now: base))
    }

    func testDueRecordsFollowApplyOrder() throws {
        var journal = CloudSyncJournal()
        let position = try progress(0.1, at: 0, device: "A")
        let shelf = try folder("폴더", id: UUID(), at: 0, device: "A")
        journal.enqueue(position, localDigest: nil)
        journal.enqueue(shelf, localDigest: nil)
        XCTAssertEqual(journal.promoteDue(now: base).saves, [shelf.recordID, position.recordID])
    }

    func testJournalRoundTripsWithEngineState() throws {
        var journal = CloudSyncJournal()
        journal.enqueue(try folder("저장", id: UUID(), at: 0, device: "A"), localDigest: "abc")
        journal.engineState = Data([0xDE, 0xAD])
        _ = journal.recordFailure(recordID: journal.pending.keys.first!, now: base)
        journal.receiveServerDeletion(recordID: "bookMeta.none")
        let decoded = try CloudSyncCoding.decode(CloudSyncJournal.self, from: CloudSyncCoding.encode(journal))
        XCTAssertEqual(decoded, journal)
        journal.reset()
        XCTAssertNil(journal.engineState)
        XCTAssertTrue(journal.mirror.isEmpty)
    }

    private func contribution(_ device: String, _ seconds: [String: Double], finished: [String: String] = [:]) -> CloudReadingStatsContribution {
        CloudReadingStatsContribution(deviceID: device, secondsByDay: seconds, finishedDayByBook: finished)
    }

    private func date(_ day: Int, hour: Int = 20) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: day, hour: hour)))
    }

    private func seconds(_ stats: ReadingStats) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: stats.logs.map { ($0.day.key, $0.seconds) })
    }

    func testContributionMergeIsIdempotentAndCommutative() {
        let first = contribution("A", ["2024-03-01": 600, "2024-03-02": 100], finished: ["b1": "2024-03-02"])
        let second = contribution("A", ["2024-03-01": 300, "2024-03-03": 50], finished: ["b1": "2024-03-01"])
        let merged = first.merged(with: second)
        XCTAssertEqual(merged, second.merged(with: first))
        XCTAssertEqual(merged.merged(with: second), merged)
        XCTAssertEqual(merged.secondsByDay, ["2024-03-01": 600, "2024-03-02": 100, "2024-03-03": 50])
        XCTAssertEqual(merged.finishedDayByBook, ["b1": "2024-03-01"])
    }

    func testRedeliveredContributionNeverDoubleCounts() throws {
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 300, endingAt: try date(1), calendar: calendar, isPrivate: false)
        let remote = contribution("B", ["2024-03-01": 600])
        XCTAssertTrue(state.merge(remote, localDeviceID: "A"))
        XCTAssertFalse(state.merge(remote, localDeviceID: "A"))
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-01": 900])
        state.merge(contribution("B", ["2024-03-01": 20_000, "2024-03-02": 60]), localDeviceID: "A")
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-01": 20_300, "2024-03-02": 60])
        XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in nil }.secondsByDay, ["2024-03-01": 300])
        XCTAssertTrue(state.merge(contribution("A", ["2024-03-01": 50]), localDeviceID: "A"))
        XCTAssertNil(state.remote["A"])
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-01": 20_300, "2024-03-02": 60])
    }

    func testInterruptedSaveReloadsConsistently() throws {
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 120, endingAt: try date(2), calendar: calendar, isPrivate: false)
        let saved = try CloudSyncCoding.encode(state)
        let remote = contribution("B", ["2024-03-02": 400])
        state.merge(remote, localDeviceID: "A")
        let expected = state.displayStats(calendar: calendar)
        var reloaded = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: saved)
        reloaded.merge(remote, localDeviceID: "A")
        XCTAssertEqual(reloaded.displayStats(calendar: calendar), expected)
        XCTAssertEqual(reloaded, state)
    }

    func testResetHidesHistoryButKeepsContributionTotals() throws {
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 300, endingAt: try date(1), calendar: calendar, isPrivate: false)
        state.merge(contribution("B", ["2024-03-01": 600]), localDeviceID: "A")
        state.reset()
        XCTAssertTrue(state.displayStats(calendar: calendar).logs.isEmpty)
        XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in nil }.secondsByDay, ["2024-03-01": 300])
        state.recordLocal(seconds: 60, endingAt: try date(1, hour: 21), calendar: calendar, isPrivate: false)
        XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in nil }.secondsByDay, ["2024-03-01": 360])
        state.merge(contribution("B", ["2024-03-01": 700]), localDeviceID: "A")
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-01": 160])
        let reloaded = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
        XCTAssertEqual(reloaded, state)
    }

    func testRestoredStatisticsAreNotContributedAgain() throws {
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 100, endingAt: try date(3), calendar: calendar, isPrivate: false)
        state.merge(contribution("B", ["2024-03-03": 500]), localDeviceID: "A")
        let snapshot = state.displayStats(calendar: calendar)
        state.restore(snapshot)
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-03": 600])
        XCTAssertTrue(state.publicDisplayStats(calendar: calendar).logs.isEmpty)
        XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in nil }.secondsByDay, ["2024-03-03": 100])
        state.merge(contribution("B", ["2024-03-03": 500]), localDeviceID: "A")
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-03": 600])
        state.merge(contribution("B", ["2024-03-03": 700]), localDeviceID: "A")
        XCTAssertEqual(seconds(state.publicDisplayStats(calendar: calendar)), ["2024-03-03": 200])
    }

    func testExplicitlyPublicBackupSurvivesRestoreWithoutBeingContributedAgain() throws {
        let end = try date(3)
        let restoredBook = UUID()
        var backupStats = ReadingStats()
        backupStats.record(seconds: 600, endingAt: end, calendar: calendar)
        backupStats.markFinished(bookID: restoredBook, at: end, calendar: calendar)
        let backup = LibraryBackupSnapshot(
            books: [], viewerSettings: ViewerSettings(), readingStats: backupStats, readingStatsProvenance: .publicOnly
        )
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: backup.encodedJSON())
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 40, endingAt: end, calendar: calendar, isPrivate: false)
        state.restore(try XCTUnwrap(decoded.readingStats), provenance: decoded.readingStatsProvenance, calendar: calendar)
        state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
        XCTAssertEqual(state.publicDisplayStats(calendar: calendar), backupStats)

        state.markLocalFinished(bookID: restoredBook, at: end, calendar: calendar)
        state.recordLocal(seconds: 20, endingAt: end, calendar: calendar, isPrivate: false)
        XCTAssertEqual(seconds(state.publicDisplayStats(calendar: calendar)), ["2024-03-03": 620])
        let own = state.ownContribution(deviceID: "A") { _ in "sha-restored" }
        XCTAssertEqual(own.secondsByDay, ["2024-03-03": 60])
        XCTAssertTrue(own.finishedDayByBook.isEmpty)
    }

    func testLockedRestoreIgnoresUnknownStatsAndRetainsPrivateReadingDuringPublicRestore() throws {
        let end = try date(3)
        let vault = UUID()
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 100, endingAt: end, calendar: calendar, isPrivate: true)
        state.markLocalFinished(bookID: vault, at: end, calendar: calendar, isPrivate: true)
        let before = state
        var backupStats = ReadingStats()
        for _ in 0..<6 { backupStats.record(seconds: 14_400, endingAt: end, calendar: calendar) }

        state.restore(backupStats, preservePrivate: true, calendar: calendar)
        XCTAssertEqual(state, before)
        state.restore(backupStats, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
        XCTAssertEqual(seconds(state.publicDisplayStats(calendar: calendar)), ["2024-03-03": 86_400])
        state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))

        let publicBook = UUID()
        var smallerBackup = ReadingStats()
        smallerBackup.record(seconds: 60, endingAt: end, calendar: calendar)
        smallerBackup.markFinished(bookID: publicBook, at: end, calendar: calendar)
        state.restore(smallerBackup, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
        XCTAssertEqual(state.publicDisplayStats(calendar: calendar), smallerBackup)
        let full = state.displayStats(calendar: calendar).summary(now: end, calendar: calendar)
        XCTAssertEqual(full.totalSeconds, 160)
        XCTAssertEqual(full.finishedBookCount, 2)
    }

    func testLockedPublicRestoreKeepsVaultFinishKnownOnlyFromAnotherDevice() throws {
        let end = try date(3)
        let vault = UUID()
        var state = CloudReadingStatsState()
        state.merge(contribution("B", [:], finished: ["sha-vault": "2024-03-03"]), localDeviceID: "A")
        state.resolveFinishedBooks(["sha-vault": vault])
        state.classifyVaultFinishedBooks([vault])
        var backupStats = ReadingStats()
        backupStats.record(seconds: 60, endingAt: end, calendar: calendar)

        state.restore(backupStats, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
        state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))

        XCTAssertEqual(state.publicDisplayStats(calendar: calendar), backupStats)
        XCTAssertTrue(state.displayStats(calendar: calendar).logs.contains { $0.finishedBookIDs.contains(vault) })
    }

    func testCatalogClassificationKeepsLegacyCloudDocumentFinishPrivateAfterDeletionAndReload() throws {
        let end = try date(3)
        let vault = UUID()
        var original = CloudReadingStatsState()
        original.markLocalFinished(bookID: vault, at: end, calendar: calendar)
        original.merge(contribution("B", [:], finished: ["sha-vault": "2024-03-03"]), localDeviceID: "A")
        original.resolveFinishedBooks(["sha-vault": vault])
        var state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(original))
        XCTAssertEqual(state.publicDisplayStats(calendar: calendar).logs.first?.finishedBookIDs, [vault])

        state.classifyVaultFinishedBooks([vault])
        state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
        XCTAssertTrue(state.publicDisplayStats(calendar: calendar).logs.isEmpty)
        XCTAssertEqual(state.displayStats(calendar: calendar).logs.first?.finishedBookIDs, [vault])
        XCTAssertTrue(state.ownContribution(deviceID: "A") { _ in "sha-vault" }.finishedDayByBook.isEmpty)
    }

    func testRestoredFinishedBooksAreNotExported() throws {
        var state = CloudReadingStatsState()
        let restoredBook = UUID()
        var snapshot = ReadingStats()
        snapshot.record(seconds: 200, endingAt: try date(8), calendar: calendar)
        snapshot.markFinished(bookID: restoredBook, at: try date(8), calendar: calendar)
        state.restore(snapshot)
        let fresh = UUID()
        state.markLocalFinished(bookID: fresh, at: try date(9), calendar: calendar)
        state.markLocalFinished(bookID: restoredBook, at: try date(9), calendar: calendar)
        let own = state.ownContribution(deviceID: "A") { id in id == restoredBook ? "sha-restored" : "sha-fresh" }
        XCTAssertEqual(own.finishedDayByBook, ["sha-fresh": "2024-03-09"])
        XCTAssertTrue(own.secondsByDay.isEmpty)
        let shown = state.displayStats(calendar: calendar)
        XCTAssertEqual(Set(shown.logs.flatMap(\.finishedBookIDs)), [restoredBook, fresh])
        let reloaded = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
        XCTAssertEqual(reloaded.ownContribution(deviceID: "A") { id in id == restoredBook ? "sha-restored" : "sha-fresh" }, own)
    }

    func testLegacyStatisticsAreDisplayOnly() throws {
        var plain = ReadingStats()
        let book = UUID()
        plain.record(seconds: 500, endingAt: try date(10), calendar: calendar)
        plain.markFinished(bookID: book, at: try date(10), calendar: calendar)
        var state = try JSONDecoder().decode(CloudReadingStatsState.self, from: JSONEncoder().encode(plain))
        XCTAssertEqual(state.displayStats(calendar: calendar), plain)
        XCTAssertTrue(state.publicDisplayStats(calendar: calendar).logs.isEmpty)
        XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in "sha-x" }, CloudReadingStatsContribution(deviceID: "A"))
        state.recordLocal(seconds: 60, endingAt: try date(10, hour: 21), calendar: calendar, isPrivate: false)
        XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in "sha-x" }.secondsByDay, ["2024-03-10": 60])
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-10": 560])
        XCTAssertEqual(seconds(state.publicDisplayStats(calendar: calendar)), ["2024-03-10": 60])
    }

    func testSecretVaultReadingIsNeverContributed() throws {
        var state = CloudReadingStatsState()
        let vaultBook = UUID()
        let shared = UUID()
        state.recordLocal(seconds: 120, endingAt: try date(4), calendar: calendar, isPrivate: true)
        state.recordLocal(seconds: 60, endingAt: try date(4, hour: 21), calendar: calendar, isPrivate: false)
        state.recordLocal(seconds: 3600, endingAt: try date(6, hour: 0).addingTimeInterval(1800), calendar: calendar, isPrivate: true)
        state.markLocalFinished(bookID: vaultBook, at: try date(4), calendar: calendar, isPrivate: true)
        state.markLocalFinished(bookID: shared, at: try date(4), calendar: calendar)
        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), ["2024-03-04": 180, "2024-03-05": 1800, "2024-03-06": 1800])
        let own = state.ownContribution(deviceID: "A") { $0 == shared ? "sha-shared" : "sha-vault" }
        XCTAssertEqual(own.secondsByDay, ["2024-03-04": 60])
        XCTAssertEqual(own.finishedDayByBook, ["sha-shared": "2024-03-04"])
    }

    func testPublicDisplayFiltersLocalTimeBeforeApplyingRemoteGrowthAtTheDailyCap() throws {
        var state = CloudReadingStatsState()
        for _ in 0..<6 {
            state.recordLocal(seconds: 14_400, endingAt: try date(4), calendar: calendar, isPrivate: true)
        }
        state.recordLocal(seconds: 120, endingAt: try date(5), calendar: calendar, isPrivate: true)
        state.recordLocal(seconds: 60, endingAt: try date(5), calendar: calendar, isPrivate: false)
        state.recordLocal(seconds: 80, endingAt: try date(6), calendar: calendar, isPrivate: true)
        state.merge(contribution("B", ["2024-03-04": 600, "2024-03-05": 100]), localDeviceID: "A")

        XCTAssertEqual(seconds(state.displayStats(calendar: calendar)), [
            "2024-03-04": 86_400, "2024-03-05": 280, "2024-03-06": 80
        ])
        XCTAssertEqual(seconds(state.publicDisplayStats(calendar: calendar)), ["2024-03-04": 600, "2024-03-05": 160])
    }

    func testPublicDisplayOmitsCompactedRestoredHistoryWithUnknownProvenance() throws {
        let json = """
        {"version":1,"logs":[],"archive":{"through":{"year":2024,"month":3,"day":1},"seconds":900,
        "finishedBookIDs":["00000000-0000-0000-0000-000000000001"]}}
        """
        var state = CloudReadingStatsState()
        state.restore(try JSONDecoder().decode(ReadingStats.self, from: Data(json.utf8)))
        let today = try date(5)

        let full = state.displayStats(calendar: calendar).summary(now: today, calendar: calendar)
        XCTAssertEqual(full.totalSeconds, 900)
        XCTAssertEqual(full.finishedBookCount, 1)
        let publicOnly = state.publicDisplayStats(calendar: calendar).summary(now: today, calendar: calendar)
        XCTAssertEqual(publicOnly.totalSeconds, 0)
        XCTAssertEqual(publicOnly.finishedBookCount, 0)
    }

    func testPrivateFinishStaysHiddenAfterRereadingResolutionAndReloadUntilReset() throws {
        var state = CloudReadingStatsState()
        let vault = UUID()
        let publicBook = UUID()
        state.markLocalFinished(bookID: vault, at: try date(4), calendar: calendar)
        state.markLocalFinished(bookID: vault, at: try date(5), calendar: calendar, isPrivate: true)
        state.markLocalFinished(bookID: vault, at: try date(6), calendar: calendar)
        state.markLocalFinished(bookID: publicBook, at: try date(5), calendar: calendar)
        state.merge(contribution("B", [:], finished: ["sha-vault": "2024-03-07"]), localDeviceID: "A")
        state.resolveFinishedBooks(["sha-vault": vault])
        state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))

        XCTAssertEqual(state.displayStats(calendar: calendar).logs.map(\.finishedBookIDs), [[vault], [publicBook]])
        XCTAssertEqual(state.publicDisplayStats(calendar: calendar).logs.map(\.finishedBookIDs), [[publicBook]])
        state.reset()
        XCTAssertTrue(state.publicDisplayStats(calendar: calendar).logs.isEmpty)
        state.markLocalFinished(bookID: vault, at: try date(8), calendar: calendar)
        XCTAssertEqual(state.publicDisplayStats(calendar: calendar).logs.map(\.finishedBookIDs), [[vault]])
    }

    func testOtherDevicesFinishedBookIsShownOnceResolved() throws {
        var state = CloudReadingStatsState()
        state.merge(contribution("B", [:], finished: ["sha-y": "2024-05-05"]), localDeviceID: "A")
        XCTAssertEqual(state.unresolvedFinishedBookKeys, ["sha-y"])
        XCTAssertTrue(state.displayStats(calendar: calendar).logs.isEmpty)
        let book = UUID()
        XCTAssertTrue(state.resolveFinishedBooks(["sha-y": book]))
        let stats = state.displayStats(calendar: calendar)
        XCTAssertEqual(stats.logs.first?.finishedBookIDs, [book])
        XCTAssertEqual(stats.logs.first?.day.key, "2024-05-05")
        XCTAssertTrue(state.unresolvedFinishedBookKeys.isEmpty)
    }

    func testStatisticsDocumentStaysReadableAsPlainStatistics() throws {
        var state = CloudReadingStatsState()
        state.recordLocal(seconds: 90, endingAt: try date(7), calendar: calendar, isPrivate: true)
        state.merge(contribution("B", ["2024-03-07": 10]), localDeviceID: "A")
        let data = try CloudSyncCoding.encode(state)
        XCTAssertEqual(try JSONDecoder().decode(ReadingStats.self, from: data), state.local)
        let plain = try JSONEncoder().encode(state.local)
        let upgraded = try JSONDecoder().decode(CloudReadingStatsState.self, from: plain)
        XCTAssertEqual(upgraded.local, state.local)
        XCTAssertTrue(upgraded.remote.isEmpty)
    }

    func testStatsEnvelopesMergeInsteadOfReplacing() throws {
        let older = try CloudSyncEnvelope.make(
            .readingStats, key: "B", payload: contribution("B", ["2024-03-01": 500]), updatedAt: base, deviceID: "B"
        )
        let newer = try CloudSyncEnvelope.make(
            .readingStats, key: "B", payload: contribution("B", ["2024-03-02": 40]), updatedAt: base.addingTimeInterval(9),
            deviceID: "B"
        )
        guard case let .merged(combined) = CloudSyncConflictResolver.resolve(local: older, remote: newer) else {
            return XCTFail("expected a merge")
        }
        XCTAssertEqual(
            try combined.decodePayload(CloudReadingStatsContribution.self).secondsByDay,
            ["2024-03-01": 500, "2024-03-02": 40]
        )
        guard case let .merged(reverse) = CloudSyncConflictResolver.resolve(local: newer, remote: older) else {
            return XCTFail("expected a merge")
        }
        XCTAssertEqual(reverse, combined)
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: combined, remote: older), .keepLocal(combined))
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: older, remote: combined), .acceptRemote(combined))
    }

    func testBookKeysPreferContentDigest() {
        let id = UUID()
        let digest = String(repeating: "AB", count: 32)
        XCTAssertEqual(CloudSyncBookKey.make(contentSHA256: digest, bookID: id), "sha-" + digest.lowercased())
        XCTAssertEqual(CloudSyncBookKey.make(contentSHA256: "nothex", bookID: id), "id-" + id.uuidString.lowercased())
        XCTAssertEqual(CloudSyncBookKey.contentSHA256(of: "sha-" + digest.lowercased()), digest.lowercased())
        XCTAssertEqual(CloudSyncBookKey.assetFileName(contentSHA256: digest, fileExtension: "EPUB"), digest.lowercased() + ".epub")
        XCTAssertEqual(CloudSyncRecordKind(recordType: "ReadingProgress"), .readingProgress)
        XCTAssertEqual(CloudSyncDigest.hex(of: Data()), "cbf29ce484222325")
        XCTAssertEqual(CloudSyncEntityKey.id(in: "folder." + CloudSyncEntityKey.make(id), kind: .folder), id)
    }

    func testPartialCapturePreservesHiddenBooksAndBlocksDirectEnqueue() throws {
        let book = Book(title: "Secret", format: .epub, relativePath: "Library/s.epub", fileSizeBytes: 1, addedAt: base)
        let key = CloudSyncBookKey.make(contentSHA256: nil, bookID: book.id)
        let records = try bookRecords(book, key: key, fraction: 0.4)
        let scope = CloudSyncCaptureScope.partial(bookKeys: [key], recordIDs: [])
        var journal = CloudSyncJournal()
        journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], hiddenBookKeys: [], deviceID: "A", now: base)
        let withdrawn = journal.captureLocalChanges([], scope: scope, availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base)
        XCTAssertEqual(withdrawn.deletes.count, 3)

        let otherCapture = journal.captureLocalChanges(records, scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [key], deviceID: "A", now: base)
        XCTAssertTrue(otherCapture.queued.isEmpty)
        XCTAssertEqual(journal.hiddenBookKeys, [key])

        let envelope = try CloudSyncEnvelope.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: book, bookKey: key), updatedAt: base, deviceID: "A", bookKey: key
        )
        journal.enqueue(envelope, localDigest: "d")
        XCTAssertNil(journal.batchEnvelope(for: envelope.recordID, now: base))
        XCTAssertTrue(journal.isDeleteDue(envelope.recordID, now: base))
    }

    func testStaleDeleteAckDoesNotClearNewerVaultDelete() throws {
        let book = Book(title: "Toggle", format: .epub, relativePath: "Library/t.epub", fileSizeBytes: 1, addedAt: base)
        let key = CloudSyncBookKey.make(contentSHA256: nil, bookID: book.id)
        let records = try bookRecords(book, key: key, fraction: 0.5)
        let scope = CloudSyncCaptureScope.partial(bookKeys: [key], recordIDs: [])
        var journal = CloudSyncJournal()
        journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], hiddenBookKeys: [], deviceID: "A", now: base)
        let first = journal.captureLocalChanges([], scope: scope, availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base)
        let metaID = try XCTUnwrap(first.deletes.first)
        let firstGen = try XCTUnwrap(journal.pendingDeleteGeneration(for: metaID))

        journal.captureLocalChanges(records, scope: scope, availableBookKeys: [key], hiddenBookKeys: [], deviceID: "A", now: base.addingTimeInterval(10))
        _ = journal.captureLocalChanges([], scope: scope, availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: base.addingTimeInterval(20))
        let secondGen = try XCTUnwrap(journal.pendingDeleteGeneration(for: metaID))
        XCTAssertNotEqual(firstGen, secondGen)

        journal.acknowledgeDelete(recordID: metaID, generation: firstGen)
        XCTAssertTrue(journal.isDeleteDue(metaID, now: base.addingTimeInterval(20)))
        journal.acknowledgeDelete(recordID: metaID, generation: secondGen)
        XCTAssertFalse(journal.isDeleteDue(metaID, now: base.addingTimeInterval(20)))
    }

    func testPopulatedStatsInitializerDefaultsUnknownProvenanceToPrivateAndScrubsWithdrawnKeys() throws {
        var raw = ReadingStats()
        let bookID = UUID()
        raw.record(seconds: 120, endingAt: try date(7), calendar: calendar)
        raw.markFinished(bookID: bookID, at: try date(7), calendar: calendar)
        let state = CloudReadingStatsState(local: raw)
        let own = state.ownContribution(deviceID: "A") { _ in "sha-legacy" }
        XCTAssertTrue(own.secondsByDay.isEmpty)
        XCTAssertTrue(own.finishedDayByBook.isEmpty)

        var active = CloudReadingStatsState()
        active.markLocalFinished(bookID: bookID, at: try date(7), calendar: calendar, isPrivate: false)
        XCTAssertEqual(active.ownContribution(deviceID: "A") { _ in "sha-secret" }.finishedDayByBook["sha-secret"], "2024-03-07")
        active.withdrawBooks(keys: ["sha-secret"], ids: [bookID])
        active.merge(contribution("B", [:], finished: ["sha-secret": "2024-03-07"]), localDeviceID: "A")
        XCTAssertNil(active.ownContribution(deviceID: "A") { _ in "sha-secret" }.finishedDayByBook["sha-secret"])
        XCTAssertNil(active.remote["B"]?.finishedDayByBook["sha-secret"])
    }
}
