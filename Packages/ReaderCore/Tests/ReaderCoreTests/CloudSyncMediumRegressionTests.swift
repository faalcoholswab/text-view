import Foundation
import XCTest
@testable import ReaderCore

final class CloudSyncMediumRegressionTests: XCTestCase {
    private let monday = "2026-11-23"
    private let wednesday = "2026-11-25"
    private let key = "book-k"

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func noon(_ day: String) throws -> Date {
        try XCTUnwrap(CloudReadingStatsState.dayInterval(day, calendar: calendar)).start.addingTimeInterval(43_200)
    }

    private func reload<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    func testDelayedWithdrawalChecksTheRepublishedRecordBeforeStoppingSync() throws {
        let id = CloudSyncRecordKind.bookMeta.recordName(key: key)
        let first = CloudSyncEnvelope(
            recordID: id, recordKind: .bookMeta, updatedAt: try noon(monday),
            deviceID: "A", bookKey: key, payload: Data([1])
        )
        var journal = CloudSyncJournal()
        journal.receive(first)
        let scope = CloudSyncCaptureScope.partial(bookKeys: [], recordIDs: [])
        let withdrawal = journal.captureLocalChanges(
            [], scope: scope, availableBookKeys: [], hiddenBookKeys: [key], deviceID: "A", now: first.updatedAt
        )
        XCTAssertEqual(withdrawal.deletes, [id])
        let deleteGeneration = try XCTUnwrap(journal.pendingDeleteGeneration(for: id))
        journal.acknowledgeDelete(recordID: id, generation: deleteGeneration)
        let republished = CloudSyncEnvelope(
            recordID: id, recordKind: .bookMeta, updatedAt: try noon(wednesday),
            deviceID: "A", bookKey: key, payload: Data([2])
        )
        journal.captureLocalChanges(
            [], scope: scope, availableBookKeys: [key], hiddenBookKeys: [], deviceID: "A", now: republished.updatedAt
        )
        journal.enqueue(republished, localDigest: nil)
        let saveGeneration = try XCTUnwrap(journal.pendingUploadGeneration(for: id))
        journal.acknowledge(republished, serverSystemFields: Data([3]), generation: saveGeneration)
        journal = try reload(journal)

        journal.receiveServerDeletion(recordID: id)
        XCTAssertEqual(journal.liveEnvelopes(of: .bookMeta), [republished])
        XCTAssertFalse(journal.stoppedBookKeys.contains(key))
        journal = try reload(journal)
        let oldCheck = try XCTUnwrap(journal.pendingDeletionChecks[id])
        journal.receive(republished)
        journal.resolveDeletionCheck(recordID: id, generation: oldCheck, exists: false)
        let currentCheck = try XCTUnwrap(journal.pendingDeletionChecks[id])
        journal.resolveDeletionCheck(recordID: id, generation: currentCheck, exists: true)
        XCTAssertEqual(journal.liveEnvelopes(of: .bookMeta), [republished])
        XCTAssertFalse(journal.stoppedBookKeys.contains(key))

        func child(_ name: String) -> CloudSyncEnvelope {
            CloudSyncEnvelope(
                recordID: CloudSyncRecordKind.annotation.recordName(key: name), recordKind: .annotation,
                updatedAt: republished.updatedAt, deviceID: "B", bookKey: key, payload: Data(name.utf8)
            )
        }
        let stale = child("old-child"), fresh = child("new-child")
        journal.receiveServerDeletion(recordID: id)
        journal.receive(stale)
        let nextPublication = CloudSyncEnvelope(
            recordID: id, recordKind: .bookMeta, updatedAt: republished.updatedAt.addingTimeInterval(1),
            deviceID: "A", bookKey: key, payload: Data([4])
        )
        journal.receive(nextPublication)
        journal.receiveServerDeletion(recordID: id)
        journal.receive(fresh)
        XCTAssertNil(journal.mirror[fresh.recordID])
        let actualDeletion = try XCTUnwrap(journal.pendingDeletionChecks[id])
        journal.resolveDeletionCheck(recordID: id, generation: actualDeletion, exists: false)
        XCTAssertTrue(journal.stoppedBookKeys.contains(key))
        XCTAssertNil(journal.mirror[id])
        journal.receive(republished)
        XCTAssertNil(journal.mirror[stale.recordID])
        XCTAssertEqual(journal.mirror[fresh.recordID]?.envelope, fresh)
    }

    func testBackupCreditsEachDeviceRegardlessOfRestoreAndFetchOrder() throws {
        let old = CloudReadingStatsContribution(deviceID: "B", secondsByDay: [monday: 60])
        let grown = CloudReadingStatsContribution(deviceID: "B", secondsByDay: [monday: 75])
        let independent = CloudReadingStatsContribution(deviceID: "C", secondsByDay: [monday: 20])
        var source = CloudReadingStatsState()
        source.merge(old, localDeviceID: "A")
        let backup = try reload(source.backupSnapshot(includeVault: false, calendar: calendar))
        for fetchFirst in [false, true] {
            var destination = CloudReadingStatsState()
            if fetchFirst { destination.merge(grown, localDeviceID: "A") }
            destination.restore(backup, provenance: .publicOnly, calendar: calendar)
            destination = try reload(destination)
            if !fetchFirst {
                destination.merge(old, localDeviceID: "A")
                XCTAssertEqual(destination.displayStats(calendar: calendar).logs.first?.seconds, 60)
                destination.merge(grown, localDeviceID: "A")
            }
            destination.merge(independent, localDeviceID: "A")
            XCTAssertEqual(destination.publicDisplayStats(calendar: calendar).logs.first?.seconds, 95)
            let upload = destination.prepareOwnContribution(deviceID: "A", capturedAt: try noon(monday)) { _ in nil }
            XCTAssertTrue(upload.secondsByDay.isEmpty)
        }
    }

    func testRecoveredOwnTimeCreditsNewReadingOnce() throws {
        let initial = CloudReadingStatsContribution(deviceID: "A", secondsByDay: [monday: 100])
        let end = try noon(monday)
        for cloud in [initial, initial.versioned(at: end.addingTimeInterval(-20))] {
            var owner = CloudReadingStatsState()
            owner.merge(cloud, localDeviceID: "A")
            owner = try reload(owner)
            owner.recordLocal(seconds: 10, endingAt: end, calendar: calendar, isPrivate: false)
            let upload = owner.prepareOwnContribution(deviceID: "A", capturedAt: end) { _ in nil }
            var peer = CloudReadingStatsState()
            peer.merge(cloud, localDeviceID: "B")
            peer.merge(upload, localDeviceID: "B")
            XCTAssertEqual(peer.displayStats(calendar: calendar).logs.first?.seconds, 110)
            XCTAssertEqual(upload.discardingVersions(through: end.addingTimeInterval(-1)).secondsByDay, [monday: 10])
            owner.merge(upload, localDeviceID: "A")
            XCTAssertEqual(owner.prepareOwnContribution(deviceID: "A", capturedAt: end.addingTimeInterval(1)) { _ in nil }, upload)
        }
    }

    func testOfflineFinishSurvivesResetUntilItsBookKeyResolves() throws {
        let book = UUID(), privateBook = UUID()
        let end = try noon(monday)
        var owner = CloudReadingStatsState()
        owner.markLocalFinished(bookID: book, at: end, calendar: calendar)
        owner.markLocalFinished(bookID: privateBook, at: end, calendar: calendar, isPrivate: true)
        owner.reset()
        owner = try reload(owner)
        XCTAssertTrue(owner.displayStats(calendar: calendar).allFinishedBookIDs.isEmpty)
        XCTAssertTrue(owner.prepareOwnContribution(deviceID: "A", capturedAt: end) { _ in nil }.finishedDayByBook.isEmpty)
        XCTAssertTrue(owner.localFinishedBookIDs.contains(book))
        let upload = owner.prepareOwnContribution(deviceID: "A", capturedAt: end) { $0 == book ? self.key : "private" }
        XCTAssertEqual(upload.finishedDayByBook, [key: monday])
    }

    func testRestoringWithdrawnBookKeepsItsRemoteResetBaseline() throws {
        let book = UUID()
        let finish = CloudReadingStatsContribution(deviceID: "B", finishedDayByBook: [key: monday])
        var state = CloudReadingStatsState()
        state.merge(finish, localDeviceID: "A")
        state.resolveFinishedBooks([key: book])
        XCTAssertTrue(state.displayStats(calendar: calendar).allFinishedBookIDs.contains(book))
        state.reset()
        state.withdrawBooks(keys: [key], ids: [book])
        state = try reload(state)
        state.restoreWithdrawnBooks(keys: [key], ids: [book])
        state.merge(finish, localDeviceID: "A")
        XCTAssertTrue(state.displayStats(calendar: calendar).allFinishedBookIDs.isEmpty)
        XCTAssertTrue(state.ownContribution(deviceID: "A") { _ in self.key }.finishedDayByBook.isEmpty)
    }

    func testPublicRestoreKeepsUnmatchedResolvedRemoteFinish() throws {
        let kept = UUID(), hidden = UUID(), fromBackup = UUID()
        var state = CloudReadingStatsState()
        state.merge(.init(deviceID: "B", finishedDayByBook: [key: monday, "hidden": monday]), localDeviceID: "A")
        state.resolveFinishedBooks([key: kept, "hidden": hidden])
        state.classifyVaultFinishedBooks([hidden])
        var backup = ReadingStats()
        backup.markFinished(bookID: fromBackup, at: try noon(wednesday), calendar: calendar)
        state.restore(backup, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
        state = try reload(state)
        let visible = state.publicDisplayStats(calendar: calendar)
        XCTAssertEqual(visible.allFinishedBookIDs, [kept, fromBackup])
        XCTAssertEqual(visible.logs.first(where: { $0.finishedBookIDs.contains(kept) })?.day.key, monday)
        XCTAssertTrue(state.ownContribution(deviceID: "A") { _ in self.key }.finishedDayByBook.isEmpty)
    }

    func testDevicesDisplayEarliestResolvedFinishAfterExchange() throws {
        let book = UUID()
        var a = CloudReadingStatsState(), b = CloudReadingStatsState()
        a.markLocalFinished(bookID: book, at: try noon(wednesday), calendar: calendar)
        b.markLocalFinished(bookID: book, at: try noon(monday), calendar: calendar)
        let later = a.ownContribution(deviceID: "A") { _ in self.key }
        let earlier = b.ownContribution(deviceID: "B") { _ in self.key }
        a.merge(earlier, localDeviceID: "A")
        b.merge(later, localDeviceID: "B")
        a.resolveFinishedBooks([key: book])
        b.resolveFinishedBooks([key: book])
        for device in [a, b] {
            for stats in [device.displayStats(calendar: calendar), device.publicDisplayStats(calendar: calendar)] {
                XCTAssertEqual(stats.logs.filter { $0.finishedBookIDs.contains(book) }.map(\.day.key), [monday])
            }
        }
        XCTAssertEqual(a.ownContribution(deviceID: "A") { _ in self.key }, later)
    }

    func testBackupBeforeFirstSyncRecognizesOnlyItsSourceUpload() throws {
        let end = try noon(monday)
        var source = CloudReadingStatsState()
        source.recordLocal(seconds: 60, endingAt: end, calendar: calendar, isPrivate: false)
        let backup = try reload(source.backupSnapshot(includeVault: false, calendar: calendar))
        source = try reload(source)
        let original = source.prepareOwnContribution(deviceID: "A", capturedAt: end) { _ in nil }
        var other = CloudReadingStatsState()
        other.recordLocal(seconds: 60, endingAt: end, calendar: calendar, isPrivate: false)
        let independent = other.prepareOwnContribution(deviceID: "C", capturedAt: end) { _ in nil }
        source.merge(original, localDeviceID: "A")
        source.recordLocal(seconds: 15, endingAt: end.addingTimeInterval(15), calendar: calendar, isPrivate: false)
        let growth = source.prepareOwnContribution(deviceID: "A", capturedAt: end.addingTimeInterval(15)) { _ in nil }
        for fetchFirst in [false, true] {
            var destination = CloudReadingStatsState()
            if fetchFirst { destination.merge(try reload(original), localDeviceID: "B") }
            destination.restore(backup, provenance: .publicOnly, calendar: calendar)
            destination = try reload(destination)
            destination.merge(original, localDeviceID: "B")
            XCTAssertEqual(destination.publicDisplayStats(calendar: calendar).logs.first?.seconds, 60)
            destination.merge(independent, localDeviceID: "B")
            destination.merge(try reload(original.merged(with: growth)), localDeviceID: "B")
            XCTAssertEqual(destination.displayStats(calendar: calendar).logs.first?.seconds, 135)
        }
    }

    func testOfflineReadingAndRecoveredOwnTimeAreAdditiveInEitherOrder() throws {
        let end = try noon(monday)
        for seconds in [5.0, 100.0] {
            let prior = CloudReadingStatsContribution(deviceID: "A", secondsByDay: [monday: seconds])
            for cloud in [prior, prior.versioned(at: end.addingTimeInterval(-60))] {
                for (fetchFirst, prepareOffline) in [(true, false), (false, false), (false, true)] {
                    var owner = CloudReadingStatsState()
                    if fetchFirst { owner.merge(cloud, localDeviceID: "A") }
                    owner.recordLocal(seconds: 10, endingAt: end, calendar: calendar, isPrivate: false)
                    var received = cloud
                    if prepareOffline {
                        let prepared = owner.prepareOwnContribution(deviceID: "A", capturedAt: end) { _ in nil }
                        received = try reload(cloud.merged(with: prepared))
                    }
                    owner = try reload(owner)
                    owner.merge(received, localDeviceID: "A")
                    let upload = owner.prepareOwnContribution(deviceID: "A", capturedAt: end.addingTimeInterval(5)) { _ in nil }
                    XCTAssertEqual(upload.secondsByDay, [monday: seconds + 10])
                    XCTAssertEqual(upload.discardingVersions(through: end.addingTimeInterval(-1)).secondsByDay, [monday: 10])
                    owner = try reload(owner)
                    owner.merge(upload, localDeviceID: "A")
                    owner = try reload(owner)
                    XCTAssertEqual(owner.prepareOwnContribution(deviceID: "A", capturedAt: end.addingTimeInterval(10)) { _ in nil }, upload)
                }
            }
        }
    }

    func testDuplicatePendingDeletionReplaysChildAfterConfirmedAbsence() throws {
        let id = CloudSyncRecordKind.bookMeta.recordName(key: key)
        let meta = CloudSyncEnvelope(recordID: id, recordKind: .bookMeta, updatedAt: try noon(monday),
                                     deviceID: "A", bookKey: key, payload: Data([1]))
        let child = CloudSyncEnvelope(recordID: CloudSyncRecordKind.annotation.recordName(key: "new"),
                                      recordKind: .annotation, updatedAt: try noon(wednesday),
                                      deviceID: "B", bookKey: key, payload: Data([2]))
        var published = CloudSyncJournal()
        published.receive(meta)
        for hidden in [Set([key]), Set<String>()] {
            published.captureLocalChanges([], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [key],
                                          hiddenBookKeys: hidden, deviceID: "A", now: meta.updatedAt)
        }
        published.enqueue(meta, localDigest: nil)
        published.acknowledge(meta, serverSystemFields: nil)
        for (repeatMetadata, repeatNotice) in [(false, false), (false, true), (true, true)] {
            var journal = published
            journal.receiveServerDeletion(recordID: id)
            journal.receive(child, serverSystemFields: Data([3]))
            journal = try reload(journal)
            if repeatMetadata { journal.receive(meta) }
            if repeatNotice {
                let inFlight = try XCTUnwrap(journal.pendingDeletionChecks[id])
                journal.receiveServerDeletion(recordID: id)
                journal.resolveDeletionCheck(recordID: id, generation: inFlight, exists: true)
            }
            let lookup = try XCTUnwrap(journal.pendingDeletionChecks[id])
            journal.resolveDeletionCheck(recordID: id, generation: lookup, exists: false)
            XCTAssertTrue(journal.stoppedBookKeys.contains(key))
            XCTAssertNil(journal.mirror[child.recordID])
            journal.receive(meta)
            XCTAssertEqual(journal.mirror[child.recordID]?.envelope, child)
            XCTAssertEqual(journal.mirror[child.recordID]?.serverSystemFields, Data([3]))
        }
    }

    func testClockSkewedRepublicationDiscardsStaleAnnotationAfterSecondDeletion() throws {
        let id = CloudSyncRecordKind.bookMeta.recordName(key: key)
        let time = try noon(monday)
        let metadata = CloudSyncEnvelope(
            recordID: id, recordKind: .bookMeta, updatedAt: time, deviceID: "A", bookKey: key, payload: Data([1])
        )
        var journal = CloudSyncJournal()
        journal.receive(metadata)
        for hidden in [Set([key]), Set<String>()] {
            journal.captureLocalChanges(
                [], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [key],
                hiddenBookKeys: hidden, deviceID: "A", now: time
            )
        }
        journal.enqueue(metadata, localDigest: nil)
        journal.acknowledge(metadata, serverSystemFields: Data([1]))

        func annotation(_ name: String) -> CloudSyncEnvelope {
            CloudSyncEnvelope(
                recordID: CloudSyncRecordKind.annotation.recordName(key: name), recordKind: .annotation,
                updatedAt: time, deviceID: "B", bookKey: key, payload: Data(name.utf8)
            )
        }
        let stale = annotation("stale"), fresh = annotation("fresh")
        journal.receiveServerDeletion(recordID: id)
        journal.receive(stale)
        let skewed = CloudSyncEnvelope(
            recordID: id, recordKind: .bookMeta, updatedAt: time.addingTimeInterval(-60),
            deviceID: "B", bookKey: key, payload: Data([2])
        )
        XCTAssertEqual(journal.receive(skewed, serverSystemFields: Data([2])), .keepLocal(metadata))
        journal.receiveServerDeletion(recordID: id)
        journal.receive(fresh)
        let check = try XCTUnwrap(journal.pendingDeletionChecks[id])
        journal.resolveDeletionCheck(recordID: id, generation: check, exists: false)
        XCTAssertTrue(journal.stoppedBookKeys.contains(key))
        journal.receive(metadata, serverSystemFields: Data([3]))
        let requests = journal.applyRequests(availableBookKeys: [key]).map(\.envelope)
        XCTAssertEqual(requests.filter { $0.recordKind == .annotation }, [fresh])
    }

    func testPrivateRereadKeepsCarriedPublicFinishAfterLeavingVault() throws {
        var owner = CloudReadingStatsState()
        let book = UUID()
        owner.markLocalFinished(bookID: book, at: try noon(monday), calendar: calendar)
        owner.reset()
        owner.withdrawBooks(keys: [key], ids: [book])
        owner.markLocalFinished(bookID: book, at: try noon(wednesday), calendar: calendar, isPrivate: true)
        XCTAssertTrue(owner.ownContribution(deviceID: "A") { _ in self.key }.finishedDayByBook.isEmpty)
        owner = try reload(owner)
        owner.restoreWithdrawnBooks(keys: [key], ids: [book])
        XCTAssertTrue(owner.publicDisplayStats(calendar: calendar).allFinishedBookIDs.isEmpty)
        XCTAssertEqual(owner.ownContribution(deviceID: "A") { _ in self.key }.finishedDayByBook, [key: monday])
        owner.reset()
        let upload = owner.prepareOwnContribution(deviceID: "A", capturedAt: try noon(wednesday)) { _ in self.key }
        XCTAssertEqual(upload.finishedDayByBook, [key: monday])
    }

    func testArchivedRemoteFinishPreservesEarliestDisplayableDay() throws {
        let data = Data(#"{"archive":{"through":{"year":2026,"month":11,"day":23}}}"#.utf8)
        let archived = try JSONDecoder().decode(ReadingStats.self, from: data)
        let book = UUID()
        let early = CloudReadingStatsContribution(deviceID: "B", finishedDayByBook: [key: monday])
        let dated = CloudReadingStatsContribution(deviceID: "C", finishedDayByBook: [key: wednesday])
        for laterIsLocal in [true, false] {
            var state = CloudReadingStatsState(local: archived, provenance: .publicOnly)
            if laterIsLocal {
                state.markLocalFinished(bookID: book, at: try noon(wednesday), calendar: calendar)
            } else {
                state.merge(dated, localDeviceID: "A")
            }
            state.merge(early, localDeviceID: "A")
            state.resolveFinishedBooks([key: book])
            let display = state.displayStats(calendar: calendar)
            XCTAssertEqual(display.logs.filter { $0.finishedBookIDs.contains(book) }.map(\.day.key), [wednesday])
            XCTAssertEqual(display.summary(now: try noon(wednesday), calendar: calendar).finishedBookCount, 1)
        }
    }
}
