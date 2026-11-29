import Foundation
import XCTest
@testable import ReaderCore

final class CloudSyncHighSeverityRegressionTests: XCTestCase {
    private let bookKey = "book-k"
    private let monday = "2026-11-23"
    private let tuesday = "2026-11-24"

    func testCaptureKeepsAppliedTombstoneAndAdvancesClockSkewedEdit() throws {
        let old = annotation("old", at: 10)
        let staleCopy = localAnnotation(old)
        let tombstone = old.tombstone(at: date(20), deviceID: "A")
        var receiver = CloudSyncJournal()
        receiver.receive(tombstone)
        XCTAssertTrue(receiver.markApplied(CloudSyncApplyOutcome(
            appliedEnvelope: tombstone, localDigest: nil, unresolved: nil
        )))

        let staleCapture = capture(staleCopy, in: &receiver, at: 22)
        XCTAssertTrue(staleCapture.queued.isEmpty)
        XCTAssertNil(receiver.pending[old.recordID])
        XCTAssertEqual(receiver.applyRequests(availableBookKeys: [bookKey]).map(\.envelope), [tombstone])

        let fetched = annotation("cloud", at: 20)
        var editor = CloudSyncJournal()
        editor.receive(fetched)
        XCTAssertTrue(editor.markApplied(CloudSyncApplyOutcome(
            appliedEnvelope: fetched, localDigest: localAnnotation(fetched).digest, unresolved: nil
        )))
        let edit = localAnnotation(annotation("edited on B", at: 15))
        XCTAssertEqual(capture(edit, in: &editor, at: 15).queued, [fetched.recordID])
        let upload = try XCTUnwrap(editor.batchEnvelope(for: fetched.recordID, now: date(15)))
        XCTAssertEqual(upload.payload, edit.payload)
        XCTAssertGreaterThan(upload.updatedAt, fetched.updatedAt)
        XCTAssertEqual(CloudSyncConflictResolver.preferred(fetched, upload), upload)
    }

    func testStatisticsDeletionPrunesOlderValuesInEveryDeliveryOrder() throws {
        let original = try statistics(at: 10, seconds: [monday: 60], withProvenance: true)
        let deleted = original.tombstone(at: date(20), deviceID: "B")
        let recreated = try statistics(at: 30, seconds: [tuesday: 120], withProvenance: true)
        let winner = CloudSyncConflictResolver.preferred(deleted, recreated)
        for order in permutations([original, deleted, recreated]) {
            for boundaries in 0..<(1 << (order.count - 1)) {
                let (journal, state) = try deliver(order, applyingAfter: boundaries)
                XCTAssertEqual(journal.liveEnvelopes(of: .readingStats), [winner])
                XCTAssertEqual(state.remote["A"]?.secondsByDay, [tuesday: 120])
                XCTAssertEqual(state.remote["A"]?.deletionCutoff, date(20))
                XCTAssertEqual(CloudSyncConflictResolver.preferred(winner, winner), winner)
            }
        }
    }

    func testLegacyStatisticsRewriteCannotResurrectDeletedValues() throws {
        let original = try statistics(at: 10, seconds: [monday: 60])
        let deleted = original.tombstone(at: date(20), deviceID: "B")
        let recreated = try statistics(at: 30, seconds: [tuesday: 120], withProvenance: true)
        let legacyJSON = #"{"deviceID":"A","finishedDayByBook":{},"secondsByDay":{"2026-11-23":60,"2026-11-24":120}}"#
        let rewrite = CloudSyncEnvelope(
            recordID: original.recordID, recordKind: .readingStats, updatedAt: date(30), deviceID: "A",
            bookKey: nil, payload: Data(legacyJSON.utf8)
        )
        let winner = CloudSyncConflictResolver.preferred(deleted, recreated)
        for order in permutations([original, deleted, recreated, rewrite]) {
            for boundaries in 0..<(1 << (order.count - 1)) {
                let (journal, state) = try deliver(order, applyingAfter: boundaries)
                XCTAssertEqual(journal.liveEnvelopes(of: .readingStats), [winner])
                XCTAssertEqual(state.remote["A"]?.secondsByDay, [tuesday: 120])
            }
        }
        var (writer, document) = try deliver([deleted], localDeviceID: "A")
        try read(120, on: tuesday, in: &document)
        let local = try statsRecord(&document, at: 30)
        XCTAssertEqual(captureStats(local, in: &writer).queued, [local.recordID])
        XCTAssertEqual(writer.batchEnvelope(for: local.recordID, now: date(30)), winner)

        let legacy = try statistics(at: 90, seconds: [monday: 60, tuesday: 300])
        let shadowed = CloudSyncConflictResolver.preferred(legacy, recreated)
        XCTAssertEqual(try shadowed.decodePayload(CloudReadingStatsContribution.self).secondsByDay, [monday: 60, tuesday: 300])
        XCTAssertEqual(CloudSyncConflictResolver.preferred(shadowed, deleted), winner)
        XCTAssertEqual(CloudSyncConflictResolver.preferred(legacy, deleted), deleted)

        let later = try statistics(at: 40, seconds: [tuesday: 135], withProvenance: true)
        let relayed = CloudSyncEnvelope(
            recordID: later.recordID, recordKind: .readingStats, updatedAt: date(15), deviceID: "C",
            bookKey: nil, payload: later.payload
        )
        let joined = CloudSyncConflictResolver.preferred(shadowed, relayed)
        let surviving = CloudSyncConflictResolver.preferred(joined, deleted)
        XCTAssertEqual(try surviving.decodePayload(CloudReadingStatsContribution.self).secondsByDay, [tuesday: 135])
    }

    func testStatisticsResetAfterDeletionDoesNotUploadDeletedTime() throws {
        let original = try statistics(at: 10, seconds: [monday: 60])
        let deleted = original.tombstone(at: date(20), deviceID: "B")
        var (journal, state) = try deliver([original], localDeviceID: "A")
        journal.receive(deleted)
        state.reset()
        XCTAssertEqual(state.ownBaselineSeconds, [monday: 60])
        let stale = try statsRecord(&state, at: 40)
        journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(journal))
        XCTAssertTrue(captureStats(stale, in: &journal).queued.isEmpty)
        XCTAssertEqual(journal.mirror[original.recordID]?.envelope, deleted)
        try applyStats(in: &journal, to: &state, localDeviceID: "A")
        state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
        XCTAssertTrue(state.ownBaselineSeconds.isEmpty)
        try read(15, on: tuesday, in: &state)
        let fresh = try statsRecord(&state, at: 50)
        XCTAssertEqual(captureStats(fresh, in: &journal).queued, [original.recordID])
        let upload = try XCTUnwrap(journal.batchEnvelope(for: original.recordID, now: date(50)))
        XCTAssertEqual(try upload.decodePayload(CloudReadingStatsContribution.self).secondsByDay, [tuesday: 15])
    }

    func testVerifiedRecreationCreditsOwnBaselineAcrossApplyBatches() throws {
        let original = try statistics(at: 10, seconds: [monday: 60], withProvenance: true)
        let deleted = original.tombstone(at: date(20), deviceID: "B")
        let recreated = try statistics(at: 30, seconds: [tuesday: 120], withProvenance: true)
        for order in permutations([original, deleted, recreated]) {
            for boundaries in 0..<(1 << (order.count - 1)) {
                var (journal, state) = try deliver(order, applyingAfter: boundaries, localDeviceID: "A")
                try read(15, on: tuesday, in: &state)
                let record = try statsRecord(&state, at: 40)
                XCTAssertEqual(captureStats(record, in: &journal).queued, [original.recordID])
                let upload = try XCTUnwrap(journal.batchEnvelope(for: record.recordID, now: date(40)))
                let own = try upload.decodePayload(CloudReadingStatsContribution.self)
                XCTAssertEqual(own.secondsByDay, [tuesday: 135])
                state.merge(own, localDeviceID: "A")
                XCTAssertEqual(state.ownContribution(deviceID: "A", capturedAt: date(50)) { _ in nil }, own)
            }
        }
    }

    func testSameDayGrowthKeepsInheritedSecondsBehindTheirCutoff() throws {
        for versioned in [false, true] {
            let original = try statistics(at: 10, seconds: [monday: 60], withProvenance: versioned)
            let deleted = original.tombstone(at: date(20), deviceID: "B")
            var (journal, state) = try deliver([original], localDeviceID: "A")
            state.reset()
            try read(5, on: monday, in: &state)
            let first = try statsRecord(&state, at: 30)
            XCTAssertEqual(captureStats(first, in: &journal).queued, [original.recordID])
            let upload = try XCTUnwrap(journal.batchEnvelope(for: original.recordID, now: date(30)))
            let contribution = try upload.decodePayload(CloudReadingStatsContribution.self)
            XCTAssertEqual(contribution.secondsByDay, [monday: 65])
            state.merge(contribution, localDeviceID: "A")

            try read(2, on: monday, in: &state)
            let second = try statsRecord(&state, at: 40)
            XCTAssertEqual(captureStats(second, in: &journal).queued, [original.recordID])
            let later = try XCTUnwrap(journal.batchEnvelope(for: original.recordID, now: date(40)))
            let more = try later.decodePayload(CloudReadingStatsContribution.self)
            XCTAssertEqual(more.secondsByDay, [monday: 67])
            XCTAssertEqual(more.discardingVersions(through: date(30)).secondsByDay, [monday: 2])

            for order in permutations([original, deleted, upload]) {
                for boundaries in 0..<(1 << (order.count - 1)) {
                    let (_, receiver) = try deliver(order, applyingAfter: boundaries)
                    XCTAssertEqual(receiver.remote["A"]?.secondsByDay, [monday: 5])
                }
            }
            journal.receive(deleted)
            try applyStats(in: &journal, to: &state, localDeviceID: "A")
            XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in nil }.secondsByDay, [monday: 7])
        }
    }

    func testReadingBetweenDeletionAndEarlierRecreationIsCreditedOnce() throws {
        let old = try statistics(at: 10, seconds: [monday: 60])
        let deleted = old.tombstone(at: date(20), deviceID: "B")
        let recreation = try statistics(at: 30, seconds: [tuesday: 120], withProvenance: true)
        for seconds in [15.0, 150.0] {
            for capturedBeforeRecreation in [false, true] {
                var (journal, state) = try deliver([old, deleted], localDeviceID: "A")
                try read(seconds, on: tuesday, in: &state)
                if capturedBeforeRecreation {
                    let local = try statsRecord(&state, at: 35)
                    XCTAssertEqual(captureStats(local, in: &journal).queued, [old.recordID])
                }
                state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
                journal.receive(recreation)
                try applyStats(in: &journal, to: &state, localDeviceID: "A")
                XCTAssertEqual(state.ownContribution(deviceID: "A") { _ in nil }.secondsByDay, [tuesday: 120 + seconds])
                let local = try statsRecord(&state, at: 40)
                XCTAssertEqual(captureStats(local, in: &journal).queued, [old.recordID])
                let upload = try XCTUnwrap(journal.batchEnvelope(for: old.recordID, now: date(40)))
                let own = try upload.decodePayload(CloudReadingStatsContribution.self)
                XCTAssertEqual(own.secondsByDay, [tuesday: 120 + seconds])
                XCTAssertEqual(own.discardingVersions(through: date(30)).secondsByDay, [tuesday: seconds])
                state = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: CloudSyncCoding.encode(state))
                state.merge(own, localDeviceID: "A")
                state.merge(own, localDeviceID: "A")
                XCTAssertEqual(state.ownContribution(deviceID: "A", capturedAt: date(50)) { _ in nil }, own)
            }
        }
    }

    func testAdvancingCutoffPreservesPreparedTimeAcrossJournalHandoff() throws {
        let original = try statistics(at: 10, seconds: [tuesday: 60])
        let deleted = original.tombstone(at: date(20), deviceID: "B")
        let newerDeletion = original.tombstone(at: date(190), deviceID: "B")
        let (initialJournal, initialState) = try deliver([original, deleted], localDeviceID: "A")
        var state = initialState
        try read(5, on: tuesday, in: &state)
        _ = try statsRecord(&state, at: 190)
        try read(15, on: tuesday, in: &state)
        let prepared = try statsRecord(&state, at: 200)
        let saved = try CloudSyncCoding.encode(state)

        let surviving = try statistics(at: 200, seconds: [tuesday: 15], withProvenance: true)
        let expected = CloudSyncConflictResolver.preferred(surviving, newerDeletion)
        let recreation = try statistics(at: 195, seconds: [tuesday: 120], withProvenance: true)
        for handedOffBeforeRestart in [false, true] {
            var journal = initialJournal
            if handedOffBeforeRestart {
                XCTAssertEqual(captureStats(prepared, in: &journal).queued, [prepared.recordID])
            }
            journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(journal))
            var restarted = try CloudSyncCoding.decode(CloudReadingStatsState.self, from: saved)
            journal.receive(newerDeletion)
            try applyStats(in: &journal, to: &restarted, localDeviceID: "A")
            let retry = try statsRecord(&restarted, at: 210)
            XCTAssertEqual(retry.payload, expected.payload)
            _ = captureStats(retry, in: &journal)
            let upload = try XCTUnwrap(journal.batchEnvelope(for: prepared.recordID, now: date(210)))
            XCTAssertEqual(upload, expected)

            journal.receive(recreation)
            try applyStats(in: &journal, to: &restarted, localDeviceID: "A")
            let combined = try statsRecord(&restarted, at: 220)
            XCTAssertEqual(captureStats(combined, in: &journal).queued, [prepared.recordID])
            let combinedUpload = try XCTUnwrap(journal.batchEnvelope(for: prepared.recordID, now: date(220)))
            let own = try combinedUpload.decodePayload(CloudReadingStatsContribution.self)
            XCTAssertEqual(own.secondsByDay, [tuesday: 135])
            restarted.merge(own, localDeviceID: "A")
            XCTAssertEqual(restarted.ownContribution(deviceID: "A", capturedAt: date(230)) { _ in nil }, own)
        }
    }

    func testIdenticalStatisticsConvergeOnNewerEnvelopeBeforeDeletion() throws {
        for versioned in [false, true] {
            let original = try statistics(at: 10, seconds: [monday: 60], withProvenance: versioned)
            let relayed = CloudSyncEnvelope(
                recordID: original.recordID, recordKind: .readingStats, updatedAt: date(30), deviceID: "B",
                bookKey: nil, payload: original.payload
            )
            let deleted = original.tombstone(at: date(20), deviceID: "C")
            for order in [[original, relayed], [relayed, original]] {
                let (journal, _) = try deliver(order)
                XCTAssertEqual(journal.liveEnvelopes(of: .readingStats), [relayed])
            }
            for order in permutations([original, relayed, deleted]) {
                for boundaries in 0..<(1 << (order.count - 1)) {
                    let (journal, state) = try deliver(order, applyingAfter: boundaries)
                    XCTAssertEqual(journal.mirror[original.recordID]?.envelope, deleted)
                    XCTAssertEqual(state.remote["A"]?.secondsByDay, [:])
                }
            }
        }
    }

    func testStoppedAndWithdrawnCompletionsStayOutOfStatisticsUploads() throws {
        let stale = try statistics(
            at: 10, seconds: [monday: 60], finished: [bookKey: monday, "other": tuesday], withProvenance: true
        )
        for stopped in [false, true] {
            for pendingFirst in [false, true] {
                var journal = CloudSyncJournal()
                if pendingFirst { journal.enqueue(stale, localDigest: nil) }
                if stopped {
                    journal.receiveServerDeletion(recordID: CloudSyncRecordKind.bookMeta.recordName(key: bookKey))
                } else {
                    journal.captureLocalChanges(
                        [], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [], hiddenBookKeys: [bookKey],
                        deviceID: "B", now: date(20)
                    )
                }
                if !pendingFirst { journal.enqueue(stale, localDigest: nil) }
                let queued = try XCTUnwrap(journal.batchEnvelope(for: stale.recordID, now: date(20)))
                XCTAssertEqual(try queued.decodePayload(CloudReadingStatsContribution.self).finishedDayByBook, ["other": tuesday])
                journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(journal))
                journal.receive(stale)
                let upload = try XCTUnwrap(journal.batchEnvelope(for: stale.recordID, now: date(30)))
                let clean = try upload.decodePayload(CloudReadingStatsContribution.self)
                XCTAssertEqual(clean.finishedDayByBook, ["other": tuesday])
                XCTAssertEqual(clean.discardingVersions(through: date(5)).finishedDayByBook, ["other": tuesday])
                XCTAssertEqual(clean.secondsByDay, [monday: 60])
                journal.receive(upload)
                XCTAssertNil(journal.batchEnvelope(for: stale.recordID, now: date(30)))
            }
        }
    }

    func testRepublishedBookAppliesChildFetchedBeforeMetadataAfterReload() throws {
        let metadata = bookMetadata(at: 30)
        let child = annotation("republished annotation", at: 30)
        let systemFields = Data([1, 2, 3])
        var childFirst = CloudSyncJournal()
        childFirst.receiveServerDeletion(recordID: metadata.recordID)
        childFirst.receive(child, serverSystemFields: systemFields)
        XCTAssertTrue(childFirst.applyRequests(availableBookKeys: [bookKey]).isEmpty)
        XCTAssertTrue(childFirst.pending.isEmpty)
        childFirst = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(childFirst))
        childFirst.receive(metadata)

        var metadataFirst = CloudSyncJournal()
        metadataFirst.receiveServerDeletion(recordID: metadata.recordID)
        metadataFirst.receive(metadata)
        metadataFirst.receive(child, serverSystemFields: systemFields)

        let requests = childFirst.applyRequests(availableBookKeys: [bookKey]).map(\.envelope)
        XCTAssertEqual(Set(requests), Set([metadata, child]))
        XCTAssertEqual(requests, metadataFirst.applyRequests(availableBookKeys: [bookKey]).map(\.envelope))
        XCTAssertEqual(childFirst.mirror[child.recordID]?.serverSystemFields, systemFields)
    }

    func testSecondWithdrawalDiscardsChildrenBufferedBeforeIt() {
        let metadata = bookMetadata(at: 40)
        let stale = annotation("stale annotation", at: 30, key: "stale")
        let fresh = annotation("fresh annotation", at: 39, key: "fresh")
        var journal = CloudSyncJournal()
        journal.receiveServerDeletion(recordID: metadata.recordID)
        journal.receive(stale)
        journal.receiveServerDeletion(recordID: metadata.recordID)
        journal.receive(fresh)
        journal.receive(metadata)

        let requests = journal.applyRequests(availableBookKeys: [bookKey]).map(\.envelope)
        XCTAssertEqual(Set(requests), Set([metadata, fresh]))
        XCTAssertNil(journal.mirror[stale.recordID])
    }

    func testReplayMergedChildIsPromotedByManualSyncAfterReload() throws {
        let metadata = bookMetadata(at: 30)
        let first = try progress(CloudReadingProgressCandidate(
            deviceID: "A", updatedAt: date(31), byteOffset: 100, fraction: 0.1
        ))
        let second = try progress(CloudReadingProgressCandidate(
            deviceID: "B", updatedAt: date(31), byteOffset: 200, fraction: 0.2
        ))
        let merged = try XCTUnwrap(CloudSyncConflictResolver.mergedProgress(first, second))
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: first, remote: second), .merged(merged))

        var journal = CloudSyncJournal()
        journal.receiveServerDeletion(recordID: metadata.recordID)
        XCTAssertEqual(journal.receive(first), .unchanged)
        XCTAssertEqual(journal.receive(second), .unchanged)
        XCTAssertEqual(journal.receive(metadata), .acceptRemote(metadata))
        XCTAssertEqual(journal.pending[merged.recordID]?.envelope, merged)
        journal.enqueue(annotation("ordinary fresh save", at: 35), localDigest: nil)
        journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(journal))

        let due = journal.promoteDue(now: date(40), includingFresh: false)
        XCTAssertEqual(due.saves, [merged.recordID])
        XCTAssertEqual(journal.batchEnvelope(for: merged.recordID, now: date(40)), merged)
        XCTAssertTrue(journal.promoteDue(now: date(40), includingFresh: false).isEmpty)
    }

    private func permutations(_ records: [CloudSyncEnvelope]) -> [[CloudSyncEnvelope]] {
        guard !records.isEmpty else { return [[]] }
        return records.indices.flatMap { index in
            var remaining = records
            let first = remaining.remove(at: index)
            return permutations(remaining).map { [first] + $0 }
        }
    }

    private func deliver(
        _ envelopes: [CloudSyncEnvelope], applyingAfter boundaries: Int = 0, localDeviceID: String = "B"
    ) throws -> (CloudSyncJournal, CloudReadingStatsState) {
        var journal = CloudSyncJournal()
        var state = CloudReadingStatsState()
        for (index, envelope) in envelopes.enumerated() {
            journal.receive(envelope)
            if boundaries & (1 << index) != 0 {
                try applyStats(in: &journal, to: &state, localDeviceID: localDeviceID)
            }
        }
        try applyStats(in: &journal, to: &state, localDeviceID: localDeviceID)
        return (journal, state)
    }

    private func applyStats(
        in journal: inout CloudSyncJournal, to state: inout CloudReadingStatsState, localDeviceID: String
    ) throws {
        for request in journal.applyRequests(availableBookKeys: []) {
            let contribution = try XCTUnwrap(CloudReadingStatsContribution(envelope: request.envelope))
            state.merge(contribution, localDeviceID: localDeviceID)
            XCTAssertTrue(journal.markApplied(CloudSyncApplyOutcome(
                appliedEnvelope: request.envelope, localDigest: request.expectedLocalDigest
            )))
        }
    }

    private func statsRecord(_ state: inout CloudReadingStatsState, at stamp: TimeInterval) throws -> CloudSyncLocalRecord {
        let snapshot = state.prepareOwnContribution(deviceID: "A", capturedAt: date(stamp)) { _ in nil }
        return try CloudSyncLocalRecord.make(.readingStats, key: "A", payload: snapshot, createdAt: date(0))
    }

    private func captureStats(_ record: CloudSyncLocalRecord, in journal: inout CloudSyncJournal) -> CloudSyncCaptureResult {
        journal.captureLocalChanges(
            [record], scope: .complete([.readingStats]), availableBookKeys: [], deviceID: "A", now: date(50),
            statisticsAreSnapshots: true
        )
    }

    private func read(_ seconds: Double, on day: String, in state: inout CloudReadingStatsState) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let interval = try XCTUnwrap(CloudReadingStatsState.dayInterval(day, calendar: calendar))
        state.recordLocal(seconds: seconds, endingAt: interval.start.addingTimeInterval(3600), calendar: calendar, isPrivate: false)
    }

    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    private func bookMetadata(at timestamp: TimeInterval) -> CloudSyncEnvelope {
        CloudSyncEnvelope(
            recordID: CloudSyncRecordKind.bookMeta.recordName(key: bookKey), recordKind: .bookMeta,
            updatedAt: date(timestamp), deviceID: "A", bookKey: bookKey, payload: Data("metadata".utf8)
        )
    }

    private func progress(_ candidate: CloudReadingProgressCandidate) throws -> CloudSyncEnvelope {
        let state = try XCTUnwrap(CloudReadingProgressMerge.state(bookKey: bookKey, candidates: [candidate]))
        return try CloudReadingProgressMerge.envelope(
            recordID: CloudSyncRecordKind.readingProgress.recordName(key: bookKey), state: state
        )
    }

    private func annotation(_ text: String, at timestamp: TimeInterval, key: String = "annotation-id") -> CloudSyncEnvelope {
        CloudSyncEnvelope(
            recordID: CloudSyncRecordKind.annotation.recordName(key: key), recordKind: .annotation,
            updatedAt: date(timestamp), deviceID: "A", bookKey: bookKey, payload: Data(text.utf8)
        )
    }

    private func localAnnotation(_ envelope: CloudSyncEnvelope) -> CloudSyncLocalRecord {
        CloudSyncLocalRecord(
            recordID: envelope.recordID, kind: .annotation, bookKey: bookKey, payload: envelope.payload,
            modifiedAt: envelope.updatedAt, createdAt: date(5)
        )
    }

    private func capture(
        _ record: CloudSyncLocalRecord, in journal: inout CloudSyncJournal, at time: TimeInterval
    ) -> CloudSyncCaptureResult {
        journal.captureLocalChanges(
            [record], scope: .complete([.annotation]), availableBookKeys: [bookKey], deviceID: "B", now: date(time)
        )
    }

    private func statistics(
        at timestamp: TimeInterval, seconds: [String: Double], finished: [String: String] = [:],
        withProvenance: Bool = false
    ) throws -> CloudSyncEnvelope {
        let contribution = CloudReadingStatsContribution(deviceID: "A", secondsByDay: seconds, finishedDayByBook: finished)
        let payload = withProvenance ? contribution.versioned(at: date(timestamp)) : contribution
        return CloudSyncEnvelope(
            recordID: CloudSyncRecordKind.readingStats.recordName(key: "A"), recordKind: .readingStats,
            updatedAt: date(timestamp), deviceID: "A", bookKey: nil, payload: try CloudSyncCoding.encode(payload)
        )
    }
}
