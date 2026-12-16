import Foundation
import ReaderCore
import XCTest

final class ImportReplayStepTests: XCTestCase {
    func testRestartAfterInstallIndexesOnlyOnceThenOnlyVerifies() {
        func decision(record: String?, installed: Bool) -> ImportReplayStep {
            ImportReplayStep(
                journalPath: "Library/book.txt", replacesMissing: false, recordPath: record,
                recordFileMissing: { !installed }, destinationExists: installed, candidateExists: { true }
            )
        }
        XCTAssertEqual(decision(record: nil, installed: false), .install)
        XCTAssertEqual(decision(record: nil, installed: true), .indexInstalled)
        XCTAssertEqual(decision(record: "Library/book.txt", installed: true), .checkInstalled)
    }

    func testLosingCBZRemainsAConflictAfterSecondReplay() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let incoming = root.appendingPathComponent("incoming")
        let staging = root.appendingPathComponent("staging")
        for directory in [incoming, staging, root.appendingPathComponent("Library")] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let id = UUID(), transaction = UUID()
        let loser = "Library/\(id.uuidString).cbz"
        let winner = "Library/\(id.uuidString).zip"
        var recordPath = loser
        let losingBytes = try XCTUnwrap(Data(base64Encoded:
            "UEsDBBQAAAAAAAAAIQCAq6xbQwAAAEMAAAAFAAAAMS5wbmeJUE5HDQoaCgAAAA1JSERSAAAAAQAAAAEIAAAAADp+m1UAAAAKSURBVHicY+ACAAAMAAtnOiucAAAAAElFTkSuQmCCUEsBAhQDFAAAAAAAAAAhAICrrFtDAAAAQwAAAAUAAAAAAAAAAAAAAIABAAAAADEucG5nUEsFBgAAAAABAAEAMwAAAGYAAAAAAA=="))
        let winningBytes = try XCTUnwrap(Data(base64Encoded:
            "UEsDBBQAAAAAAAAAIQDq2dgjQwAAAEMAAAAFAAAAMS5wbmeJUE5HDQoaCgAAAA1JSERSAAAAAQAAAAEIAAAAADp+m1UAAAAKSURBVHicYzgBAADKAMmZyl1+AAAAAElFTkSuQmCCUEsBAhQDFAAAAAAAAAAhAOrZ2CNDAAAAQwAAAAUAAAAAAAAAAAAAAIABAAAAADEucG5nUEsFBgAAAAABAAEAMwAAAGYAAAAAAA=="))
        let privatePart = staging.appendingPathComponent("\(transaction.uuidString).part")
        let incomingPart = incoming.appendingPathComponent("\(transaction.uuidString).part")
        let metadata = incoming.appendingPathComponent("\(transaction.uuidString).json")
        let winnerPart = staging.appendingPathComponent("\(UUID().uuidString).part")
        try losingBytes.write(to: privatePart)
        try winningBytes.write(to: winnerPart)
        let journal = try JSONSerialization.data(withJSONObject: [
            "transaction": transaction.uuidString, "bookID": id.uuidString, "replacesMissing": true,
            "originalFilename": "comic.cbz", "title": "comic", "extensionName": "cbz",
            "size": losingBytes.count, "sha256": "F4vOnfhNBSWoiX+Ra4fL6AOV5lCg117wJWS0228Cfos=",
            "addedAt": 0, "effectiveFormat": "comicArchive",
        ])
        try journal.write(to: metadata)

        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func exists(_ file: URL) -> Bool { files.fileExists(atPath: file.path) }
        func remove(_ file: URL) throws { if exists(file) { try files.removeItem(at: file) } }
        let destination = url(loser)
        func candidate() -> URL {
            exists(destination) ? destination : exists(privatePart) ? privatePart : incomingPart
        }
        func recordFileMissing() -> Bool { !exists(url(recordPath)) }
        var winnerInstalled = false
        var losses = 0

        // One replayImports pass over this journal, ending with the scanInventory it returns.
        func replay() throws -> LibraryInventory {
            var cleanup = ImportReplayCleanup()
            if exists(metadata), cleanup.claim(transaction, isActive: false) {
                let source = candidate()
                let step = ImportReplayStep(
                    journalPath: loser, replacesMissing: true, recordPath: recordPath,
                    recordFileMissing: recordFileMissing, destinationExists: exists(destination),
                    candidateExists: { exists(source) }
                )
                switch step {
                case .discard:
                    for file in [privatePart, incomingPart, metadata] { try remove(file) }
                case .conflict:
                    cleanup.keepStagedCopy(transaction)
                case .install:
                    XCTAssertEqual(try Data(contentsOf: source), losingBytes)
                    if !winnerInstalled {
                        XCTAssertTrue(recordFileMissing())
                        try files.moveItem(at: winnerPart, to: url(winner))
                        recordPath = winner
                        winnerInstalled = true
                    }
                    cleanup.keepStagedCopy(transaction)
                    XCTAssertFalse(recordFileMissing(), "install admission must refuse with alreadyPresent")
                    losses += 1
                    if ImportReplayCleanup.mayRemoveVerifiedFile(privatePart, readFrom: source) { try remove(privatePart) }
                    cleanup.keepStagedCopy(transaction)
                case .checkInstalled, .indexInstalled:
                    XCTFail("the CBZ destination was never installed")
                }
            }
            for (directory, location) in [(incoming, ImportReplayCleanup.Location.incoming), (staging, .privateStaging)] {
                for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where file.pathExtension == "part" {
                    let owner = try XCTUnwrap(UUID(uuidString: file.deletingPathExtension().lastPathComponent))
                    if cleanup.mayRemovePart(
                        of: owner, in: location, isActive: { false },
                        hasJournal: { exists(incoming.appendingPathComponent("\(owner.uuidString).json")) }
                    ) { try remove(file) }
                }
            }
            var conflicts = Set<UUID>()
            if exists(metadata) {
                let source = candidate()
                if exists(source), try Data(contentsOf: source) != losingBytes { conflicts.insert(id) }
                if ImportReplayStep.lostToInstalledReplacement(
                    journalPath: loser, replacesMissing: true, recordPath: recordPath,
                    recordFileMissing: recordFileMissing, candidateExists: { exists(candidate()) }
                ) { conflicts.insert(id) }
            }
            var inventory = LibraryInventory()
            inventory.showRecoveryConflicts(conflicts)
            return inventory
        }

        let first = try replay()
        XCTAssertTrue(winnerInstalled)
        XCTAssertEqual(losses, 1)
        XCTAssertEqual(try Data(contentsOf: privatePart), losingBytes)
        XCTAssertEqual(try Data(contentsOf: metadata), journal)
        XCTAssertTrue(first.recoveryConflicts.contains(id), "first scan lost conflict")
        let second = try replay()
        XCTAssertTrue(second.recoveryConflicts.contains(id), "second scan lost conflict")
        XCTAssertEqual(try? Data(contentsOf: privatePart), losingBytes, "second replay deleted private CBZ")
        XCTAssertEqual(try? Data(contentsOf: metadata), journal, "second replay deleted metadata")
        XCTAssertEqual(try Data(contentsOf: url(winner)), winningBytes)
    }

    func testLosingReplacementWithNoSurvivingCopyIsDiscardedNotKeptAsConflict() {
        let id = UUID().uuidString
        let lost = ImportReplayStep.lostToInstalledReplacement(
            journalPath: "Library/\(id).cbz", replacesMissing: true, recordPath: "Library/\(id).zip",
            recordFileMissing: { false }, candidateExists: { false }
        )
        let step = ImportReplayStep(
            journalPath: "Library/\(id).cbz", replacesMissing: true, recordPath: "Library/\(id).zip",
            recordFileMissing: { false }, destinationExists: false, candidateExists: { false }
        )

        XCTAssertFalse(lost)
        XCTAssertEqual(step, .discard)
    }

    func testReplacementCannotReinstallOrReindexAfterTheRecordWasDeleted() {
        func decision(installed: Bool) -> ImportReplayStep {
            ImportReplayStep(
                journalPath: "Library/book.cbz", replacesMissing: true, recordPath: nil,
                recordFileMissing: { true }, destinationExists: installed, candidateExists: { true }
            )
        }
        XCTAssertEqual(decision(installed: false), .discard)
        XCTAssertEqual(decision(installed: true), .checkInstalled)
    }

    func testReplacementAtAnotherPathCanInstallWhileTheRecordedFileIsStillMissing() {
        let journal = "Library/book.cbz"
        let record = "Library/book.zip"
        XCTAssertFalse(ImportReplayStep.lostToInstalledReplacement(
            journalPath: journal, replacesMissing: true, recordPath: record,
            recordFileMissing: { true }, candidateExists: { true }
        ))
        let step = ImportReplayStep(
            journalPath: journal, replacesMissing: true, recordPath: record,
            recordFileMissing: { true }, destinationExists: false, candidateExists: { true }
        )
        XCTAssertEqual(step, .install)
    }

    func testReplayPropagatesFileProbeErrorsDuringConflictAndInstallChecks() {
        enum ProbeError: Error, Equatable { case record, candidate }
        let journal = "Library/book.cbz"
        let record = "Library/book.zip"
        XCTAssertThrowsError(try ImportReplayStep(
            journalPath: journal, replacesMissing: true, recordPath: record,
            recordFileMissing: { throw ProbeError.record }, destinationExists: false, candidateExists: { true }
        )) { error in
            XCTAssertEqual(error as? ProbeError, .record)
        }
        XCTAssertThrowsError(try ImportReplayStep(
            journalPath: journal, replacesMissing: true, recordPath: record,
            recordFileMissing: { false }, destinationExists: true, candidateExists: { throw ProbeError.candidate }
        )) { error in
            XCTAssertEqual(error as? ProbeError, .candidate)
        }
        XCTAssertThrowsError(try ImportReplayStep(
            journalPath: journal, replacesMissing: true, recordPath: record,
            recordFileMissing: { true }, destinationExists: false, candidateExists: { throw ProbeError.candidate }
        )) { error in
            XCTAssertEqual(error as? ProbeError, .candidate)
        }
    }
}
