import Foundation
import ReaderCore
import XCTest

final class ImportReplayCleanupTests: XCTestCase {
    func testImportEndingInConflictDuringTheReplayKeepsItsParts() {
        let importing = UUID()
        var running: Set<UUID> = [importing]
        let journals: Set<UUID> = [importing]
        var cleanup = ImportReplayCleanup()

        XCTAssertFalse(cleanup.claim(importing, isActive: running.contains(importing)))
        // Its commit ends with a recovery conflict, which keeps the journal and the staged copy.
        running.remove(importing)

        for location in [ImportReplayCleanup.Location.incoming, .privateStaging] {
            XCTAssertFalse(cleanup.mayRemovePart(
                of: importing, in: location, isActive: { running.contains(importing) },
                hasJournal: { journals.contains(importing) }
            ))
        }
    }

    func testImportJournaledAfterTheListingKeepsItsPartWhenItEndsDuringTheProbe() {
        let importing = UUID()
        var running: Set<UUID> = [importing]
        var journals: Set<UUID> = []
        let cleanup = ImportReplayCleanup()
        func importEndsWithConflict() {
            journals.insert(importing)
            running.remove(importing)
        }

        let removedWhileRacing = cleanup.mayRemovePart(
            of: importing, in: .privateStaging,
            isActive: { running.contains(importing) },
            hasJournal: {
                let found = journals.contains(importing)
                importEndsWithConflict()
                return found
            }
        )
        if running.contains(importing) { importEndsWithConflict() }
        let removedAfterward = cleanup.mayRemovePart(
            of: importing, in: .privateStaging,
            isActive: { running.contains(importing) }, hasJournal: { journals.contains(importing) }
        )

        XCTAssertFalse(removedWhileRacing)
        XCTAssertFalse(removedAfterward)
    }

    func testReplayStillRemovesAbandonedAndSettledParts() {
        let abandoned = UUID()
        let installed = UUID()
        let conflicted = UUID()
        var cleanup = ImportReplayCleanup()
        XCTAssertTrue(cleanup.claim(installed, isActive: false))
        XCTAssertTrue(cleanup.claim(conflicted, isActive: false))
        cleanup.keepStagedCopy(conflicted)
        func removes(_ transaction: UUID, _ location: ImportReplayCleanup.Location) -> Bool {
            cleanup.mayRemovePart(of: transaction, in: location, isActive: { false }, hasJournal: { false })
        }

        XCTAssertTrue(removes(abandoned, .incoming))
        XCTAssertTrue(removes(abandoned, .privateStaging))
        XCTAssertTrue(removes(installed, .privateStaging))
        XCTAssertFalse(removes(installed, .incoming))
        XCTAssertFalse(removes(conflicted, .privateStaging))
    }

    func testInstallLosingToAnotherImportKeepsTheJournalOwnedPart() {
        let name = UUID().uuidString + ".part"
        let privatePart = URL(fileURLWithPath: "/library/staging").appendingPathComponent(name)
        let incomingPart = URL(fileURLWithPath: "/library/incoming").appendingPathComponent(name)

        XCTAssertFalse(ImportReplayCleanup.mayRemoveVerifiedFile(privatePart, readFrom: privatePart))
        XCTAssertTrue(ImportReplayCleanup.mayRemoveVerifiedFile(privatePart, readFrom: incomingPart))
    }
}
