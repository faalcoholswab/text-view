import Foundation
@testable import ReaderCore
import XCTest

final class CloudSyncMergeStructureTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_704_196_800)

    private func envelope(
        _ kind: CloudSyncRecordKind = .bookmark, key: String = "mark", at offset: TimeInterval = 0, device: String = "A",
        deleted: Bool = false, bookKey: String? = "book", payload: String = "p", version: Int = CloudSyncEnvelope.currentVersion
    ) -> CloudSyncEnvelope {
        CloudSyncEnvelope(
            version: version, recordID: kind.recordName(key: key), recordKind: kind, updatedAt: base.addingTimeInterval(offset),
            deviceID: device, isDeleted: deleted, bookKey: bookKey, payload: Data(payload.utf8)
        )
    }

    private func collection(_ bookKeys: [String], at offset: TimeInterval = 0) throws -> CloudSyncEnvelope {
        let payload = CloudCollectionPayload(
            collection: BookCollection(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "모음", createdAt: base),
            bookKeys: bookKeys
        )
        return try CloudSyncEnvelope.make(.collection, key: "c1", payload: payload, updatedAt: base.addingTimeInterval(offset), deviceID: "B")
    }

    private func hiding(_ keys: Set<String>, in journal: inout CloudSyncJournal) {
        journal.captureLocalChanges(
            [], scope: .partial(bookKeys: [], recordIDs: []), availableBookKeys: [], hiddenBookKeys: keys, deviceID: "A", now: base
        )
    }

    func testLastWriterWinsTieBreaksInPriorityOrder() {
        let pairs: [(CloudSyncEnvelope, CloudSyncEnvelope, winner: Int)] = [
            (envelope(at: 1), envelope(at: 0, deleted: true, payload: "z"), 0),
            (envelope(device: "Z"), envelope(device: "A", deleted: true), 1),
            (envelope(device: "A", payload: "z"), envelope(device: "B", payload: "a"), 1),
            (envelope(payload: "b"), envelope(payload: "ab"), 0),
            (envelope(payload: "p", version: 3), envelope(payload: "p", version: 2), 0),
            (envelope(bookKey: "a"), envelope(bookKey: nil), 0),
            (envelope(bookKey: nil), envelope(bookKey: "a"), 1),
            (envelope(bookKey: "b"), envelope(bookKey: "c"), 1),
        ]
        for (offset, pair) in pairs.enumerated() {
            let expected = pair.winner == 0 ? pair.0 : pair.1
            XCTAssertEqual(CloudSyncConflictResolver.lastWriterWins(pair.0, pair.1), expected, "pair \(offset)")
            XCTAssertEqual(CloudSyncConflictResolver.lastWriterWins(pair.1, pair.0), expected, "pair \(offset) reversed")
        }
    }

    func testReceiveDecisionsForFreshEqualAndUnsupportedRecords() {
        var journal = CloudSyncJournal()
        let remote = envelope()
        XCTAssertEqual(journal.receive(envelope(version: 1)), .unchanged)
        XCTAssertNil(journal.mirror[remote.recordID])
        XCTAssertEqual(journal.receive(remote, serverSystemFields: Data([1])), .acceptRemote(remote))
        XCTAssertEqual(journal.mirror[remote.recordID]?.needsApply, true)
        XCTAssertEqual(journal.mirror[remote.recordID]?.serverSystemFields, Data([1]))
        XCTAssertNil(journal.pending[remote.recordID])
        XCTAssertEqual(journal.receive(remote), .unchanged)
        XCTAssertEqual(journal.mirror[remote.recordID]?.serverSystemFields, Data([1]))
    }

    func testEqualTimestampConflictsBreakOnDeviceID() {
        var lower = CloudSyncJournal()
        lower.enqueue(envelope(device: "A", payload: "local"), localDigest: "d")
        let laterDevice = envelope(device: "B", payload: "remote")
        XCTAssertEqual(lower.receive(laterDevice), .acceptRemote(laterDevice))
        XCTAssertNil(lower.pending[laterDevice.recordID])
        XCTAssertEqual(lower.mirror[laterDevice.recordID]?.envelope, laterDevice)

        var higher = CloudSyncJournal()
        let local = envelope(device: "B", payload: "local")
        higher.enqueue(local, localDigest: "d")
        XCTAssertEqual(higher.receive(envelope(device: "A", payload: "remote")), .keepLocal(local))
        XCTAssertEqual(higher.pending[local.recordID]?.envelope, local)
        XCTAssertEqual(higher.mirror[local.recordID]?.envelope, local)
    }

    func testNewerRemoteReplacesPendingAndOlderRemoteKeepsIt() {
        var journal = CloudSyncJournal()
        let local = envelope(at: 10, payload: "local")
        journal.enqueue(local, localDigest: "d")
        XCTAssertEqual(journal.receive(envelope(at: 5, payload: "old")), .keepLocal(local))
        XCTAssertEqual(journal.pending[local.recordID]?.envelope, local)
        let newer = envelope(at: 20, payload: "new")
        XCTAssertEqual(journal.receive(newer), .acceptRemote(newer))
        XCTAssertNil(journal.pending[local.recordID])
    }

    func testHiddenBookRecordsAreRevokedAndQueuedForDeletion() {
        var journal = CloudSyncJournal()
        hiding(["hidden"], in: &journal)
        let remote = envelope(bookKey: "hidden")
        XCTAssertEqual(journal.receive(remote), .revoked)
        XCTAssertNil(journal.mirror[remote.recordID])
        XCTAssertNil(journal.pending[remote.recordID])
        XCTAssertEqual(journal.pendingDeletes[remote.recordID]?.recordType, "Bookmark")
    }

    func testCollectionsDropHiddenBooksAndRepublishTheScrubbedCopy() throws {
        var journal = CloudSyncJournal()
        hiding(["hidden"], in: &journal)
        let remote = try collection(["hidden", "kept"])
        let scrubbed = try collection(["kept"])
        XCTAssertEqual(journal.receive(remote), .merged(scrubbed))
        XCTAssertEqual(journal.pending[remote.recordID]?.envelope, scrubbed)
        XCTAssertEqual(journal.mirror[remote.recordID]?.envelope, scrubbed)
        XCTAssertEqual(journal.mirror[remote.recordID]?.needsApply, true)

        var clean = CloudSyncJournal()
        let untouched = try collection(["kept"])
        XCTAssertEqual(clean.receive(untouched), .acceptRemote(untouched))
        XCTAssertNil(clean.pending[untouched.recordID])
    }

    func testStoppedBookDefersChildrenUntilMetadataReturns() {
        var journal = CloudSyncJournal()
        let meta = envelope(.bookMeta, key: "book", bookKey: "book", payload: "{}")
        journal.receiveServerDeletion(recordID: meta.recordID)
        XCTAssertEqual(journal.stoppedBookKeys, ["book"])
        let child = envelope(bookKey: "book")
        XCTAssertEqual(journal.receive(child), .unchanged)
        XCTAssertNil(journal.mirror[child.recordID])
        XCTAssertEqual(journal.receive(meta.tombstone(at: base, deviceID: "B")), .unchanged)
        XCTAssertEqual(journal.stoppedBookKeys, ["book"])
        XCTAssertEqual(journal.receive(meta), .acceptRemote(meta))
        XCTAssertEqual(journal.stoppedBookKeys, [])
        XCTAssertEqual(journal.mirror[child.recordID]?.envelope, child)
        XCTAssertEqual(journal.mirror[meta.recordID]?.envelope, meta)
    }
}
