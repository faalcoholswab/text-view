import Foundation
@testable import ReaderCore
import XCTest

final class CloudReadingStatsPropertyTests: XCTestCase {
    private let key = "finish"
    private let day = "2024-01-02"
    private let noon = Date(timeIntervalSince1970: 1_704_196_800)
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = .gmt
        return result
    }

    private func record(_ seconds: Double, in state: inout CloudReadingStatsState, at end: Date? = nil) {
        state.recordLocal(seconds: seconds, endingAt: end ?? noon, calendar: calendar, isPrivate: false)
    }

    private func seconds(_ state: CloudReadingStatsState) -> Double {
        state.publicDisplayStats(calendar: calendar).logs.reduce(0) { $0 + $1.seconds }
    }

    private func upload(_ state: inout CloudReadingStatsState, at date: Date) -> CloudReadingStatsContribution {
        state.prepareOwnContribution(deviceID: "A", capturedAt: date) { _ in nil }
    }

    func testBackupCreditsPerDeviceNotByEqualTotalsOrFetchOrder() throws {
        try readerPropertyCases(seed: 0x5b00_f11e, count: 80) { random, _ in
            let original = Double(random.int(1...1000)), growth = Double(random.int(1...1000))
            for exportedBeforeSync in [false, true] {
                var source = CloudReadingStatsState()
                if exportedBeforeSync { record(original, in: &source) }
                else { source.merge(.init(deviceID: "A", secondsByDay: [day: original]), localDeviceID: "B") }
                let backup = try readerPropertyReload(source.backupSnapshot(includeVault: false, calendar: calendar))
                if !exportedBeforeSync {
                    source = .init()
                    record(original, in: &source)
                }
                let first = upload(&source, at: noon)
                source.merge(first, localDeviceID: "A")
                record(growth, in: &source, at: noon.addingTimeInterval(10))
                let grown = upload(&source, at: noon.addingTimeInterval(10))
                let independent = CloudReadingStatsContribution(deviceID: "C", secondsByDay: [day: original])
                for fetchFirst in [false, true] {
                    var target = CloudReadingStatsState()
                    if fetchFirst { target.merge(grown, localDeviceID: "B") }
                    target.restore(backup, provenance: .publicOnly, calendar: calendar)
                    target = try readerPropertyReload(target)
                    for contribution in random.shuffled([first, grown, independent, first, independent]) {
                        target.merge(contribution, localDeviceID: "B")
                    }
                    try requireReaderProperty(seconds(target) == original * 2 + growth,
                                              "backup before sync=\(exportedBeforeSync), fetch first=\(fetchFirst), got \(seconds(target))")
                    try requireReaderProperty(target.prepareOwnContribution(deviceID: "B", capturedAt: noon) { _ in nil }
                        .secondsByDay.isEmpty, "restored or remote time must not be re-uploaded under a new device")
                }
            }
        }
    }

    func testOfflineReadingAndRecoveredReceiptsAreAdditiveExactlyOnce() throws {
        try readerPropertyCases(seed: 0xfe7c_001d, count: 64) { random, _ in
            let previous = Double(random.int(1...1000)), offline = Double(random.int(1...1000))
            let cutoff = noon.addingTimeInterval(-1)
            let legacy = CloudReadingStatsContribution(deviceID: "A", secondsByDay: [day: previous])
            for baseline in [legacy, legacy.versioned(at: noon.addingTimeInterval(-30))] {
                for (fetchFirst, prepareOffline) in [(true, false), (false, false), (false, true)] {
                    var owner = CloudReadingStatsState()
                    if fetchFirst { owner.merge(baseline, localDeviceID: "A") }
                    record(offline, in: &owner)
                    let received = prepareOffline ? baseline.merged(with: upload(&owner, at: noon)) : baseline
                    owner = try readerPropertyReload(owner)
                    owner.merge(received, localDeviceID: "A")
                    let uploaded = upload(&owner, at: noon.addingTimeInterval(1))
                    try requireReaderProperty(uploaded.secondsByDay == [day: previous + offline]
                                              && uploaded.discardingVersions(through: cutoff).secondsByDay == [day: offline],
                                              "fetchFirst=\(fetchFirst), prepareOffline=\(prepareOffline), old=\(previous), new=\(offline)")
                    var peer = CloudReadingStatsState()
                    for receipt in [baseline, uploaded, uploaded] {
                        owner.merge(receipt, localDeviceID: "A")
                        peer.merge(receipt, localDeviceID: "B")
                        owner = try readerPropertyReload(owner)
                    }
                    try requireReaderProperty(upload(&owner, at: noon.addingTimeInterval(2)) == uploaded
                                              && seconds(peer) == previous + offline, "receipt is not idempotent")
                }
            }
        }
    }

    func testOnlyNewReadingSurvivesAnAdvancingDeletionCutoffAcrossHandoff() throws {
        try readerPropertyCases(seed: 0x48e1_bc52, count: 80) { random, _ in
            func time(_ offset: Int) -> Date { noon.addingTimeInterval(Double(offset)) }
            func makeEnvelope(_ payload: CloudReadingStatsContribution, at offset: Int) throws -> CloudSyncEnvelope {
                try .make(.readingStats, key: "A", payload: payload, updatedAt: time(offset), deviceID: "A")
            }
            func apply(_ journal: inout CloudSyncJournal, _ state: inout CloudReadingStatsState) throws {
                for request in journal.applyRequests(availableBookKeys: []) {
                    let incoming = try XCTUnwrap(CloudReadingStatsContribution(envelope: request.envelope))
                    state.merge(incoming, localDeviceID: "A")
                    try requireReaderProperty(journal.markApplied(.init(appliedEnvelope: request.envelope, localDigest: nil)),
                                              "expected delivery to be acknowledged")
                }
            }
            func prepare(_ state: inout CloudReadingStatsState, at offset: Int) throws -> CloudSyncLocalRecord {
                try .make(.readingStats, key: "A", payload: upload(&state, at: time(offset)), createdAt: time(0))
            }
            func capture(_ local: CloudSyncLocalRecord, in journal: inout CloudSyncJournal, at offset: Int) {
                journal.captureLocalChanges([local], scope: .complete([.readingStats]), availableBookKeys: [],
                                            deviceID: "A", now: time(offset), statisticsAreSnapshots: true)
            }
            let oldTime = Double(random.int(1...500)), erased = Double(random.int(1...500))
            let surviving = Double(random.int(1...500)), remoteTime = Double(random.int(1...500))
            let old = try makeEnvelope(.init(deviceID: "A", secondsByDay: [day: oldTime]), at: 10)
            let deleted = old.tombstone(at: time(20), deviceID: "B")
            let advanced = old.tombstone(at: time(40), deviceID: "B")
            let recreation = try makeEnvelope(
                CloudReadingStatsContribution(deviceID: "A", secondsByDay: [day: remoteTime]).versioned(at: time(45)), at: 45
            )
            for handedOff in [false, true] {
                var journal = CloudSyncJournal(), owner = CloudReadingStatsState()
                journal.receive(old)
                try apply(&journal, &owner)
                owner.reset()
                journal.receive(deleted)
                let stale = try prepare(&owner, at: 30)
                capture(stale, in: &journal, at: 30)
                try requireReaderProperty(journal.batchEnvelope(for: old.recordID, now: time(30)) == nil,
                                          "reset re-uploaded deleted reading")
                try apply(&journal, &owner)
                record(erased, in: &owner)
                _ = try prepare(&owner, at: 40)
                record(surviving, in: &owner)
                let ready = try prepare(&owner, at: 50)
                if handedOff { capture(ready, in: &journal, at: 50) }
                journal = try readerPropertyReload(journal)
                owner = try readerPropertyReload(owner)
                journal.receive(advanced)
                try apply(&journal, &owner)
                let retry = try prepare(&owner, at: 60)
                capture(retry, in: &journal, at: 60)
                let queued = try XCTUnwrap(journal.batchEnvelope(for: old.recordID, now: time(60)))
                try requireReaderProperty(try queued.decodePayload(CloudReadingStatsContribution.self).secondsByDay == [day: surviving],
                                          "handoff=\(handedOff), cutoff failed to trim only erased seconds")
                journal.receive(recreation)
                try apply(&journal, &owner)
                let result = upload(&owner, at: time(70))
                try requireReaderProperty(result.secondsByDay == [day: remoteTime + surviving]
                                          && result.discardingVersions(through: time(45)).secondsByDay == [day: surviving],
                                          "handoff=\(handedOff), valid recreation not combined exactly once")
                owner.merge(result, localDeviceID: "A")
                owner = try readerPropertyReload(owner)
                owner.merge(result, localDeviceID: "A")
                try requireReaderProperty(upload(&owner, at: time(80)) == result, "duplicate acknowledgement counted time twice")
            }
        }
    }

    func testInheritedTimeRetainsItsOriginalVersionWhileSameDayReadingGrows() throws {
        try readerPropertyCases(seed: 0x1210_a6e3, count: 72) { random, _ in
            let base = Double(random.int(1...500))
            let one = Double(random.int(1...500)), two = Double(random.int(1...500))
            let first = noon.addingTimeInterval(20), second = noon.addingTimeInterval(40)
            let initial = CloudReadingStatsContribution(deviceID: "A", secondsByDay: [day: base])
            for inherited in [initial, initial.versioned(at: noon)] {
                var state = CloudReadingStatsState()
                state.merge(inherited, localDeviceID: "A")
                state.reset()
                record(one, in: &state)
                let saved = upload(&state, at: first)
                state = try readerPropertyReload(state)
                state.merge(saved, localDeviceID: "A")
                record(two, in: &state)
                let next = upload(&state, at: second)
                let trimmed = next.discardingVersions(through: first)
                try requireReaderProperty(next.secondsByDay == [day: base + one + two] && trimmed.secondsByDay == [day: two],
                                          "old=\(base), first=\(one), second=\(two), actual surviving=\(trimmed.secondsByDay)")
            }
        }
    }

    func testEarliestDisplayableFinishConvergesWithoutRewritingOriginalUploads() throws {
        try readerPropertyCases(seed: 0xf11e_7e57, count: 100) { random, _ in
            let days = (0..<random.int(2...5)).map { _ in random.int(0...7) }
            let archive = random.int(0...1) == 0
            let id = readerPropertyID(1)
            let archived = try JSONDecoder().decode(ReadingStats.self, from: Data(
                #"{"archive":{"through":{"year":2024,"month":1,"day":2}}}"#.utf8
            ))
            let records = days.enumerated().map { index, offset in
                CloudReadingStatsContribution(deviceID: "peer\(index)", finishedDayByBook: [key: "2024-01-0\(offset + 2)"])
            }
            let delivery = random.shuffled(Array(records.indices))
            for localIndex in records.indices where !(archive && days[localIndex] == 0) {
                let date = noon.addingTimeInterval(Double(days[localIndex]) * 86_400)
                var state = CloudReadingStatsState(local: archive ? archived : .init(), provenance: .publicOnly)
                state.markLocalFinished(bookID: id, at: date, calendar: calendar)
                for index in delivery where index != localIndex { state.merge(records[index], localDeviceID: "owner") }
                state.resolveFinishedBooks([key: id])
                state = try readerPropertyReload(state)
                for publicOnly in [false, true] {
                    let actual = publicOnly ? state.publicDisplayStats(calendar: calendar) : state.displayStats(calendar: calendar)
                    let eligible = days.filter { publicOnly || !archive || $0 > 0 }
                    let displayed = eligible.min().map { ["2024-01-0\($0 + 2)"] } ?? []
                    let logged = actual.logs.filter { $0.finishedBookIDs.contains(id) }.map(\.day.key)
                    try requireReaderProperty(logged == displayed && actual.allFinishedBookIDs == [id],
                                              "public=\(publicOnly), archive=\(archive), days=\(days), logged=\(logged), expected=\(displayed)")
                }
                try requireReaderProperty(state.ownContribution(deviceID: "owner") { _ in self.key }.finishedDayByBook
                                          == records[localIndex].finishedDayByBook, "cloud display rewrote local finish")
            }
        }
    }

    func testResetWithdrawalReconciliationAndPublicRestoreKeepFinishProvenance() throws {
        try readerPropertyCases(seed: 0x98ae_7712, count: 96) { random, _ in
            let book = readerPropertyID(1), hidden = readerPropertyID(2), backedUp = readerPropertyID(3)
            let date = noon.addingTimeInterval(Double(random.int(0...60)) * 86_400)
            let later = date.addingTimeInterval(Double(random.int(1...20)) * 86_400)
            let publicDay = ReadingDay(date: date, calendar: calendar).key
            for reset in [false, true] {
                var state = CloudReadingStatsState()
                state.markLocalFinished(bookID: book, at: date, calendar: calendar)
                state.markLocalFinished(bookID: hidden, at: later, calendar: calendar, isPrivate: true)
                if reset { state.reset() }
                state = try readerPropertyReload(state)
                try requireReaderProperty(state.ownContribution(deviceID: "A") { _ in nil }.finishedDayByBook.isEmpty,
                                          "offline book cannot be published before resolution")
                let resolve: (UUID) -> String? = { $0 == book ? self.key : "hidden" }
                let original = state.ownContribution(deviceID: "A", bookKey: resolve)
                try requireReaderProperty(original.finishedDayByBook == [key: publicDay], "offline public finish lost or private leaked")
                state.withdrawBooks(keys: [key], ids: [book])
                state.markLocalFinished(bookID: book, at: later, calendar: calendar, isPrivate: true)
                state = try readerPropertyReload(state)
                try requireReaderProperty(state.ownContribution(deviceID: "A", bookKey: resolve).finishedDayByBook.isEmpty
                                          && !state.publicDisplayStats(calendar: calendar).allFinishedBookIDs.contains(book),
                                          "withdrawal exposed private reread")
                try requireReaderProperty(!state.reconcileWithdrawals(publicBooks: [backedUp: key], vaultBookKeys: [key]),
                                          "shared vault key was restored")
                try requireReaderProperty(state.reconcileWithdrawals(publicBooks: [book: key], vaultBookKeys: [])
                                          && state.ownContribution(deviceID: "A", bookKey: resolve) == original,
                                          "earliest public finish did not survive reversal")
                try requireReaderProperty(!state.reconcileWithdrawals(publicBooks: [book: key], vaultBookKeys: []),
                                          "reset=\(reset): repeated reconciliation changed state")
                try requireReaderProperty(state.publicDisplayStats(calendar: calendar).allFinishedBookIDs == (reset ? [] : [book]),
                                          "reset=\(reset): reversal restored the wrong displayed finishes")

                let remoteOnly = readerPropertyID(4)
                let another = "another"
                state.merge(.init(deviceID: "B", finishedDayByBook: [another: publicDay, "hidden": publicDay]), localDeviceID: "A")
                state.resolveFinishedBooks([another: remoteOnly, "hidden": hidden])
                state.classifyVaultFinishedBooks([hidden])
                var stats = ReadingStats()
                stats.markFinished(bookID: backedUp, at: later, calendar: calendar)
                state.restore(stats, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
                state = try readerPropertyReload(state)
                let visible = state.publicDisplayStats(calendar: calendar).allFinishedBookIDs
                try requireReaderProperty(visible == (reset ? [remoteOnly, backedUp] : [book, remoteOnly, backedUp]),
                                          "reset=\(reset): unexpected public restore IDs \(visible)")
            }
        }
    }

    func testStoppedAndWithdrawnFinishesStayOutOfUploadsRegardlessOfQueueOrder() throws {
        try readerPropertyCases(seed: 0xc19a_0653, count: 80) { random, _ in
            let key = "withheld-\(random.next())"
            let total = Double(random.int(1...1000))
            let local = CloudReadingStatsContribution(deviceID: "A", secondsByDay: [day: total],
                                                       finishedDayByBook: [key: day, "other": day])
            let stale = try CloudSyncEnvelope.make(.readingStats, key: "A", payload: local.versioned(at: noon),
                                                   updatedAt: noon, deviceID: "A")
            let later = noon.addingTimeInterval(Double(random.int(1...100)))
            for stopped in [false, true] {
                for pendingFirst in [false, true] {
                    var journal = CloudSyncJournal()
                    if pendingFirst { journal.enqueue(stale, localDigest: nil) }
                    if stopped {
                        journal.receiveServerDeletion(recordID: CloudSyncRecordKind.bookMeta.recordName(key: key))
                    } else {
                        journal.captureLocalChanges([], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [],
                                                    hiddenBookKeys: [key], deviceID: "B", now: later)
                    }
                    if !pendingFirst { journal.enqueue(stale, localDigest: nil) }
                    journal = try readerPropertyReload(journal)
                    journal.receive(stale)
                    let envelope = try XCTUnwrap(journal.batchEnvelope(for: stale.recordID, now: later))
                    let sent = try envelope.decodePayload(CloudReadingStatsContribution.self)
                    try requireReaderProperty(sent.secondsByDay == [day: total] && sent.finishedDayByBook == ["other": day],
                                              "stopped=\(stopped), pendingFirst=\(pendingFirst)")
                    journal.receive(envelope)
                    try requireReaderProperty(journal.batchEnvelope(for: stale.recordID, now: later) == nil,
                                              "acknowledged sanitized upload remained queued")
                }
            }
        }
    }

    func testRemoteResetBaselineSurvivesWithdrawalAndReload() throws {
        try readerPropertyCases(seed: 0xabe5_1000, count: 72) { random, _ in
            let total = Double(random.int(1...500))
            let item = readerPropertyID(1), unrelated = readerPropertyID(2)
            let initial = CloudReadingStatsContribution(
                deviceID: "C", secondsByDay: [day: total], finishedDayByBook: [key: day, "other": day]
            )
            for reset in [false, true] {
                var state = CloudReadingStatsState()
                state.merge(initial, localDeviceID: "A")
                state.resolveFinishedBooks([key: item, "other": unrelated])
                if reset { state.reset() }
                state.withdrawBooks(keys: [key], ids: [item])
                for _ in 0..<random.int(1...3) { state.merge(initial, localDeviceID: "A") }
                state = try readerPropertyReload(state)
                try requireReaderProperty(!state.publicDisplayStats(calendar: calendar).allFinishedBookIDs.contains(item),
                                          "withdrawn remote finish resurfaced")
                state.restoreWithdrawnBooks(keys: [key], ids: [item])
                state.merge(initial, localDeviceID: "A")
                let displayed = state.publicDisplayStats(calendar: calendar)
                try requireReaderProperty(displayed.allFinishedBookIDs == (reset ? [] : [item, unrelated])
                                          && seconds(state) == (reset ? 0 : total),
                                          "reset=\(reset) revived a reset remote counter or lost a visible one")
                try requireReaderProperty(state.ownContribution(deviceID: "A") { _ in self.key }.finishedDayByBook.isEmpty,
                                          "remote finish became a new local upload")
            }
        }
    }

    func testPublicRestoreNeverReclassifiesTheUndatedLocalArchive() throws {
        try readerPropertyCases(seed: 0x41f3_a87d, count: 64) { random, _ in
            let archived = Set((1...random.int(1...8)).map(readerPropertyID))
            let visible = Set((20...random.int(20...25)).map(readerPropertyID))
            let restored = Set((30...random.int(30...35)).map(readerPropertyID))
            let json: [String: Any] = ["archive": [
                "through": ["year": 2024, "month": 1, "day": 1],
                "finishedBookIDs": archived.map(\.uuidString).sorted(),
            ]]
            let local = try JSONDecoder().decode(ReadingStats.self, from: JSONSerialization.data(withJSONObject: json))
            var state = CloudReadingStatsState(local: local)
            for id in visible { state.markLocalFinished(bookID: id, at: noon, calendar: calendar) }
            try requireReaderProperty(state.displayStats(calendar: calendar).allFinishedBookIDs == archived.union(visible),
                                      "archive fixture is not visible in local history")
            var replacement = ReadingStats()
            for id in restored { replacement.markFinished(bookID: id, at: noon, calendar: calendar) }
            state.restore(replacement, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
            state = try readerPropertyReload(state)
            try requireReaderProperty(state.publicDisplayStats(calendar: calendar).allFinishedBookIDs == visible.union(restored),
                                      "public restore reclassified undated local history")
        }
    }

    func testFinishKeepsItsDateWhenMovingItWouldImmediatelyCompactIt() throws {
        var base = ReadingStats()
        func date(_ offset: Int) -> Date { noon.addingTimeInterval(Double(offset) * 86_400) }
        for offset in 0..<3_658 { base.record(seconds: 1, endingAt: date(offset), calendar: calendar) }
        let book = readerPropertyID(1), another = readerPropertyID(2)
        enum Occupant: CaseIterable { case none, readingTime, anotherFinish }
        for count in [3_659, 3_660] {
            for occupant in Occupant.allCases {
                for earlyOffset in [-1, 0] {
                    let later = date(count - 1), earlier = date(earlyOffset)
                    var local = base
                    if count == 3_660 { local.record(seconds: 1, endingAt: date(count - 2), calendar: calendar) }
                    local.markFinished(bookID: book, at: later, calendar: calendar)
                    if occupant == .readingTime { local.record(seconds: 1, endingAt: later, calendar: calendar) }
                    if occupant == .anotherFinish { local.markFinished(bookID: another, at: later, calendar: calendar) }
                    var state = CloudReadingStatsState(local: local, provenance: .publicOnly)
                    state.merge(.init(deviceID: "B", finishedDayByBook: [key: ReadingDay(date: earlier, calendar: calendar).key]),
                                localDeviceID: "A")
                    state.resolveFinishedBooks([key: book])
                    let expected = count == 3_660 && earlyOffset < 0 && occupant != .none ? later : earlier
                    let displayed = state.displayStats(calendar: calendar)
                    let dated = displayed.logs.filter { $0.finishedBookIDs.contains(book) }.map(\.day)
                    try requireReaderProperty(dated == [ReadingDay(date: expected, calendar: calendar)],
                                              "logs=\(count), occupant=\(occupant), earlyOffset=\(earlyOffset), dated=\(dated.map(\.key))")
                    try requireReaderProperty(displayed.allFinishedBookIDs == (occupant == .anotherFinish ? [book, another] : [book]),
                                              "logs=\(count), occupant=\(occupant), earlyOffset=\(earlyOffset): finish count changed")
                }
            }
        }
    }

    func testWithdrawalHidesInheritedFinishesWithoutErasingTheirBaseline() throws {
        try readerPropertyCases(seed: 0xa663_9d45, count: 16) { random, _ in
            let keys = (1...random.int(2...7)).map { "remote-only-\($0)" }
            let hidden = Set(random.shuffled(keys).dropFirst())
            let finishes = Dictionary(uniqueKeysWithValues: keys.map { ($0, day) })
            let inherited = CloudReadingStatsContribution(deviceID: "A", finishedDayByBook: finishes)
            var state = CloudReadingStatsState()
            state.merge(inherited, localDeviceID: "A")
            state.reset()
            state.withdrawBooks(keys: hidden)
            state = try readerPropertyReload(state)
            let visible = finishes.filter { !hidden.contains($0.key) }
            try requireReaderProperty(state.ownContribution(deviceID: "A") { _ in nil }.finishedDayByBook == visible,
                                      "withdrawn inherited finishes leaked without any local IDs")
            try requireReaderProperty(upload(&state, at: noon).finishedDayByBook == visible, "prepared preview leaked inherited finishes")
            state.restoreWithdrawnBooks(keys: hidden)
            try requireReaderProperty(state.ownContribution(deviceID: "A") { _ in nil }.finishedDayByBook == finishes,
                                      "reversing withdrawal erased inherited finishes")
        }
    }

    func testRemoteDeletionReleasesObsoleteResetCreditForRecreatedValues() throws {
        try readerPropertyCases(seed: 0x8681_274c, count: 18) { random, _ in
            let old = Double(random.int(2...500)), fresh = Double(random.int(1...500))
            let item = readerPropertyID(1)
            let oldValue = CloudReadingStatsContribution(deviceID: "B", secondsByDay: [day: old], finishedDayByBook: [key: day])
            let cutoff = noon.addingTimeInterval(10)
            let deletion = CloudReadingStatsContribution(deviceID: "B").discardingVersions(through: cutoff)
            let revived = CloudReadingStatsContribution(deviceID: "B", secondsByDay: [day: fresh], finishedDayByBook: [key: day])
                .versioned(at: cutoff.addingTimeInterval(1))
            for mergedDelivery in [false, true] {
                var state = CloudReadingStatsState()
                state.merge(oldValue.versioned(at: noon), localDeviceID: "A")
                state.resolveFinishedBooks([key: item])
                state.reset()
                if mergedDelivery {
                    state.merge(deletion.merged(with: revived), localDeviceID: "A")
                } else {
                    state.merge(deletion, localDeviceID: "A")
                    state = try readerPropertyReload(state)
                    state.merge(revived, localDeviceID: "A")
                }
                try requireReaderProperty(seconds(state) == fresh &&
                                          state.publicDisplayStats(calendar: calendar).allFinishedBookIDs == [item],
                                          "merged=\(mergedDelivery), old=\(old), fresh=\(fresh): obsolete reset credit suppressed recreation")
            }
        }
    }

    func testBackupResetCutoffRejectsUnprovenRemoteValuesEvenWithoutAMirror() throws {
        try readerPropertyCases(seed: 0x7e2c_6b10, count: 12) { random, _ in
            let cutoff = noon.addingTimeInterval(10)
            var source = CloudReadingStatsState()
            source.merge(CloudReadingStatsContribution(deviceID: "B").discardingVersions(through: cutoff), localDeviceID: "A")
            let snapshot = try readerPropertyReload(source.backupSnapshot(includeVault: false, calendar: calendar))
            let old = CloudReadingStatsContribution(deviceID: "B", secondsByDay: [day: Double(random.int(1...500))],
                                                    finishedDayByBook: [key: day])
            for stale in [old, old.versioned(at: cutoff)] {
                var target = CloudReadingStatsState()
                target.restore(snapshot, provenance: .publicOnly, calendar: calendar)
                target = try readerPropertyReload(target)
                target.merge(stale, localDeviceID: "C")
                try requireReaderProperty(seconds(target) == 0 && target.unresolvedFinishedBookKeys.isEmpty,
                                          "a restored deletion checkpoint admitted stale history")
            }
        }
    }

    func testOwnDeletionDropsPreviouslyInheritedFinishKeys() throws {
        for count in 1...5 {
            let finishes = Dictionary(uniqueKeysWithValues: (1...count).map { ("inherited-\($0)", day) })
            let known = CloudReadingStatsContribution(deviceID: "A", finishedDayByBook: finishes).versioned(at: noon)
            let cutoff = noon.addingTimeInterval(20)
            var state = CloudReadingStatsState()
            state.merge(known, localDeviceID: "A")
            state = try readerPropertyReload(state)
            state.merge(CloudReadingStatsContribution(deviceID: "A").discardingVersions(through: cutoff), localDeviceID: "A")
            try requireReaderProperty(state.ownContribution(deviceID: "A") { _ in nil }.finishedDayByBook.isEmpty,
                                      "inherited finishes=\(count): deletion left their baseline eligible")
            try requireReaderProperty(upload(&state, at: cutoff.addingTimeInterval(1)).finishedDayByBook.isEmpty,
                                      "inherited finishes=\(count): deleted finishes left the device again")
        }
    }

    func testOwnDeletionDoesNotRepublishUnresolvedOrAlreadyLoggedFinishes() throws {
        for resetFirst in [false, true] {
            let item = readerPropertyID(1), fresh = readerPropertyID(2)
            let cutoff = noon.addingTimeInterval(20)
            var state = CloudReadingStatsState()
            state.markLocalFinished(bookID: item, at: noon, calendar: calendar)
            if resetFirst { state.reset() }
            state = try readerPropertyReload(state)
            state.merge(CloudReadingStatsContribution(deviceID: "A").discardingVersions(through: cutoff), localDeviceID: "A")
            state.markLocalFinished(bookID: fresh, at: cutoff.addingTimeInterval(1), calendar: calendar)
            let resolve: (UUID) -> String? = { $0 == item ? "old" : "new" }
            let actual = state.prepareOwnContribution(deviceID: "A", capturedAt: cutoff.addingTimeInterval(2), bookKey: resolve)
            try requireReaderProperty(actual.finishedDayByBook == ["new": day],
                                      "reset=\(resetFirst): old local finish became publishable when its key resolved")
        }
    }

    func testPrivateRereadCannotReplaceCarriedPublicDayOrBecomeAnUpload() throws {
        for offset in [-2, -1, 0, 1, 2] {
            let publicID = readerPropertyID(1), privateID = readerPropertyID(2)
            var state = CloudReadingStatsState()
            state.markLocalFinished(bookID: publicID, at: noon, calendar: calendar)
            state.reset()
            let reread = noon.addingTimeInterval(Double(offset) * 86_400)
            state.markLocalFinished(bookID: publicID, at: reread, calendar: calendar, isPrivate: true)
            state.markLocalFinished(bookID: privateID, at: reread, calendar: calendar, isPrivate: true)
            let resolve: (UUID) -> String? = { $0 == publicID ? "original" : "private" }
            for resetAgain in [false, true] {
                if resetAgain { state.reset() }
                state = try readerPropertyReload(state)
                try requireReaderProperty(state.ownContribution(deviceID: "A", bookKey: resolve).finishedDayByBook == ["original": day],
                                          "offset=\(offset), resetAgain=\(resetAgain): a private reread changed cloud history")
            }
        }
    }

    func testSkewedPreparationPlacesNewFactsAfterTheLastCloudEvent() throws {
        try readerPropertyCases(seed: 0x6db3_f0c5, count: 18) { random, _ in
            let event = noon.addingTimeInterval(20)
            let added = Double(random.int(1...500)), old = Double(random.int(1...500))
            let finish = readerPropertyID(1)
            let cloud = CloudReadingStatsContribution(deviceID: "A", secondsByDay: [day: old]).versioned(at: event)
            let deletion = CloudReadingStatsContribution(deviceID: "A").discardingVersions(through: event)
            for cached in [cloud, deletion] {
                for skew in [-10.0, 0, 10.0] {
                    var state = CloudReadingStatsState()
                    state.merge(cached, localDeviceID: "A")
                    record(added, in: &state)
                    state.markLocalFinished(bookID: finish, at: noon, calendar: calendar)
                    state = try readerPropertyReload(state)
                    let snapshot = state.prepareOwnContribution(deviceID: "A", capturedAt: event.addingTimeInterval(skew)) { _ in self.key }
                    let newer = snapshot.discardingVersions(through: event)
                    try requireReaderProperty(newer.secondsByDay == [day: added] && newer.finishedDayByBook == [key: day],
                                              "deleted=\(cached.deletionCutoff != nil), skew=\(skew): new facts did not outlive the cloud event")
                }
            }
        }
    }
}
