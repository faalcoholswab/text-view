import Foundation
@testable import ReaderCore
import XCTest

final class CloudSyncMergePropertyTests: XCTestCase {
    private let book = "property-book"
    private let a = "A"
    private let b = "B"
    private let day = "2024-01-02"
    private let nextDay = "2024-01-03"
    private let base = Date(timeIntervalSince1970: 1_704_196_800)
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = .gmt
        return result
    }

    private func envelope(
        _ kind: CloudSyncRecordKind, _ key: String, at date: Date, payload: Data, device: String = "A",
        bookKey: String? = nil
    ) -> CloudSyncEnvelope {
        CloudSyncEnvelope(recordID: kind.recordName(key: key), recordKind: kind, updatedAt: date,
                          deviceID: device, bookKey: bookKey, payload: payload)
    }

    private func apply(_ journal: inout CloudSyncJournal, to state: inout CloudReadingStatsState, owner: String) throws {
        for request in journal.applyRequests(availableBookKeys: []) {
            let statistics = try XCTUnwrap(CloudReadingStatsContribution(envelope: request.envelope))
            state.merge(statistics, localDeviceID: owner)
            try requireReaderProperty(journal.markApplied(.init(
                appliedEnvelope: request.envelope, localDigest: request.expectedLocalDigest
            )), "apply must acknowledge the delivered version")
        }
    }

    func testStatisticsCutoffConvergesDespiteLegacyRewritesRelaysAndRestarts() throws {
        try readerPropertyCases(seed: 0xea15_0ff1, count: 100) { random, _ in
            let oldStamp = base.addingTimeInterval(Double(random.int(1...90)))
            let cutoff = oldStamp.addingTimeInterval(Double(random.int(1...30)))
            let freshStamp = cutoff.addingTimeInterval(Double(random.int(1...60)))
            let oldSeconds = Double(random.int(1...500)), newSeconds = Double(random.int(1...500))
            let legacy = CloudReadingStatsContribution(deviceID: a, secondsByDay: [day: oldSeconds])
            let versioned = random.int(0...1) == 0 ? legacy : legacy.versioned(at: oldStamp)
            let old = envelope(.readingStats, a, at: oldStamp, payload: try CloudSyncCoding.encode(versioned))
            let relay = envelope(.readingStats, a, at: freshStamp, payload: old.payload, device: "R")
            let deleted = old.tombstone(at: cutoff, deviceID: b)
            for pair in [[old, relay], [relay, old]] {
                var journal = CloudSyncJournal()
                for event in pair { journal.receive(event) }
                try requireReaderProperty(journal.liveEnvelopes(of: .readingStats) == [relay],
                                          "identical value relays must converge on the newer envelope")
            }
            let freshDay = random.int(0...1) == 0 ? day : nextDay
            let fresh = CloudReadingStatsContribution(deviceID: a, secondsByDay: [freshDay: newSeconds])
            let recreated = envelope(.readingStats, a, at: freshStamp,
                                     payload: try CloudSyncCoding.encode(fresh.versioned(at: freshStamp)))
            let rewrite = envelope(.readingStats, a, at: freshStamp.addingTimeInterval(1),
                                   payload: try CloudSyncCoding.encode(CloudReadingStatsContribution(
                                    deviceID: a, secondsByDay: [day: oldSeconds, nextDay: oldSeconds + newSeconds]
                                   )))
            for includesRecreation in [false, true] {
                let events = [old, relay, deleted, rewrite] + (includesRecreation ? [recreated, old] : [])
                for _ in 0..<4 {
                    let delivery = random.shuffled(events)
                    var journal = CloudSyncJournal(), state = CloudReadingStatsState()
                    for event in delivery {
                        journal.receive(event)
                        if random.int(0...1) == 0 {
                            try apply(&journal, to: &state, owner: b)
                            journal = try readerPropertyReload(journal)
                            state = try readerPropertyReload(state)
                        }
                    }
                    try apply(&journal, to: &state, owner: b)
                    let actual = try XCTUnwrap(state.remote[a])
                    let expected = includesRecreation ? [freshDay: newSeconds] : [:]
                    try requireReaderProperty(actual.secondsByDay == expected && actual.deletionCutoff == cutoff,
                                              "order=\(delivery.map(\.updatedAt)); expected \(expected), got \(actual.secondsByDay)")
                    try requireReaderProperty(journal.liveEnvelopes(of: .readingStats).count == (includesRecreation ? 1 : 0),
                                              "live record must agree with the cutoff")
                }
            }
        }
    }

    func testProgressJoinUsesLatestPerDeviceThenFurthestWithinGlobalWindow() throws {
        try readerPropertyCases(seed: 0xa857_19a2, count: 100) { random, _ in
            let devices = ["A", "B", "C", "D"]
            let candidates = (0..<random.int(3...10)).map { index in
                CloudReadingProgressCandidate(
                    deviceID: devices[random.int(0...3)], updatedAt: base.addingTimeInterval(Double(index)),
                    byteOffset: UInt64(random.int(1...20)), fraction: Double(random.int(0...10)) / 10
                )
            }
            let lastByDevice = devices.compactMap { device in candidates.last { $0.deviceID == device } }
            let last = try XCTUnwrap(candidates.last)
            let eligible = lastByDevice.filter { last.updatedAt.timeIntervalSince($0.updatedAt) <= 5 }
            let expected = try XCTUnwrap(eligible.sorted {
                if $0.fraction != $1.fraction { return $0.fraction > $1.fraction }
                return $0.updatedAt > $1.updatedAt
            }.first)
            let recordID = CloudSyncRecordKind.readingProgress.recordName(key: book)
            let versions = try candidates.map { candidate in
                let state = try XCTUnwrap(CloudReadingProgressMerge.state(bookKey: book, candidates: [candidate]))
                return try CloudReadingProgressMerge.envelope(recordID: recordID, state: state)
            }
            var lastEnvelope: CloudSyncEnvelope?
            for _ in 0..<4 {
                let order = random.shuffled(versions + Array(versions.prefix(2)))
                var journal = CloudSyncJournal()
                for version in order {
                    journal.receive(version)
                    if random.int(0...3) == 0 { journal = try readerPropertyReload(journal) }
                }
                let winner = try XCTUnwrap(journal.liveEnvelopes(of: .readingProgress).first)
                let payload = try winner.decodePayload(CloudReadingProgressPayload.self)
                try requireReaderProperty(payload.byteOffset == expected.byteOffset && payload.fraction == expected.fraction
                                          && payload.updatedAt == expected.updatedAt && winner.deviceID == expected.deviceID,
                                          "candidates=\(candidates) winner=\(payload) expected=\(expected)")
                let folded = order.dropFirst().reduce(order[0], CloudSyncConflictResolver.preferred)
                try requireReaderProperty(folded == winner && (lastEnvelope == nil || lastEnvelope == winner),
                                          "join differs across duplicate, reordered and checkpointed deliveries")
                lastEnvelope = winner
            }
        }
    }

    func testVerifiedRecreationCreditsTheOwnerAcrossApplyBoundaries() throws {
        try readerPropertyCases(seed: 0xf39e_031d, count: 70) { random, _ in
            let total = Double(random.int(1...500)), added = Double(random.int(1...500))
            let dead = CloudReadingStatsContribution(deviceID: a, secondsByDay: [day: Double(random.int(1...500))])
            let stamp = base.addingTimeInterval(30)
            let old = try CloudSyncEnvelope.make(.readingStats, key: a, payload: dead.versioned(at: base),
                                                updatedAt: base, deviceID: a)
            let deleted = old.tombstone(at: base.addingTimeInterval(15), deviceID: b)
            let revived = CloudReadingStatsContribution(deviceID: a, secondsByDay: [day: total]).versioned(at: stamp)
            let fresh = try CloudSyncEnvelope.make(.readingStats, key: a, payload: revived, updatedAt: stamp, deviceID: a)
            for receiveEverythingFirst in [false, true] {
                var journal = CloudSyncJournal(), owner = CloudReadingStatsState()
                for event in random.shuffled([old, deleted, fresh, fresh]) {
                    journal.receive(event)
                    if !receiveEverythingFirst {
                        try apply(&journal, to: &owner, owner: a)
                        journal = try readerPropertyReload(journal)
                        owner = try readerPropertyReload(owner)
                    }
                }
                try apply(&journal, to: &owner, owner: a)
                let captureTime = stamp.addingTimeInterval(30)
                owner.recordLocal(seconds: added, endingAt: captureTime, calendar: calendar, isPrivate: false)
                let prepared = owner.prepareOwnContribution(deviceID: a, capturedAt: captureTime) { _ in nil }
                try requireReaderProperty(prepared.secondsByDay == [day: total + added]
                                          && prepared.discardingVersions(through: stamp).secondsByDay == [day: added],
                                          "only verified recreation belongs in inherited baseline")
                let local = try CloudSyncLocalRecord.make(.readingStats, key: a, payload: prepared, createdAt: base)
                journal.captureLocalChanges([local], scope: .complete([.readingStats]), availableBookKeys: [],
                                            deviceID: a, now: captureTime, statisticsAreSnapshots: true)
                let upload = try XCTUnwrap(journal.batchEnvelope(for: local.recordID, now: captureTime))
                let contribution = try upload.decodePayload(CloudReadingStatsContribution.self)
                try requireReaderProperty(contribution.secondsByDay == [day: total + added], "upload lost inherited or local time")
            }
        }
    }

    func testPreparedSnapshotCannotCrossACutoffItHasNotObserved() throws {
        try readerPropertyCases(seed: 0xc1af_147d, count: 16) { random, _ in
            let learnedDeletion = base.addingTimeInterval(15)
            let skewedStamp = learnedDeletion.addingTimeInterval(Double(random.int(1...600)))
            var owner = CloudReadingStatsState()
            owner.recordLocal(seconds: Double(random.int(1...500)), endingAt: base, calendar: calendar, isPrivate: false)
            let prepared = owner.prepareOwnContribution(deviceID: a, capturedAt: skewedStamp) { _ in nil }
            let stale = try CloudSyncLocalRecord.make(.readingStats, key: a, payload: prepared, createdAt: base)
            let tombstone = envelope(.readingStats, a, at: base, payload: Data()).tombstone(at: learnedDeletion, deviceID: b)
            for appliedFirst in [false, true] {
                var journal = CloudSyncJournal()
                journal.receive(tombstone)
                if appliedFirst {
                    try requireReaderProperty(journal.markApplied(.init(appliedEnvelope: tombstone, localDigest: nil)),
                                              "failed to establish the already-applied cutoff")
                }
                journal = try readerPropertyReload(journal)
                let result = journal.captureLocalChanges([stale], scope: .complete([.readingStats]), availableBookKeys: [],
                                                         deviceID: a, now: skewedStamp, statisticsAreSnapshots: true)
                try requireReaderProperty(result.queued.isEmpty && journal.liveEnvelopes(of: .readingStats).isEmpty,
                                          "applied=\(appliedFirst): skewed snapshot without the learned cutoff was uploaded")
                let reapply = journal.applyRequests(availableBookKeys: []).map(\.envelope)
                try requireReaderProperty(reapply == [tombstone], "applied=\(appliedFirst): owner was not sent the new cutoff")
            }
        }
    }

    func testLegacyCaptureNeedsAnEditAfterTheCutoffEvenWithAnAppliedRecreation() throws {
        try readerPropertyCases(seed: 0x621a_3769, count: 18) { random, _ in
            let cutoff = base.addingTimeInterval(20)
            let restoredAt = cutoff.addingTimeInterval(20)
            let baseline = Double(random.int(1...100)), larger = baseline + Double(random.int(1...100))
            let recreated = CloudReadingStatsContribution(deviceID: a, secondsByDay: [day: baseline])
                .versioned(at: restoredAt).discardingVersions(through: cutoff)
            let live = try CloudSyncEnvelope.make(.readingStats, key: a, payload: recreated, updatedAt: restoredAt, deviceID: a)
            let editOffsets: [Double?] = [nil, -1, 0, 1, 30]
            for editOffset in editOffsets {
                var journal = CloudSyncJournal()
                journal.receive(live)
                try requireReaderProperty(journal.markApplied(.init(appliedEnvelope: live, localDigest: "applied")),
                                          "recreated version must be applied before legacy capture")
                journal = try readerPropertyReload(journal)
                let legacy = CloudReadingStatsContribution(deviceID: a, secondsByDay: [day: larger])
                let editedAt = editOffset.map { cutoff.addingTimeInterval($0) }
                let local = try CloudSyncLocalRecord.make(.readingStats, key: a, payload: legacy,
                                                          modifiedAt: editedAt, createdAt: base)
                let result = journal.captureLocalChanges([local], scope: .complete([.readingStats]), availableBookKeys: [],
                                                         deviceID: a, now: cutoff.addingTimeInterval(60))
                let eligible = (editOffset ?? 0) > 0
                let actual = journal.liveEnvelopes(of: .readingStats).first
                let totals = try XCTUnwrap(actual).decodePayload(CloudReadingStatsContribution.self).secondsByDay
                try requireReaderProperty(result.queued == (eligible ? [local.recordID] : [])
                                          && totals == [day: eligible ? larger : baseline], "legacy edit offset \(String(describing: editOffset))")
            }
        }
    }

    func testTombstonesWinTiesAndOnlyRealEditsCanAdvancePastAppliedCloudState() throws {
        try readerPropertyCases(seed: 0xd91f_15ac, count: 96) { random, _ in
            let stamp = base.addingTimeInterval(Double(random.int(40...200)))
            let localStamp = stamp.addingTimeInterval(-Double(random.int(1...39)))
            let previous = envelope(.annotation, "one", at: localStamp, payload: Data([12]), bookKey: book)
            let remote = envelope(.annotation, "one", at: stamp, payload: Data([23]), bookKey: book)
            let tombstone = previous.tombstone(at: stamp, deviceID: b)
            for deleted in [false, true] {
                var journal = CloudSyncJournal()
                let initial = deleted ? tombstone : remote
                for event in random.shuffled([initial, previous, initial]) { journal.receive(event) }
                let staleDigest = deleted ? nil : CloudSyncLocalRecord(
                    recordID: remote.recordID, kind: .annotation, bookKey: book, payload: remote.payload,
                    modifiedAt: stamp, createdAt: localStamp
                ).digest
                try requireReaderProperty(journal.markApplied(.init(appliedEnvelope: initial, localDigest: staleDigest)),
                                          "expected accepted cloud version")
                journal = try readerPropertyReload(journal)
                let edit = CloudSyncLocalRecord(
                    recordID: previous.recordID, kind: .annotation, bookKey: book,
                    payload: deleted ? previous.payload : Data([34]), modifiedAt: localStamp, createdAt: localStamp
                )
                let result = journal.captureLocalChanges(
                    [edit], scope: .complete([.annotation]), availableBookKeys: [book],
                    deviceID: b, now: deleted ? stamp.addingTimeInterval(10) : localStamp
                )
                let upload = journal.batchEnvelope(for: edit.recordID, now: stamp.addingTimeInterval(10))
                if deleted {
                    try requireReaderProperty(result.queued.isEmpty && (upload == nil || upload == tombstone)
                                              && journal.liveEnvelopes(of: .annotation).isEmpty,
                                              "stale local copy revived tombstone")
                    try requireReaderProperty(CloudSyncConflictResolver.preferred(remote, tombstone) == tombstone,
                                              "deletion loses a timestamp tie")
                } else {
                    try requireReaderProperty(result.queued == [edit.recordID] && upload?.payload == edit.payload
                                              && (upload?.updatedAt ?? localStamp) > stamp,
                                              "clock-skewed edit failed to advance")
                }
            }
        }
    }

    func testBufferedChildrenFollowDeletionGenerationsRatherThanTimestamps() throws {
        try readerPropertyCases(seed: 0xa551_1d02, count: 96) { random, _ in
            let publishedAt = base.addingTimeInterval(Double(random.int(0...100)))
            let first = envelope(.bookMeta, book, at: publishedAt, payload: Data([1]), bookKey: book)
            let skew = Double(random.int(1...100))
            let republished = envelope(.bookMeta, book, at: publishedAt.addingTimeInterval(-skew),
                                       payload: Data([2]), bookKey: book)
            let stale = envelope(.annotation, "stale", at: publishedAt.addingTimeInterval(skew), payload: Data([3]), bookKey: book)
            let new = envelope(.annotation, "new", at: publishedAt.addingTimeInterval(-skew), payload: Data([4]), bookKey: book)
            let fields = Data([UInt8(random.int(0...255))])
            var journal = CloudSyncJournal()
            journal.receive(first)
            for hidden in [Set([book]), Set<String>()] {
                journal.captureLocalChanges([], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [book],
                                            hiddenBookKeys: hidden, deviceID: a, now: publishedAt)
            }
            journal.enqueue(first, localDigest: nil)
            journal.acknowledge(first, serverSystemFields: Data([0, 0]))
            journal.receiveServerDeletion(recordID: first.recordID)
            let outdated = try XCTUnwrap(journal.pendingDeletionChecks[first.recordID])
            journal.receive(stale)
            journal.receive(republished, serverSystemFields: Data([0, 1]))
            journal.resolveDeletionCheck(recordID: first.recordID, generation: outdated, exists: false)
            try requireReaderProperty(!journal.stoppedBookKeys.contains(book), "obsolete absence stopped republished book")

            journal.receiveServerDeletion(recordID: first.recordID)
            journal.receive(new, serverSystemFields: fields)
            let inFlight = try XCTUnwrap(journal.pendingDeletionChecks[first.recordID])
            for _ in 0..<random.int(1...3) { journal.receiveServerDeletion(recordID: first.recordID) }
            journal = try readerPropertyReload(journal)
            journal.resolveDeletionCheck(recordID: first.recordID, generation: inFlight, exists: true)
            try requireReaderProperty(!journal.applyRequests(availableBookKeys: [book]).map(\.envelope).contains(new),
                                      "pending child became visible before metadata verification")
            let current = try XCTUnwrap(journal.pendingDeletionChecks[first.recordID])
            journal.resolveDeletionCheck(recordID: first.recordID, generation: current, exists: false)
            try requireReaderProperty(journal.stoppedBookKeys.contains(book), "confirmed absence must stop sync")
            journal.receive(first)
            let visible = journal.applyRequests(availableBookKeys: [book]).map(\.envelope)
            try requireReaderProperty(Set(visible.filter { $0.recordKind == .annotation }) == [new],
                                      "a second deletion must discard previous-generation children only")
            try requireReaderProperty(journal.mirror[new.recordID]?.serverSystemFields == fields, "lost child system fields")
        }
    }

    func testReplayedProgressBecomesDueButUnrelatedFreshUploadsDoNot() throws {
        try readerPropertyCases(seed: 0x04e7_5c20, count: 64) { random, _ in
            let metadata = envelope(.bookMeta, book, at: base, payload: Data([1]), bookKey: book)
            let progressID = CloudSyncRecordKind.readingProgress.recordName(key: book)
            var progress = [CloudSyncEnvelope]()
            let count = random.int(2...5)
            for index in 1...count {
                let state = try XCTUnwrap(CloudReadingProgressMerge.state(bookKey: book, candidates: [
                    .init(deviceID: "device-\(index)", updatedAt: base, byteOffset: UInt64(index), fraction: Double(index) / 10)
                ]))
                progress.append(try CloudReadingProgressMerge.envelope(recordID: progressID, state: state))
            }
            var journal = CloudSyncJournal()
            journal.receiveServerDeletion(recordID: metadata.recordID)
            for child in random.shuffled(progress) { journal.receive(child) }
            journal = try readerPropertyReload(journal)
            try requireReaderProperty(journal.applyRequests(availableBookKeys: [book]).isEmpty, "child visible while stopped")
            journal.receive(metadata)
            journal.enqueue(envelope(.annotation, "fresh", at: base, payload: Data([2]), bookKey: book), localDigest: nil)
            journal = try readerPropertyReload(journal)
            let due = journal.promoteDue(now: base, includingFresh: false)
            try requireReaderProperty(due.saves == [progressID], "manual sync must pick only replayed merge: \(due)")
            let upload = try XCTUnwrap(journal.batchEnvelope(for: progressID, now: base))
            let position = try upload.decodePayload(CloudReadingProgressPayload.self)
            try requireReaderProperty(position.byteOffset == UInt64(count), "replayed winner must be furthest")
            try requireReaderProperty(journal.promoteDue(now: base, includingFresh: false).isEmpty, "promotion must be consumed")
        }
    }

    func testCanonicalTieBreakAndRetryDeadlinesSurviveJournalReload() throws {
        struct Queues: Encodable {
            let pending: [String: CloudSyncJournal.PendingUpload]
            let pendingDeletes: [String: CloudSyncJournal.PendingDelete]
        }
        try readerPropertyCases(seed: 0xbac0_ffee, count: 100) { random, _ in
            let stamp = base.addingTimeInterval(Double(random.int(0...500)))
            let payload = Data([UInt8(random.int(0...255))])
            let missing = envelope(.folder, "folder", at: stamp, payload: payload)
            let empty = envelope(.folder, "folder", at: stamp, payload: payload, bookKey: "")
            var journal = CloudSyncJournal()
            for item in random.shuffled([missing, empty, missing, empty]) { journal.receive(item) }
            try requireReaderProperty(journal.liveEnvelopes(of: .folder) == [empty], "nil/empty tie changed the winner")

            let delete = CloudSyncRecordKind.bookMeta.recordName(key: book)
            let attempts = [0, 1, 2, 8, 9, 10, .max - 1, .max][random.int(0...7)]
            let server = Double(random.int(0...1800))
            let uploadDelay = attempts >= 9 ? 900 : Double(2 << attempts)
            let queues = Queues(pending: [empty.recordID: .init(envelope: empty, attempts: attempts, notBefore: nil)],
                                pendingDeletes: [delete: .init(recordType: CloudSyncRecordKind.bookMeta.recordType,
                                                              attempts: attempts, notBefore: nil)])
            journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(queues))
            let saveDue = stamp.addingTimeInterval(uploadDelay)
            let deleteDue = stamp.addingTimeInterval(max(server, uploadDelay))
            try requireReaderProperty(journal.recordFailure(recordID: empty.recordID, now: stamp) == saveDue
                                      && journal.recordFailure(recordID: delete, now: stamp, retryAfter: server) == deleteDue,
                                      "attempts=\(attempts) server=\(server)")
            journal = try readerPropertyReload(journal)
            try requireReaderProperty(journal.promoteDue(now: saveDue.addingTimeInterval(-1), includingFresh: false).isEmpty,
                                      "work promoted before either deadline")
            let first = journal.promoteDue(now: saveDue, includingFresh: false)
            try requireReaderProperty(first.saves == [empty.recordID] && first.deletes == (deleteDue == saveDue ? [delete] : []),
                                      "promotion at first deadline")
            let last = journal.promoteDue(now: deleteDue, includingFresh: false)
            try requireReaderProperty(last.saves.isEmpty && last.deletes == (deleteDue > saveDue ? [delete] : []),
                                      "each retry should be delivered once")
        }
    }
}
