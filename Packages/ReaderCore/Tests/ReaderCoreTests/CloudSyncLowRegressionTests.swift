import Foundation
import XCTest
@testable import ReaderCore

final class CloudSyncLowRegressionTests: XCTestCase {
    func testNilAndEmptyBookKeysConvergeInEitherDeliveryOrder() {
        let missing = folder(bookKey: nil)
        let empty = folder(bookKey: "")
        XCTAssertNotEqual(missing, empty)
        for (first, second) in [(missing, empty), (empty, missing)] {
            XCTAssertEqual(CloudSyncConflictResolver.preferred(first, second), empty)
            var journal = CloudSyncJournal()
            journal.receive(first)
            journal.receive(second)
            XCTAssertEqual(journal.liveEnvelopes(of: .folder), [empty])
        }
    }

    func testPersistedMaximumRetryCountsBackOffUploadsAndDeletes() throws {
        struct Queues: Encodable {
            let pending: [String: CloudSyncJournal.PendingUpload]
            let pendingDeletes: [String: CloudSyncJournal.PendingDelete]
        }
        let save = folder(bookKey: nil)
        let deleteID = CloudSyncRecordKind.bookMeta.recordName(key: "withdrawn")
        let queues = Queues(
            pending: [save.recordID: .init(envelope: save, attempts: Int.max, notBefore: nil)],
            pendingDeletes: [deleteID: .init(
                recordType: CloudSyncRecordKind.bookMeta.recordType, attempts: Int.max, notBefore: nil
            )]
        )
        var journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(queues))
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let maxDelay = CloudSyncJournal.maxRetryDelay
        let saveDue = now.addingTimeInterval(maxDelay)
        let deleteDue = now.addingTimeInterval(2 * maxDelay)
        XCTAssertEqual(journal.recordFailure(recordID: save.recordID, now: now), saveDue)
        XCTAssertEqual(journal.recordFailure(recordID: deleteID, now: now, retryAfter: 2 * maxDelay), deleteDue)

        journal = try JSONDecoder().decode(CloudSyncJournal.self, from: JSONEncoder().encode(journal))
        let attempts = try XCTUnwrap(journal.pending[save.recordID]?.attempts)
        XCTAssertEqual(journal.pendingDeletes[deleteID]?.attempts, attempts)
        XCTAssertEqual(CloudSyncJournal.retryDelay(afterAttempts: attempts), maxDelay)
        XCTAssertLessThan(CloudSyncJournal.retryDelay(afterAttempts: attempts - 1), maxDelay)
        XCTAssertTrue(journal.promoteDue(now: saveDue.addingTimeInterval(-1), includingFresh: false).isEmpty)
        let first = journal.promoteDue(now: saveDue, includingFresh: false)
        XCTAssertEqual(first.saves, [save.recordID])
        XCTAssertTrue(first.deletes.isEmpty)
        XCTAssertEqual(journal.promoteDue(now: deleteDue, includingFresh: false).deletes, [deleteID])
    }

    private func folder(bookKey: String?) -> CloudSyncEnvelope {
        CloudSyncEnvelope(
            recordID: CloudSyncRecordKind.folder.recordName(key: "one"), recordKind: .folder,
            updatedAt: Date(timeIntervalSinceReferenceDate: 10), deviceID: "A", bookKey: bookKey, payload: Data([1])
        )
    }
}
