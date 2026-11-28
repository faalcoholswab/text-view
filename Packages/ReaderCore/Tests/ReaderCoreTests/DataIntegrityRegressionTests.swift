import Foundation
import ReaderCore
import XCTest

final class DataIntegrityRegressionTests: XCTestCase {
    private let digestA = String(repeating: "a", count: 64)
    private let digestB = String(repeating: "b", count: 64)
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return calendar
    }()

    private func candidate(_ id: UUID = UUID(), title: String = "Book", size: UInt64 = 1_000,
                           format: BookFormat = .plainText, vault: Bool = false,
                           digest: String? = nil) -> BackupRestoreMatching.Candidate {
        .init(id: id, title: title, fileSizeBytes: size, format: format, isSecretVault: vault, contentSHA256: digest)
    }

    // MARK: Restore matching

    func testRestoreAppliesPositionsOnlyToVerifiedContent() {
        let sameID = UUID()
        let renamed = UUID()
        let exactLocal = candidate(sameID, digest: digestB)
        let exactEntry = candidate(sameID, digest: digestA)
        // Same title and size, different file: metadata only.
        let titleLocal = candidate(title: "Twin", size: 5, digest: digestB)
        let titleEntry = candidate(title: "Twin", size: 5, digest: String(repeating: "c", count: 64))
        // Renamed locally, same content: verified through the digest.
        let contentLocal = candidate(renamed, title: "New name", size: 7, digest: digestA.uppercased())
        let contentEntry = candidate(title: "Old name", size: 7, digest: digestA)
        // Only size and format agree: never a match.
        let sizeLocal = candidate(title: "Unrelated", size: 9, digest: digestB)
        let sizeEntry = candidate(title: "Legacy", size: 9)

        let outcomes = BackupRestoreMatching.match(
            entries: [exactEntry, titleEntry, contentEntry, sizeEntry],
            locals: [exactLocal, titleLocal, contentLocal, sizeLocal]
        )
        XCTAssertEqual(outcomes[exactEntry.id], .matched(localID: sameID, contentVerified: false))
        XCTAssertEqual(outcomes[titleEntry.id], .matched(localID: titleLocal.id, contentVerified: false))
        XCTAssertEqual(outcomes[contentEntry.id], .matched(localID: renamed, contentVerified: true))
        XCTAssertEqual(outcomes[sizeEntry.id], .unmatched)

        let verified = BackupRestoreMatching.match(entries: [candidate(sameID, digest: digestA)],
                                                   locals: [candidate(sameID, digest: digestA)])
        XCTAssertEqual(verified[sameID], .matched(localID: sameID, contentVerified: true))
        // A legacy backup without digests cannot prove content, even for the same ID.
        let legacy = BackupRestoreMatching.match(entries: [candidate(sameID)], locals: [candidate(sameID, digest: digestA)])
        XCTAssertEqual(legacy[sameID], .matched(localID: sameID, contentVerified: false))
    }

    func testAmbiguousContentAndTitleMatchesStayUnmatched() {
        let first = candidate(title: "Same", digest: digestA)
        let second = candidate(title: "Same", digest: digestA)
        let entry = candidate(title: "Same", digest: digestA)
        XCTAssertEqual(BackupRestoreMatching.match(entries: [entry], locals: [first, second])[entry.id], .unmatched)
        let otherEntry = candidate(title: "Same", digest: digestA)
        let outcomes = BackupRestoreMatching.match(entries: [entry, otherEntry], locals: [first])
        XCTAssertEqual(outcomes[entry.id], .unmatched)
        XCTAssertEqual(outcomes[otherEntry.id], .unmatched)
        let vaultID = UUID()
        XCTAssertEqual(BackupRestoreMatching.match(entries: [candidate(vaultID)], locals: [candidate(vaultID, vault: true)])[vaultID],
                       .vaultConflict)
    }

    func testEntriesSharingOneIDNeverApplyToAnyBook() {
        let shared = UUID()
        let firstLocal = candidate(title: "First", size: 3, digest: digestA)
        let secondLocal = candidate(title: "Second", size: 4, digest: digestB)
        let sameIDLocal = candidate(shared, title: "Same", size: 5, digest: digestA)
        // Each entry alone would match a different local book as verified.
        let outcomes = BackupRestoreMatching.match(
            entries: [candidate(shared, title: "First", size: 3, digest: digestA),
                      candidate(shared, title: "Second", size: 4, digest: digestB)],
            locals: [firstLocal, secondLocal, sameIDLocal]
        )
        XCTAssertEqual(outcomes, [shared: .unmatched])
    }

    func testRestoreHashesOnlySameSizeFilesAndReusesOnlyUniqueContent() {
        let entry = candidate(size: 10, format: .epub, digest: digestA)
        let legacy = candidate(size: 20, format: .epub)
        let sameSize = candidate(size: 10, format: .epub)
        let otherFormat = candidate(size: 10, format: .pdf)
        let sizeOfLegacy = candidate(size: 20, format: .epub)
        XCTAssertEqual(
            BackupRestoreMatching.contentCheckCandidates(entries: [entry, legacy],
                                                         locals: [sameSize, otherFormat, sizeOfLegacy]),
            [sameSize.id]
        )

        typealias Ref = BackupRestoreMatching.ContentRef
        let unique = Ref(id: UUID(), format: .epub, digest: digestA)
        let local = Ref(id: UUID(), format: .epub, digest: digestA.uppercased())
        XCTAssertEqual(BackupRestoreMatching.uniqueContentMatches(entries: [unique], locals: [local]), [unique.id: local.id])
        // Two local copies with the content: which one is reused would depend on order, so neither is.
        let twin = Ref(id: UUID(), format: .epub, digest: digestA)
        XCTAssertEqual(BackupRestoreMatching.uniqueContentMatches(entries: [unique], locals: [local, twin]), [:])
        let secondEntry = Ref(id: UUID(), format: .epub, digest: digestA)
        XCTAssertEqual(BackupRestoreMatching.uniqueContentMatches(entries: [unique, secondEntry], locals: [local]), [:])
        let pdf = Ref(id: UUID(), format: .pdf, digest: digestA)
        XCTAssertEqual(BackupRestoreMatching.uniqueContentMatches(entries: [pdf], locals: [local]), [:])
    }

    // MARK: Full backup completeness

    func testArchiveManifestRecordsMissingFilesAndOlderManifestsStillDecode() throws {
        let present = LibraryBackupSnapshot.BookEntry(
            bookID: UUID(), title: "Present", fileSizeBytes: 3, preferredEncodingID: nil, progress: nil, bookmarks: [],
            contentSHA256: digestA, archiveFilePath: "books/x.txt"
        )
        let absent = LibraryBackupSnapshot.BookEntry(
            bookID: UUID(), title: "Absent", fileSizeBytes: 3, preferredEncodingID: nil, progress: nil, bookmarks: []
        )
        var snapshot = LibraryBackupSnapshot(books: [present, absent], viewerSettings: .init())
        XCTAssertFalse(snapshot.isCompleteArchive)
        XCTAssertEqual(snapshot.archiveMissingBookIDs, [absent.bookID])
        snapshot.missingBookFiles = [.init(bookID: absent.bookID, reason: .changed)]
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: snapshot.encodedJSON())
        XCTAssertEqual(decoded.missingBookFiles, snapshot.missingBookFiles)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.encodedJSON()) as? [String: Any])
        json["missingBookFiles"] = [["bookID": absent.bookID.uuidString, "reason": "fromTheFuture"]]
        let future = try LibraryBackupSnapshot.decode(fromJSON: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(future.missingBookFiles?.first?.reason, .unavailable)
        json.removeValue(forKey: "missingBookFiles")
        let older = try LibraryBackupSnapshot.decode(fromJSON: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(older.missingBookFiles)
        XCTAssertEqual(older.books.count, 2)
    }

    // MARK: Import dedup revalidation

    func testStaleDuplicateMatchIsNotAcknowledged() {
        let matched = Book(title: "Book", format: .epub, relativePath: "Library/x.epub", fileSizeBytes: 10,
                           contentSHA256: digestA)
        XCTAssertTrue(ImportDuplicateRevalidation.stillMatches(current: matched, matched: matched))
        XCTAssertFalse(ImportDuplicateRevalidation.stillMatches(current: nil, matched: matched))
        var moved = matched
        moved.isSecretVault = true
        moved.relativePath = "Library/.secret/x.epub"
        XCTAssertFalse(ImportDuplicateRevalidation.stillMatches(current: moved, matched: matched))
        var replaced = matched
        replaced.contentSHA256 = digestB
        XCTAssertFalse(ImportDuplicateRevalidation.stillMatches(current: replaced, matched: matched))
    }

    func testRelinkedOrChangedOriginalIsNotTheHashedFile() {
        let bookmark = Data([1, 2, 3])
        XCTAssertTrue(ImportDuplicateRevalidation.isSameFile(
            hashed: 1, current: 1, linked: true, hashedBookmark: bookmark, currentBookmark: bookmark
        ))
        // The row was relinked to another original while it was hashed.
        XCTAssertFalse(ImportDuplicateRevalidation.isSameFile(
            hashed: 1, current: 1, linked: true, hashedBookmark: bookmark, currentBookmark: Data([9])
        ))
        // The original changed in place (another identity) or is gone.
        XCTAssertFalse(ImportDuplicateRevalidation.isSameFile(
            hashed: 1, current: 2, linked: true, hashedBookmark: bookmark, currentBookmark: bookmark
        ))
        XCTAssertFalse(ImportDuplicateRevalidation.isSameFile(
            hashed: 1, current: nil, linked: false, hashedBookmark: nil, currentBookmark: nil
        ))
        XCTAssertTrue(ImportDuplicateRevalidation.isSameFile(
            hashed: 1, current: 1, linked: false, hashedBookmark: nil, currentBookmark: nil
        ))
    }

    // MARK: Deletion cleanup journal

    func testDeletionCleanupRemovesOnlyUnreferencedManagedFiles() throws {
        let id = UUID()
        let copied = Book(id: id, title: "Gone", format: .epub, relativePath: "Library/\(id.uuidString).epub",
                          fileSizeBytes: 1)
        // An entry without recorded files (older journal): both managed locations, unfingerprinted.
        var journal = LibraryDeletionJournal()
        journal.record([.init(copied)])
        let decoded = try JSONDecoder().decode(LibraryDeletionJournal.self, from: JSONEncoder().encode(journal))
        let legacy = try XCTUnwrap(decoded.entries.first)
        let both = ["Library/\(id.uuidString).epub", "Library/.secret/\(id.uuidString).epub"]
        XCTAssertEqual(LibraryDeletionJournal.candidateFiles(for: legacy).map(\.path), both)

        let linked = Book(id: UUID(), title: "Linked", format: .pdf, relativePath: "", fileSizeBytes: 1, storageMode: .linked)
        XCTAssertEqual(LibraryDeletionJournal.candidateFiles(for: .init(linked)), [])
        let foreign = Book(id: UUID(), title: "Other", format: .pdf, relativePath: "Library/\(UUID().uuidString).pdf",
                           fileSizeBytes: 1)
        XCTAssertEqual(LibraryDeletionJournal.candidateFiles(for: .init(foreign)), [])
        let escape = Book(id: id, title: "Escape", format: .pdf, relativePath: "Library/../\(id.uuidString).pdf",
                          fileSizeBytes: 1)
        XCTAssertEqual(LibraryDeletionJournal.candidateFiles(for: .init(escape)), [])
        // A recorded path outside the book's own managed locations is never a candidate.
        let outside = LibraryDeletionJournal.Entry(copied, files: [.init(path: "Library/other.epub", fingerprint: nil)])
        XCTAssertEqual(LibraryDeletionJournal.candidateFiles(for: outside), [])
    }

    func testDeletionLeftoverIsRemovedWhenTheSameIDIsRestoredIntoTheOtherTier() throws {
        let id = UUID()
        let publicPath = "Library/\(id.uuidString).epub"
        let vaultPath = "Library/.secret/\(id.uuidString).epub"
        let deletedFile = LibraryDeletionJournal.FileFingerprint(size: 10, inode: 7, device: 1, modifiedNanoseconds: 99)
        let deleted = Book(id: id, title: "Gone", format: .epub, relativePath: publicPath, fileSizeBytes: 10)
        let entry = LibraryDeletionJournal.Entry(deleted, files: [.init(path: publicPath, fingerprint: deletedFile)])
        let decoded = try JSONDecoder().decode(
            LibraryDeletionJournal.Entry.self, from: JSONEncoder().encode(entry)
        )
        XCTAssertEqual(decoded, entry)
        let file = try XCTUnwrap(LibraryDeletionJournal.candidateFiles(for: decoded).first)

        // The ID is live again in the vault: the old public leftover still goes, the restored
        // book's cover and converted copies stay.
        XCTAssertEqual(LibraryDeletionJournal.action(for: file, referenced: false, current: deletedFile), .remove)
        XCTAssertFalse(LibraryDeletionJournal.removesIDKeyedFiles(for: decoded, liveIDs: [id]))
        XCTAssertTrue(LibraryDeletionJournal.removesIDKeyedFiles(for: decoded, liveIDs: []))
        // A live row records the path (rolled-back deletion), or another file is there now: kept.
        XCTAssertEqual(LibraryDeletionJournal.action(for: file, referenced: true, current: deletedFile), .release)
        var other = deletedFile
        other.inode = 8
        XCTAssertEqual(LibraryDeletionJournal.action(for: file, referenced: false, current: other), .release)
        XCTAssertEqual(LibraryDeletionJournal.action(for: file, referenced: false, current: nil), .release)
        XCTAssertFalse(LibraryDeletionJournal.candidateFiles(for: decoded).contains { $0.path == vaultPath })
    }

    // MARK: Vault statistics withdrawal

    func testFailedOrReversedVaultMoveRestoresWithdrawnStatistics() throws {
        let id = UUID()
        let key = "sha-\(digestA)"
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 7, hour: 20)))
        var state = CloudReadingStatsState()
        state.merge(CloudReadingStatsContribution(deviceID: "A", finishedDayByBook: [key: "2024-03-01"]), localDeviceID: "A")
        state.reset()
        state.markLocalFinished(bookID: id, at: day, calendar: calendar, isPrivate: false)
        let before = state.ownContribution(deviceID: "A") { $0 == id ? key : nil }
        XCTAssertEqual(before.finishedDayByBook[key], "2024-03-01")

        state.withdrawBooks(keys: [key], ids: [id])
        XCTAssertNil(state.ownContribution(deviceID: "A") { $0 == id ? key : nil }.finishedDayByBook[key])
        XCTAssertFalse(state.publicDisplayStats(calendar: calendar).logs.contains { $0.finishedBookIDs.contains(id) })

        // Another vault book still uses the key: it stays withdrawn.
        XCTAssertFalse(state.reconcileWithdrawals(publicBooks: [UUID(): key], vaultBookKeys: [key]))
        // The move never committed (or the book left the vault): everything comes back.
        XCTAssertTrue(state.reconcileWithdrawals(publicBooks: [id: key], vaultBookKeys: []))
        XCTAssertEqual(state.ownContribution(deviceID: "A") { $0 == id ? key : nil }, before)
        XCTAssertTrue(state.publicDisplayStats(calendar: calendar).logs.contains { $0.finishedBookIDs.contains(id) })
        XCTAssertFalse(state.reconcileWithdrawals(publicBooks: [id: key], vaultBookKeys: []))

        // A withdrawal survives a save and load until it is reconciled.
        state.withdrawBooks(keys: [key], ids: [id])
        let reloaded = try JSONDecoder().decode(CloudReadingStatsState.self, from: JSONEncoder().encode(state))
        var restored = reloaded
        XCTAssertTrue(restored.reconcileWithdrawals(publicBooks: [id: key], vaultBookKeys: []))
        XCTAssertEqual(restored.ownContribution(deviceID: "A") { $0 == id ? key : nil }, before)
    }

    func testFinishingAgainInTheVaultKeepsTheEarlierPublicFinish() throws {
        let id = UUID()
        let key = "sha-\(digestA)"
        let publicDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 7, hour: 20)))
        let vaultDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 9, hour: 20)))
        var state = CloudReadingStatsState()
        state.markLocalFinished(bookID: id, at: publicDay, calendar: calendar, isPrivate: false)
        state.withdrawBooks(keys: [key], ids: [id])
        state.markLocalFinished(bookID: id, at: vaultDay, calendar: calendar, isPrivate: true)
        XCTAssertFalse(state.publicDisplayStats(calendar: calendar).allFinishedBookIDs.contains(id))

        XCTAssertTrue(state.reconcileWithdrawals(publicBooks: [id: key], vaultBookKeys: []))
        let shown = state.publicDisplayStats(calendar: calendar)
        let finish = try XCTUnwrap(shown.logs.first { $0.finishedBookIDs.contains(id) })
        XCTAssertEqual(finish.day, ReadingDay(date: publicDay, calendar: calendar))
        XCTAssertEqual(state.ownContribution(deviceID: "A") { $0 == id ? key : nil }.finishedDayByBook[key],
                       ReadingDay(date: publicDay, calendar: calendar).key)

        // A book first finished in the vault stays private after leaving it.
        let vaultOnly = UUID()
        state.withdrawBooks(keys: [], ids: [vaultOnly])
        state.markLocalFinished(bookID: vaultOnly, at: vaultDay, calendar: calendar, isPrivate: true)
        state.reconcileWithdrawals(publicBooks: [vaultOnly: "other"], vaultBookKeys: [])
        XCTAssertFalse(state.publicDisplayStats(calendar: calendar).allFinishedBookIDs.contains(vaultOnly))
    }

    func testPublicRestoreKeepsLocalCompletionsItCouldNotRemap() throws {
        let kept = UUID()
        let restoredBook = UUID()
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 4, day: 2, hour: 21)))
        var state = CloudReadingStatsState()
        state.markLocalFinished(bookID: kept, at: day, calendar: calendar, isPrivate: false)
        // The backup named `kept` too, but the restore could not verify it, so the remap dropped it.
        var backup = ReadingStats()
        backup.record(seconds: 600, endingAt: day, calendar: calendar)
        backup.markFinished(bookID: restoredBook, at: day, calendar: calendar)
        backup.markFinished(bookID: UUID(), at: day, calendar: calendar)
        let remapped = backup.remappingFinishedBooks([restoredBook: restoredBook], keepingOnlyMapped: true)
        XCTAssertEqual(backup.allFinishedBookIDs.count - remapped.allFinishedBookIDs.count, 1)

        state.restore(remapped, provenance: .publicOnly, preservePrivate: true, calendar: calendar)
        let shown = state.publicDisplayStats(calendar: calendar)
        XCTAssertEqual(shown.allFinishedBookIDs, [kept, restoredBook])
        XCTAssertEqual(shown.logs.reduce(0) { $0 + $1.seconds }, 600, accuracy: 0.001)
    }

    func testPublicRestoreNeverPublishesCompletionsFromTheCompactedLocalArchive() throws {
        let archived = UUID()
        let recent = UUID()
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: 12)))
        var state = CloudReadingStatsState()
        state.markLocalFinished(bookID: archived, at: start, calendar: calendar, isPrivate: false)
        // Enough later days to compact the first one into the archive, whose provenance is unknown.
        for offset in 1...3_700 {
            let day = try XCTUnwrap(calendar.date(byAdding: .day, value: offset, to: start))
            state.recordLocal(seconds: 120, endingAt: day, calendar: calendar, isPrivate: false)
        }
        let last = try XCTUnwrap(calendar.date(byAdding: .day, value: 3_700, to: start))
        state.markLocalFinished(bookID: recent, at: last, calendar: calendar, isPrivate: false)
        let before = state.publicDisplayStats(calendar: calendar).allFinishedBookIDs
        XCTAssertEqual(before, [recent])
        XCTAssertTrue(state.displayStats(calendar: calendar).allFinishedBookIDs.contains(archived))

        state.restore(ReadingStats(), provenance: .publicOnly, preservePrivate: true, calendar: calendar)
        XCTAssertEqual(state.publicDisplayStats(calendar: calendar).allFinishedBookIDs, [recent])
    }
}
