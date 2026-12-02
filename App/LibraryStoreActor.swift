import ArchiveKit
import Darwin
import Foundation
import OSLog
import ReaderCore
import SwiftData
import TextEngine

/// `Backups/<bookID>.bak` originals of TXT files converted to UTF-8, with their offset maps and
/// pending replacement journals. App-private (Application Support), outside the shared Documents.
enum TextConversionPaths {
    static func store(create: Bool) throws -> TextUTF8BackupStore {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
        let directory = support.appendingPathComponent("Backups", isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw FileImportError.invalidFile }
        if create { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return TextUTF8BackupStore(directory: directory)
    }
}

enum LibraryStoreError: LocalizedError {
    case unavailable, bookNotFound, duplicateID, emptyTitle
    /// A TXT file replacement (UTF-8 conversion or restore) is not recorded yet; the book is not
    /// read and no position is written until it is replayed or resolved.
    case textRecoveryPending

    var errorDescription: String? {
        Bundle.main.localizedString(forKey: wireDescription, value: wireDescription, table: nil)
    }

    var wireDescription: String {
        switch self {
        case .unavailable: return "서재 저장소를 열 수 없어요."
        case .bookNotFound: return "서재에 이 문서가 없어요."
        case .duplicateID: return "같은 서재 식별자가 이미 있어요."
        case .emptyTitle: return "책 제목을 입력해 주세요."
        case .textRecoveryPending:
            return "이 문서의 인코딩 변환을 마무리하지 못했어요. 보기 설정에서 다시 시도해 주세요. 원본 백업은 그대로 보관하고 있어요."
        }
    }
}

struct CatalogSnapshot: Sendable {
    let all: [ReadingSelection]
    let recent: [ReadingSelection]
    let folders: [BookFolder]
    let tags: [BookTag]
    let collections: [BookCollection]
}

enum LibraryOrganizationError: LocalizedError {
    case emptyName, missingItem, invalidFolderMove, vaultLocked, linkedCannotEnterVault, vaultTransferPending

    var errorDescription: String? {
        switch self {
        case .emptyName: return String(localized: "이름을 입력해 주세요.")
        case .missingItem: return String(localized: "이 항목을 서재에서 찾을 수 없어요.")
        case .invalidFolderMove: return String(localized: "폴더는 하위 폴더 안으로 옮길 수 없으며, 최대 5단계까지 만들 수 있어요.")
        case .vaultLocked: return String(localized: "비밀 서재를 먼저 열어 주세요.")
        case .linkedCannotEnterVault: return String(localized: "연결된 원본은 비밀 서재로 옮길 수 없어요. 파일을 복사 방식으로 가져와 주세요.")
        case .vaultTransferPending: return String(localized: "비밀 서재 이동을 마치지 못했어요. 앱을 다시 실행한 뒤 확인해 주세요.")
        }
    }
}

struct BookDeletionSummary: Sendable {
    let deletedCount: Int
    let remainingFiles: [String]
    let remainingCovers: [String]

    var hasRemainingCleanup: Bool {
        !remainingFiles.isEmpty || !remainingCovers.isEmpty
    }
}

struct BackupRestoreSummary: Sendable {
    var matched = 0
    var installed = 0
    var unmatched = 0
    var skippedFiles = 0
    var vaultConflicts = 0
    var positions = 0
    var bookmarks = 0
    var annotations = 0
    var skippedAnnotations = 0
    var folders = 0
    var tags = 0
    var collections = 0
    var unmatchedCollectionBooks = 0
    var readingStatsEntries = 0
    /// Backup book ID → local book ID, only for matches whose content was verified by digest.
    var restoredBookIDs: [UUID: UUID] = [:]
    /// Matched books (counted in `matched`) whose stored digest could not prove the same file:
    /// only fill-only metadata was restored, not their progress, bookmarks or annotations.
    var unverifiedPositions = 0
    /// Backup completions not restored because their book had no verified match.
    var skippedCompletions = 0
    var vaultConflictBookIDs: Set<UUID> = []
    /// Backup annotations skipped because the local copy with the same ID belongs to another book.
    var annotationConflicts = 0
    /// TXT books found in the backup whose file replacement is not recorded yet: their encoding,
    /// positions, bookmarks and text annotations were not restored, and they are not in `matched`.
    var textRecoveryPending = 0
}

@ModelActor
actor LibraryStoreActor {
    private static let logger = Logger(subsystem: "com.local.textview", category: "storage")
    /// Import transactions whose replay failed; keeps the warning visible across refreshes.
    private var failedReplays = Set<UUID>()
    private var onBookOpened: (@Sendable (UUID) -> Void)?
    /// iCloud sync bookkeeping while a sync session runs (see the iCloud sync extension below).
    private var cloudSync: CloudSyncTracking?
    /// Set while fetched iCloud records are applied, so their save is not reported as a local change.
    private var applyingCloudRecords = false

    func initialCatalog(onBookOpened handler: @escaping @Sendable (UUID) -> Void) throws -> CatalogSnapshot {
        onBookOpened = handler
        return try catalogSnapshot()
    }

    func prepareOpening() async throws -> (LibraryInventory, Bool) {
        let publicationReady: Bool
        do {
            try reconcileBackupPublications()
            publicationReady = true
        } catch {
            publicationReady = false
            Self.logger.error("Backup publication cleanup will retry on the next activation or unlock.")
        }
        do { try reconcileVaultTransfers() } catch {
            Self.logger.error("Vault transfer recovery will retry on the next library open.")
        }
        try repairMismatchedVaultFlags()
        // Files of books deleted before an interruption, before inventory could offer them as orphans.
        reconcileDeletionCleanup()
        let initialInventory: LibraryInventory
        if publicationReady {
            initialInventory = try await reconcileImports(backupPublicationsReconciled: true)
        } else {
            var pending = LibraryInventory()
            pending.unfinishedImports = true
            initialInventory = pending
        }
        // An interrupted TXT conversion or restore is finished before any reader opens.
        reconcileTextReplacements()
        return (initialInventory, publicationReady)
    }

    func bookFormat(_ id: UUID, mode: BookStorageMode = .copied) throws -> BookFormat {
        let book = try require(id)
        guard book.storageMode == mode, !book.isSecretVault else { throw FileImportError.invalidFile }
        return book.format
    }

    func commitImport(_ journal: ImportJournal, verified: ImportContentValidator.VerifiedContent) throws -> Book {
        try Task.checkCancellation()
        let staging = try LibraryPaths.privateStaging(create: false)
        let conflict = FileImportError.recoveryConflict(journal.bookID)
        guard verified.file.standardizedFileURL == journal.part(in: staging).standardizedFileURL,
              journal.matches(verified) else {
            throw conflict
        }
        return try installStaged(journal, verified: verified, rollBackToStagedOnSaveFailure: true)
    }

    private static func moveExclusive(_ source: URL, to destination: URL, conflict: Error) throws {
        let sameVolume = (try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject) ==
            (try? destination.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject)
        if sameVolume, Darwin.renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
            return
        }
        if sameVolume, errno != EXDEV, errno != ENOTSUP {
            if errno == EEXIST { throw conflict }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            throw conflict
        } catch {
            // A move across volumes or containers (e.g. LiveContainer external data storage) can be
            // refused outright; copy instead, then drop the staged original.
            guard try !LibraryPaths.itemExists(destination) else { throw conflict }
            do {
                try FileManager.default.copyItem(at: source, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            try? FileManager.default.removeItem(at: source)
        }
    }

    private func installStaged(
        _ journal: ImportJournal, verified: ImportContentValidator.VerifiedContent,
        rollBackToStagedOnSaveFailure: Bool
    ) throws -> Book {
        let conflict = FileImportError.recoveryConflict(journal.bookID)
        let existing = try lookup(journal.bookID)
        if let existing {
            guard existing.storageMode == .copied, !existing.isSecretVault else { throw conflict }
            guard journal.replacesMissing else { throw LibraryStoreError.duplicateID }
            // The record's format decides which viewer and progress rules apply; it never changes.
            guard existing.format == journal.book.format else {
                throw FileImportError.formatMismatch(expected: existing.format)
            }
            guard try storedFileSize(existing.snapshot) == nil else {
                throw FileImportError.alreadyPresent
            }
        } else if journal.replacesMissing {
            throw LibraryStoreError.bookNotFound
        }
        let destination = try BookFileAccess.managedURL(for: journal.book)
        let result: Book
        var coordinationError: NSError?
        var outcome: Result<Book, Error>?
        func install(_ staged: URL, _ target: URL) {
            outcome = Result {
                try Task.checkCancellation()
                guard LibraryPaths.isSameLocation(staged, verified.file),
                      LibraryPaths.isSameLocation(target, destination),
                      try FileIdentity(of: staged) == verified.identity,
                      try !LibraryPaths.itemExists(target) else {
                    throw conflict
                }
                try Self.moveExclusive(staged, to: target, conflict: conflict)
                do {
                    return try indexImport(journal.book, replacing: existing)
                } catch {
                    // Fresh imports clean up their staging copy; interrupted replays leave the
                    // destination file intact so the retained journal can verify and retry later.
                    if rollBackToStagedOnSaveFailure {
                        guard let moved = try? FileIdentity(of: target),
                              moved.matchesAfterRename(verified.identity) else { throw conflict }
                        do {
                            try FileManager.default.moveItem(at: target, to: staged)
                        } catch {
                            throw conflict
                        }
                    }
                    throw error
                }
            }
        }
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: verified.file, options: .forMoving,
            writingItemAt: destination, options: .forReplacing, error: &coordinationError
        ) { staged, target in
            install(staged, target)
        }
        if outcome == nil, let coordinationError {
            // Both files are app-private; when the coordinator itself refuses, install uncoordinated.
            Self.logger.error("Install coordination failed (\(coordinationError.domain, privacy: .public) \(coordinationError.code)); installing directly.")
            install(verified.file, destination)
        }
        if let outcome { result = try outcome.get() }
        else { throw conflict }
        if result.format == .epub { CoverStore.replace(for: result.id, jpeg: verified.coverJPEG) }
        journal.discard()
        return result
    }

    // Runs before LibrarySession exposes this writer.
    func reconcileImports(backupPublicationsReconciled: Bool = false) async throws -> LibraryInventory {
        if !backupPublicationsReconciled { try reconcileBackupPublications() }
        let incoming = try LibraryPaths.incoming(create: true)
        let staging = try LibraryPaths.privateStaging(create: true)
        let stagedEntries = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        let entries = try FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil)
        var journaledTransactions = Set<UUID>()
        var usedStaging = Set<UUID>()
        var unfinished = false
        for file in entries {
            guard let transaction = ImportJournal.transaction(at: file, extensionName: "json") else { continue }
            journaledTransactions.insert(transaction)
            do {
                let journal = try ImportJournal.read(file, transaction: transaction)
                let destination = try BookFileAccess.managedURL(for: journal.book)
                guard journal.sha256 != nil else { throw FileImportError.recoveryConflict(journal.bookID) }
                let existing = try lookup(journal.bookID)
                if let existing, existing.isSecretVault || existing.storageMode == .linked {
                    throw FileImportError.recoveryConflict(journal.bookID)
                }
                if let existing, journal.replacesMissing, existing.format != journal.book.format {
                    // Written before formats were checked; it can never be indexed, so roll it back.
                    if try LibraryPaths.itemExists(destination) {
                        let verified = try await ImportContentValidator.offWriter {
                            try journal.verifiedIdentity(at: destination)
                        }
                        try withVerifiedIdentity(at: destination, expected: verified, bookID: journal.bookID, access: .delete) {
                            try FileManager.default.removeItem(at: $0)
                        }
                    }
                    journal.discard()
                    failedReplays.remove(transaction)
                    Self.logger.error("Discarded an interrupted import whose format differs from its record.")
                    continue
                }
                let needsIndex: Bool
                if let existing {
                    if !journal.replacesMissing {
                        needsIndex = false
                    } else if existing.relativePath == journal.book.relativePath {
                        needsIndex = true
                    } else {
                        needsIndex = try storedFileSize(existing.snapshot) == nil
                    }
                } else {
                    needsIndex = !journal.replacesMissing
                }
                let destinationExists = try LibraryPaths.itemExists(destination)
                let candidate = try journal.candidate(destination: destination, incoming: incoming, staging: staging)
                if !destinationExists {
                    guard needsIndex, try LibraryPaths.itemExists(candidate) else {
                        journal.discard()
                        continue
                    }
                }
                if !needsIndex {
                    let destinationIdentity = try await ImportContentValidator.offWriter {
                        try journal.verifiedIdentity(at: destination)
                    }
                    try withVerifiedIdentity(at: destination, expected: destinationIdentity, bookID: journal.bookID) { file in
                        _ = file
                        }
                        if journal.book.format == .epub,
                   existing?.format == .epub, existing?.relativePath == journal.book.relativePath {
                        // Covers are not journaled. Rebuild off the writer so opening the EPUB never blocks writes.
                        let verifiedCover = try await ImportContentValidator.offWriter {
                            try CoordinatedFileRead.read(destination) { file, _ in
                            guard file.standardizedFileURL == destination.standardizedFileURL,
                                  try FileIdentity(of: file) == destinationIdentity else {
                                throw FileImportError.recoveryConflict(journal.bookID)
                            }
                            let package = try? EPUBParser.open(fileURL: file)
                            return package.flatMap { CoverStore.makeJPEG(from: $0) }
                            }
                        }
                        CoverStore.replace(for: journal.bookID, jpeg: verifiedCover)
                        }
                } else if destinationExists {
                    let verified = try await RecoveryContentCheck.snapshot(
                        destination, for: journal.book, expectedDigest: journal.sha256
                    )
                    defer { verified.discard() }
                    try Task.checkCancellation()
                    try commitSnapshot(verified, indexing: journal.book, replacing: existing, journal: journal)
                } else {
                    let verified = try await Self.verifyReplay(journal, at: candidate, staging: staging)
                    usedStaging.insert(transaction)
                    try Task.checkCancellation()
                    do {
                        _ = try installStaged(journal, verified: verified, rollBackToStagedOnSaveFailure: false)
                    } catch FileImportError.alreadyPresent, FileImportError.formatMismatch,
                            LibraryStoreError.duplicateID, LibraryStoreError.bookNotFound {
                        ImportJournal.removeRegularFile(verified.file)
                        throw FileImportError.recoveryConflict(journal.bookID)
                    }
                }
                journal.discard()
                failedReplays.remove(transaction)
            } catch FileImportError.recoveryConflict {
                // Inventory inspects the retained journal before offering manual recovery.
                usedStaging.insert(transaction)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Leave a failed transaction in place; storage may be writable on a later launch.
                unfinished = true
                failedReplays.insert(transaction)
                usedStaging.insert(transaction)
                Self.logger.error("Interrupted import could not reconcile: \(String(describing: error), privacy: .private)")
            }
        }
        for file in entries {
            if let transaction = ImportJournal.transaction(at: file, extensionName: "part"),
               !journaledTransactions.contains(transaction) {
                ImportJournal.removeRegularFile(file)
            }
        }
        for file in stagedEntries {
            guard let transaction = ImportJournal.transaction(at: file, extensionName: "part") else { continue }
            if !usedStaging.contains(transaction) || !journaledTransactions.contains(transaction) {
                ImportJournal.removeRegularFile(file)
            }
        }
        var result = try await inventory(pruneCovers: true)
        result.unfinishedImports = result.unfinishedImports || unfinished
        return result
    }

    private static func verifyReplay(
        _ journal: ImportJournal, at candidate: URL, staging: URL
    ) async throws -> ImportContentValidator.VerifiedContent {
        try await ImportContentValidator.offWriter {
            let conflict = FileImportError.recoveryConflict(journal.bookID)
            guard let digest = journal.sha256 else { throw conflict }
            let privatePart = journal.part(in: staging)
            var copied = false
            defer { if copied { ImportJournal.removeRegularFile(privatePart) } }
            if candidate.standardizedFileURL != privatePart.standardizedFileURL {
                try CoordinatedFileRead.read(candidate) { input, _ in
                    try Task.checkCancellation()
                    guard input.standardizedFileURL == candidate.standardizedFileURL,
                          let identity = try FileIdentity(of: input), identity.size == journal.size else {
                        throw conflict
                    }
                    try StagingCopy.copy(input, to: privatePart, reportedSize: identity.size, format: journal.book.format)
                    copied = true
                    guard try FileIdentity(of: input) == identity else { throw conflict }
                }
            }
            let content = try ImportContentValidator.verifyStaged(
                privatePart, format: journal.book.format, expectedDigest: digest, changed: conflict
            )
            guard journal.matches(content) else { throw conflict }
            copied = false
            return content
        }
    }

    func inventory(pruneCovers: Bool = false) async throws -> LibraryInventory {
        try reconcileBackupPublications()
        // A deleted book's file is never offered back as an orphan: every journaled ID is fenced, and
        // while any journal is unreadable no file is (the public folder can hold either tier's files).
        let deletion = reconcileDeletionCleanup()
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>()).map(\.snapshot)
        let ids = Set(books.map(\.id))
        if pruneCovers { CoverStore.removeOrphans(keeping: ids) }
        let paths = Set(books.map(\.relativePath))
        var result = LibraryInventory()
        let incoming = try LibraryPaths.incoming(create: true)
        let staging = try LibraryPaths.privateStaging(create: true)
        let pending = try pendingJournals(in: incoming)
        // Forget failures whose journals are gone (replayed or recovered manually).
        failedReplays.formIntersection(pending.journals.map(\.transaction))
        result.unfinishedImports = pending.hasUnreadable || !failedReplays.isEmpty
        let journalsByBook = Dictionary(grouping: pending.journals, by: \.bookID)
        let journals = pending.journals
        var conflicts = try await ImportContentValidator.offWriter {
            var found = Set<UUID>()
            for journal in journals {
                do {
                    guard journal.sha256 != nil else { throw FileImportError.recoveryConflict(journal.bookID) }
                    let destination = try BookFileAccess.managedURL(for: journal.book)
                    let candidate = try journal.candidate(destination: destination, incoming: incoming, staging: staging)
                    guard try LibraryPaths.itemExists(candidate) else { continue }
                    _ = try CoordinatedFileRead.read(candidate) { input, _ in
                        guard input.standardizedFileURL == candidate.standardizedFileURL else {
                            throw FileImportError.recoveryConflict(journal.bookID)
                        }
                        return try journal.verifiedIdentity(at: input)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    found.insert(journal.bookID)
                }
            }
            return found
        }
        try Task.checkCancellation()
        let directory = try LibraryPaths.directory(create: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        var regularFilesByName: [String: (url: URL, size: UInt64)] = [:]
        regularFilesByName.reserveCapacity(files.count)
        for file in files {
            let name = file.lastPathComponent
            guard name != CoverStore.directoryName else { continue }
            do {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
                    continue
                }
                regularFilesByName[name] = (file, UInt64(clamping: size))
            } catch let error as NSError where LibraryPaths.isMissing(error) {
                continue
            }
        }
        for book in books where book.storageMode == .copied && !book.isSecretVault {
            if !Self.hasPresentRegularFile(for: book, in: regularFilesByName) {
                result.missing.insert(book.id)
            }
        }
        for (name, entry) in regularFilesByName {
            let file = entry.url
            let extensionName = file.pathExtension
            let path = "Library/\(name)"
            guard let format = BookFormat(importableExtension: extensionName),
                  let id = ImportJournal.transaction(at: file, extensionName: extensionName),
                  !paths.contains(path), !ids.contains(id) || result.missing.contains(id),
                  !deletion.fenced.contains(id), entry.size > 0 else { continue }
            if let journals = journalsByBook[id], journals.contains(where: { $0.book.relativePath != path }) {
                conflicts.insert(id)
                continue
            }
            guard !pending.hasUnreadable, !deletion.hasUnknownPending else { continue }
            result.orphans.append(Book(id: id, title: name, format: format, relativePath: path, fileSizeBytes: entry.size))
        }
        result.orphans.sort { $0.relativePath < $1.relativePath }
        result.showRecoveryConflicts(conflicts)
        return result
    }

    private static func hasPresentRegularFile(
        for book: Book, in files: [String: (url: URL, size: UInt64)]
    ) -> Bool {
        guard book.relativePath.hasPrefix("Library/") else {
            Self.logger.error("A library row has an invalid file path; it is shown as missing.")
            return false
        }
        let name = String(book.relativePath.dropFirst("Library/".count))
        let extensionName = (name as NSString).pathExtension
        guard book.format.acceptsStoredExtension(extensionName),
              name == "\(book.id.uuidString).\(extensionName)",
              book.relativePath == "Library/\(name)" else {
            Self.logger.error("A library row has an invalid file path; it is shown as missing.")
            return false
        }
        return files[name] != nil
    }

    /// `verified` comes from `RecoveryContentCheck.verify`, run off this actor beforehand.
    func recover(_ book: Book, verified: RecoveryContentCheck.VerifiedFile) throws {
        try Task.checkCancellation()
        let pending = try pendingJournals(in: LibraryPaths.incoming(create: false))
        let journals = pending.journals.filter { $0.bookID == book.id }
        let destination = try BookFileAccess.managedURL(for: book)
        let conflict = FileImportError.recoveryConflict(book.id)
        guard destination == verified.original, !pending.hasUnreadable,
              journals.allSatisfy({ $0.book.relativePath == book.relativePath && $0.matches(verified.content) }) else {
            throw conflict
        }
        let existing = try lookup(book.id)
        let current = journals.first?.book ?? book
        if let existing {
            guard existing.format == current.format else {
                throw FileImportError.formatMismatch(expected: existing.format)
            }
            if try storedFileSize(existing.snapshot) != nil { throw FileImportError.alreadyPresent }
        }
        var indexed = current
        indexed.fileSizeBytes = verified.content.identity.size
        try commitSnapshot(verified, indexing: indexed, replacing: existing, journal: nil)
        for journal in journals { journal.discard() }
    }

    private func pendingJournals(in incoming: URL) throws -> (journals: [ImportJournal], hasUnreadable: Bool) {
        let entries = try FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil)
        var journals: [ImportJournal] = []
        var hasUnreadable = false
        for file in entries {
            guard let transaction = ImportJournal.transaction(at: file, extensionName: "json") else { continue }
            do {
                journals.append(try ImportJournal.read(file, transaction: transaction))
            } catch {
                hasUnreadable = true
            }
        }
        return (journals, hasUnreadable)
    }

    private enum VerifiedAccess { case read, delete, replace }

    private func commitSnapshot(
        _ verified: RecoveryContentCheck.VerifiedFile, indexing book: Book, replacing existing: BookRecord?,
        journal: ImportJournal?
    ) throws {
        let destination = verified.original
        let conflict = FileImportError.recoveryConflict(book.id)
        let staging = try LibraryPaths.privateStaging(create: false)
        guard verified.content.file.deletingLastPathComponent().standardizedFileURL == staging.standardizedFileURL else {
            throw conflict
        }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        coordinator.coordinate(
            writingItemAt: verified.content.file, options: .forMoving,
            writingItemAt: destination, options: .forReplacing, error: &coordinationError
        ) { staged, original in
            outcome = Result {
                try Task.checkCancellation()
                guard staged.standardizedFileURL == verified.content.file.standardizedFileURL,
                      original.standardizedFileURL == destination.standardizedFileURL,
                      try FileIdentity(of: original) == verified.originalIdentity,
                      try FileIdentity(of: staged) == verified.content.identity else { throw conflict }
                do {
                    try FileManager.default.replaceItem(
                        at: original, withItemAt: staged, backupItemName: nil, options: [],
                        resultingItemURL: nil
                    )
                } catch {
                    if (try? LibraryPaths.itemExists(staged)) == true {
                        throw error
                    }
                    throw conflict
                }
                do {
                    _ = try indexImport(book, replacing: existing)
                } catch {
                    // If saving fails and the staged file is gone, the original path stays
                    // recoverable; with a journal, keep the file there so replay can retry.
                    if journal == nil {
                        _ = try? FileManager.default.moveItem(at: original, to: staged)
                    }
                    throw error
                }
            }
        }
        if let outcome { try outcome.get() }
        else if let coordinationError { throw coordinationError }
        else { throw conflict }
        if book.format == .epub { CoverStore.replace(for: book.id, jpeg: verified.content.coverJPEG) }
    }

    private func withVerifiedIdentity<T>(
        at file: URL, expected: FileIdentity, bookID: UUID, access: VerifiedAccess = .read,
        _ operation: (URL) throws -> T
    ) throws -> T {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        func checkAndAct(_ coordinatedURL: URL) {
            outcome = Result {
                // A moved item cannot back the record's original relative path.
                guard coordinatedURL.standardizedFileURL.path == file.standardizedFileURL.path,
                      try FileIdentity(of: coordinatedURL) == expected else {
                    throw FileImportError.recoveryConflict(bookID)
                }
                return try operation(coordinatedURL)
            }
        }
        switch access {
        case .read:
            coordinator.coordinate(readingItemAt: file, options: [], error: &coordinationError, byAccessor: checkAndAct)
        case .delete:
            coordinator.coordinate(writingItemAt: file, options: .forDeleting, error: &coordinationError, byAccessor: checkAndAct)
        case .replace:
            coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError, byAccessor: checkAndAct)
        }
        if let outcome { return try outcome.get() }
        if let coordinationError { throw coordinationError }
        throw FileImportError.recoveryConflict(bookID)
    }

    private func indexImport(_ incoming: Book, replacing existing: BookRecord?) throws -> Book {
        if let existing {
            existing.relativePath = incoming.relativePath
            existing.fileSizeBytes = Int64(clamping: incoming.fileSizeBytes)
            existing.contentSHA256 = incoming.contentSHA256
            if let progress = existing.progress { setProgress(progress, on: existing) }
            try save()
            return existing.snapshot
        }
        modelContext.insert(BookRecord(incoming))
        try save()
        return incoming
    }

    func markOpened(_ id: UUID, fileSize: UInt64, at date: Date) throws {
        try requireRecordedTextFile(id)
        let book = try require(id)
        book.fileSizeBytes = Int64(clamping: fileSize)
        book.lastOpenedAt = max(book.lastOpenedAt ?? date, date)
        try save()
        onBookOpened?(id)
    }

    /// Books recorded with this format and file size; the caller confirms a match by content digest.
    func duplicateCandidates(size: UInt64, format: BookFormat, mode: BookStorageMode) throws -> [Book] {
        let target = Int64(clamping: size)
        let formatRaw = format.rawValue
        let modeRaw = mode.rawValue
        // Filtered in the store so an import never materializes the whole catalog.
        let descriptor = FetchDescriptor<BookRecord>(
            predicate: #Predicate {
                $0.fileSizeBytes == target && $0.formatRaw == formatRaw &&
                    $0.storageModeRaw == modeRaw && $0.isSecretVault == false
            }
        )
        return try modelContext.fetch(descriptor).map(\.snapshot)
    }

    /// Revalidates a dedup match at the moment the import is answered with it. Deletes and vault
    /// moves are not serialized with imports, so the row is re-read here, in one actor turn, and must
    /// still be the same public book, and its file the one that was hashed (`identity`): the managed
    /// copy for a copied book; for a linked book the row must still hold `bookmarkData` and the
    /// resolved original (`fileURL`, whose scope the caller holds open) must be unchanged. Nil means
    /// the match went stale and the import decides again.
    func confirmDuplicate(_ matched: Book, identity: FileIdentity, fileURL: URL, bookmarkData: Data?) throws -> Book? {
        try Task.checkCancellation()
        let record = try lookup(matched.id)
        let current = record?.snapshot
        guard ImportDuplicateRevalidation.stillMatches(current: current, matched: matched), let record, let current
        else { return nil }
        let linked = current.storageMode == .linked
        let url: URL?
        if linked { url = fileURL } else { url = try? BookFileAccess.managedURL(for: current) }
        let now = url.flatMap { try? FileIdentity(of: $0) }
        guard ImportDuplicateRevalidation.isSameFile(
            hashed: identity, current: now, linked: linked,
            hashedBookmark: bookmarkData, currentBookmark: record.linkedBookmarkData
        ) else { return nil }
        return current
    }

    func readingSelection(_ id: UUID) throws -> ReadingSelection {
        let book = try recordedProgressBook(id, replayingReplacement: true)
        return ReadingSelection(book: book.snapshot, progress: book.progress)
    }

    func recordedProgressBook(_ id: UUID, replayingReplacement: Bool) throws -> BookRecord {
        let book = try lookup(id)
        if let backups = pendingTextReplacement(id) {
            guard replayingReplacement, let journal = backups.journal(bookID: id.uuidString) else {
                throw LibraryStoreError.textRecoveryPending
            }
            reconcile(journal, backups: backups) { book }
            try requireRecordedTextFile(id)
        }
        guard let book else { throw LibraryStoreError.bookNotFound }
        return book
    }

    private func pendingTextReplacement(_ id: UUID) -> TextUTF8BackupStore? {
        guard let backups = try? TextConversionPaths.store(create: false), backups.hasJournal(bookID: id.uuidString)
        else { return nil }
        return backups
    }

    /// Throws while a TXT replacement of the book is journaled but not recorded: its offsets
    /// belong to neither file for sure.
    private func requireRecordedTextFile(_ id: UUID) throws {
        if pendingTextReplacement(id) != nil { throw LibraryStoreError.textRecoveryPending }
    }

    func updateProgress(_ progress: ReadingProgress, checkingCompletion: Bool) throws -> Date? {
        try Task.checkCancellation()
        let book = try recordedProgressBook(progress.bookID, replayingReplacement: checkingCompletion)
        return try updateProgress(progress, on: book, checkingCompletion: checkingCompletion)
    }

    func updateProgress(_ progress: ReadingProgress, on book: BookRecord, checkingCompletion: Bool) throws -> Date? {
        try Task.checkCancellation()
        if let stored = book.progressUpdatedAt, stored > progress.updatedAt { return nil }
        let size = UInt64(clamping: book.fileSizeBytes)
        let format = book.format
        let previous = book.progress
        let valid = progress.validated(format: format, fileSize: size)
        guard previous?.hasSameReadingPosition(as: valid) != true else { return nil }
        // Only a clean context makes this save exclusively a change to the three position fields.
        let onlyProgress = cloudSync != nil && !modelContext.hasChanges
        setValidatedProgress(valid, on: book)
        try save(progressOnly: onlyProgress ? book : nil)
        RemoteProgressSyncService.didSave(valid, isSecretVault: book.isSecretVault, store: self)
        guard checkingCompletion, previous?.updatedAt != valid.updatedAt,
              valid.isFinished(format: format, fileSize: size), previous?.isFinished(format: format, fileSize: size) != true
        else { return nil }
        return valid.updatedAt
    }

    func setEncoding(_ encodingID: String?, for id: UUID) throws {
        try Task.checkCancellation()
        try requireRecordedTextFile(id)
        let book = try require(id)
        book.preferredEncodingID = encodingID
        try save()
    }

    // MARK: TXT UTF-8 conversion

    /// Where a TXT book stands with UTF-8 conversion, for the reader's encoding section.
    enum TextConversionState: Sendable, Equatable {
        case none
        /// A conversion is recorded and its verified original is kept: it can be restored.
        case committed
        /// A replacement is journaled but not recorded; the book stays closed until it is replayed.
        case unresolved
    }

    func textConversionState(for id: UUID) -> TextConversionState {
        guard let backups = try? TextConversionPaths.store(create: false) else { return .none }
        let key = id.uuidString
        if backups.hasJournal(bookID: key) { return .unresolved }
        guard !backups.isPreparing(bookID: key), backups.hasBackup(bookID: key),
              let info = try? backups.info(bookID: key), let book = try? lookup(id),
              book.contentSHA256 == info.utf8SHA256, UInt64(clamping: book.fileSizeBytes) == info.utf8ByteCount else {
            return .none
        }
        return .committed
    }

    /// Replaces a TXT book's file with its prepared UTF-8 conversion (the original stays as the
    /// backup) and moves the record, progress, bookmarks and annotations onto the new bytes.
    /// `identity` is the file the conversion was read from; any other file is left alone. Bytes
    /// that are already identical only change the recorded encoding.
    @discardableResult
    func commitTextConversion(_ prepared: TextUTF8PreparedConversion, replacing identity: FileIdentity) throws -> Book {
        let info = prepared.info
        let backups = try TextConversionPaths.store(create: true)
        guard let remapper = prepared.remapper else {
            return try recordIdenticalConversion(info, expected: identity)
        }
        let journal = TextConversionJournal(
            kind: .convert, bookID: info.bookID, transactionID: UUID(), fromByteCount: info.sourceByteCount,
            fromSHA256: info.sourceSHA256, toByteCount: info.utf8ByteCount, toSHA256: info.utf8SHA256,
            toEncodingID: TextEncodingKind.utf8.rawValue
        )
        return try replaceTextFile(
            journal: journal, expected: identity, backups: backups,
            replace: { try TextUTF8Converter.commit(prepared, replacing: $0, transactionID: journal.transactionID) },
            remap: { try remapper.utf8Offsets(forSourceOffsets: $0) },
            abandon: { try TextUTF8Converter.discard(prepared, store: backups) }
        )
    }

    /// The UTF-8 bytes are the file's own: no file or position changes, one save of the encoding.
    private func recordIdenticalConversion(_ info: TextUTF8BackupInfo, expected: FileIdentity) throws -> Book {
        guard let id = UUID(uuidString: info.bookID) else { throw LibraryStoreError.bookNotFound }
        try requireRecordedTextFile(id)
        let book = try require(id)
        guard book.format == .plainText, UInt64(clamping: book.fileSizeBytes) == info.sourceByteCount else {
            throw FileImportError.recoveryConflict(id)
        }
        let file = try BookFileAccess.managedURL(for: book.snapshot)
        try withVerifiedIdentity(at: file, expected: expected, bookID: id) {
            try TextUTF8Converter.verifyContent(of: $0, byteCount: info.sourceByteCount, sha256: info.sourceSHA256)
        }
        book.preferredEncodingID = TextEncodingKind.utf8.rawValue
        book.contentSHA256 = info.utf8SHA256
        try save()
        TextPaginationDiskCache.shared.removeAll(documentID: info.bookID)
        return book.snapshot
    }

    /// Puts a converted book's original back and moves positions back into its byte offsets; the
    /// backup is removed once the record describes the original again, before the journal.
    @discardableResult
    func commitTextRestore(_ prepared: TextUTF8PreparedRestore, replacing identity: FileIdentity) throws -> Book {
        let info = prepared.info
        let backups = try TextConversionPaths.store(create: false)
        let journal = TextConversionJournal(
            kind: .restore, bookID: info.bookID, transactionID: UUID(), fromByteCount: info.utf8ByteCount,
            fromSHA256: info.utf8SHA256, toByteCount: info.sourceByteCount, toSHA256: info.sourceSHA256,
            toEncodingID: info.originalPreferredEncodingID
        )
        return try replaceTextFile(
            journal: journal, expected: identity, backups: backups,
            replace: { try TextUTF8Converter.commit(prepared, replacing: $0, transactionID: journal.transactionID) },
            remap: { try prepared.remapper.sourceOffsets(forUTF8Offsets: $0) },
            abandon: { try backups.removeRestoreCopy(bookID: info.bookID) }
        )
    }

    /// Journal, coordinated verified replace, record update in one save, cleanup with the journal
    /// last. A failure before the rename changes nothing (and `abandon` drops the attempt's files;
    /// when it cannot, the journal stays and its `abandon` replay retries); after the rename, a
    /// failed save or cleanup throws `textRecoveryPending` and keeps the journal, which the next
    /// `readingSelection` or launch replays. Until then the book is not read and no position is
    /// written.
    private func replaceTextFile(
        journal proposed: TextConversionJournal, expected: FileIdentity, backups: TextUTF8BackupStore,
        replace: (URL) throws -> Void, remap: ([UInt64]) throws -> [UInt64], abandon: () throws -> Void
    ) throws -> Book {
        guard let id = UUID(uuidString: proposed.bookID) else {
            Self.abandonUnjournaled(abandon)
            throw LibraryStoreError.bookNotFound
        }
        let book: BookRecord
        let plan: TextRemapPlan
        let file: URL
        let journal: TextConversionJournal
        do {
            try Task.checkCancellation()
            try requireRecordedTextFile(id)
            book = try require(id)
            guard book.format == .plainText, UInt64(clamping: book.fileSizeBytes) == proposed.fromByteCount,
                  proposed.kind == .convert || book.contentSHA256 == proposed.fromSHA256 else {
                throw FileImportError.recoveryConflict(id)
            }
            file = try BookFileAccess.managedURL(for: book.snapshot)
            // The destination is recorded so the staging file can be removed even once the row is gone.
            journal = proposed.replacing(fileNamed: file.lastPathComponent)
            guard let destination = journal.destinationURL(in: try LibraryPaths.directory(create: false)),
                  LibraryPaths.isSameLocation(destination, file) else {
                throw FileImportError.recoveryConflict(id)
            }
            // Remap before touching anything, so an unreadable map changes nothing.
            plan = try remapPlan(for: book, remap: remap)
        } catch {
            Self.abandonUnjournaled(abandon)
            throw error
        }
        do {
            try backups.writeJournal(journal)
        } catch {
            // An atomic write that failed left no journal.
            Self.abandonUnjournaled(abandon)
            throw error
        }
        // A conversion's preparation marker stays until `finish`: the journal now accounts for
        // the backup, and only a recorded replacement may keep it.
        do {
            // `replace` stages and checks the replacement, then the live bytes and identity, and
            // throws only before its rename.
            try withVerifiedIdentity(at: file, expected: expected, bookID: id, access: .replace) { try replace($0) }
        } catch {
            do {
                // Every file of the attempt goes before the journal; any failure keeps the journal,
                // which resolves as `abandon` (the file is still the original) and retries this.
                try abandon()
                try TextUTF8Converter.removeStaging(for: file, transactionID: journal.transactionID)
                try backups.removeJournal(bookID: journal.bookID)
            } catch {
                Self.logger.error("An abandoned TXT replacement could not be cleaned up: \(String(describing: error), privacy: .private)")
            }
            throw error
        }
        do {
            try apply(plan, journal: journal, to: book)
        } catch {
            Self.logger.error("A replaced TXT file could not be recorded: \(String(describing: error), privacy: .private)")
            throw LibraryStoreError.textRecoveryPending
        }
        do {
            try finish(journal, file: file, backups: backups)
        } catch {
            Self.logger.error("A recorded TXT replacement could not be cleaned up: \(String(describing: error), privacy: .private)")
            throw LibraryStoreError.textRecoveryPending
        }
        return book.snapshot
    }

    /// Drops an attempt before any journal exists. A file left behind is a conversion's (its
    /// preparation marker stays and launch drops it) or a restore copy (launch removes restore
    /// copies without a journal).
    private static func abandonUnjournaled(_ abandon: () throws -> Void) {
        do {
            try abandon()
        } catch {
            logger.error("An unjournaled TXT replacement attempt could not be cleaned up; launch retries it.")
        }
    }

    /// Cleanup after the record describes the replaced file: the staging file, the working copies
    /// (a conversion's candidate, a restore copy), a restore's backup, the preparation marker and
    /// stale page indexes, with the journal last. Any failure throws and keeps the journal, whose
    /// replay (`alreadyApplied`) is only this cleanup.
    private func finish(_ journal: TextConversionJournal, file: URL, backups: TextUTF8BackupStore) throws {
        try TextUTF8Converter.removeStaging(for: file, transactionID: journal.transactionID)
        if journal.kind == .restore {
            try backups.removeBackup(bookID: journal.bookID)
        } else {
            try backups.removePreparedCopies(bookID: journal.bookID)
        }
        try backups.clearPreparing(bookID: journal.bookID)
        TextPaginationDiskCache.shared.removeAll(documentID: journal.bookID)
        try backups.removeJournal(bookID: journal.bookID)
    }

    private struct TextRemapPlan {
        var progress: UInt64?
        var bookmarks: [(record: BookmarkRecord, offset: UInt64)] = []
        var annotations: [(record: AnnotationRecord, annotation: BookAnnotation)] = []
    }

    private func remapPlan(for book: BookRecord, remap: ([UInt64]) throws -> [UInt64]) throws -> TextRemapPlan {
        let progress = book.progress?.byteOffset
        let bookmarks = book.bookmarks
        let annotations: [(AnnotationRecord, BookAnnotation, UInt64, UInt64)] = book.annotations.compactMap { record in
            guard let annotation = record.snapshot(bookID: book.bookID),
                  case let .textByteRange(start, end) = annotation.anchor else { return nil }
            return (record, annotation, start, end)
        }
        var offsets: [UInt64] = progress.map { [$0] } ?? []
        offsets += bookmarks.map { UInt64(clamping: $0.byteOffset) }
        for (_, _, start, end) in annotations { offsets += [start, end] }
        let mapped = try remap(offsets)
        guard mapped.count == offsets.count else { throw TextUTF8ConversionError.backupDamaged }
        var cursor = 0
        func next() -> UInt64 {
            defer { cursor += 1 }
            return mapped[cursor]
        }
        var plan = TextRemapPlan()
        if progress != nil { plan.progress = next() }
        for bookmark in bookmarks { plan.bookmarks.append((bookmark, next())) }
        for (record, annotation, _, _) in annotations {
            let start = next()
            let end = max(start, next())
            var moved = annotation
            moved.anchor = .textByteRange(start: start, end: end)
            moved.updatedAt = Date()
            plan.annotations.append((record, moved))
        }
        return plan
    }

    /// The record update of a replacement, in one save: size, encoding, hash, the journal's
    /// transaction ID (how a replay tells whether this save happened) and every remapped position.
    /// A book without a reading position gets none. A remapped position is stamped now, newer than
    /// any the reader queued against the old bytes, so none of those overwrites it.
    private func apply(_ plan: TextRemapPlan, journal: TextConversionJournal, to book: BookRecord) throws {
        let size = journal.toByteCount
        book.fileSizeBytes = Int64(clamping: size)
        book.preferredEncodingID = journal.toEncodingID
        book.contentSHA256 = journal.toSHA256
        book.lastTextReplacementID = journal.transactionID
        if let progress = plan.progress {
            let offset = min(progress, size)
            let now = Date()
            let updatedAt = book.progressUpdatedAt.map { max(now, $0.addingTimeInterval(0.001)) } ?? now
            setProgress(ReadingProgress(
                bookID: book.bookID, byteOffset: offset, fraction: size > 0 ? Double(offset) / Double(size) : 0,
                updatedAt: updatedAt
            ), on: book)
        }
        for (record, offset) in plan.bookmarks { record.byteOffset = Int64(clamping: min(offset, size)) }
        for (record, annotation) in plan.annotations { record.update(from: annotation) }
        try save()
    }

    /// Run before readers open: drops preparations a crash left before any journal (their backup
    /// never stood for a replaced file), then replays or resolves every journal.
    func reconcileTextReplacements() {
        guard let backups = try? TextConversionPaths.store(create: false) else { return }
        for id in backups.preparingBookIDs() where !backups.hasJournal(bookID: id) {
            do {
                try backups.discardPreparation(bookID: id)
            } catch {
                Self.logger.error("An interrupted TXT conversion could not be cleaned up; it is retried next launch.")
            }
        }
        // A restore copy without a journal is from a restore that failed before replacing anything.
        for id in backups.restoreCopyBookIDs() where !backups.hasJournal(bookID: id) {
            do {
                try backups.removeRestoreCopy(bookID: id)
            } catch {
                Self.logger.error("An interrupted TXT restore copy could not be removed; it is retried next launch.")
            }
        }
        for journal in backups.journals() {
            reconcile(journal, backups: backups) {
                try UUID(uuidString: journal.bookID).flatMap { try lookup($0) }
            }
        }
    }

    /// Replays a journal only on verified facts: the library file is verifiably the replacement
    /// (apply, from a backup and map checked first) or verifiably the file it replaced (abandon).
    /// Anything else keeps the journal and the backup, and the book stays closed.
    private func reconcile(_ journal: TextConversionJournal, backups: TextUTF8BackupStore, findBook: () throws -> BookRecord?) {
        do {
            let library = try LibraryPaths.directory(create: false)
            guard let staging = journal.stagingURL(in: library) else {
                // Without a valid destination its staging file cannot be found: keep everything.
                Self.logger.error("A TXT replacement journal names no valid file; it and its backup are kept.")
                return
            }
            guard let book = try findBook() else {
                // The book was deleted: nothing refers to these files. The staging file goes first,
                // so a failure keeps the journal that finds it.
                try TextUTF8BackupStore.removeFile(staging)
                try backups.discardPreparation(bookID: journal.bookID)
                try backups.removeJournal(bookID: journal.bookID)
                return
            }
            let file = try BookFileAccess.managedURL(for: book.snapshot)
            guard let destination = journal.destinationURL(in: library), LibraryPaths.isSameLocation(destination, file) else {
                Self.logger.error("A TXT replacement journal names another file; it and its backup are kept.")
                return
            }
            func hexDigest(_ count: UInt64) throws -> String? {
                try FileDigest.sha256(at: file, byteCount: count).map { $0.map { String(format: "%02x", $0) }.joined() }
            }
            var fileDigest = try hexDigest(journal.toByteCount)
            if fileDigest == nil, journal.fromByteCount != journal.toByteCount { fileDigest = try hexDigest(journal.fromByteCount) }
            let recorded = book.lastTextReplacementID == journal.transactionID
            switch journal.resolve(fileSHA256: fileDigest, recordApplied: recorded) {
            case .apply:
                // The backup, its info and map must describe exactly this journal's two files.
                let remapper = try backups.verifiedRemapper(for: journal)
                let plan = try remapPlan(for: book) { offsets in
                    try journal.kind == .convert
                        ? remapper.utf8Offsets(forSourceOffsets: offsets)
                        : remapper.sourceOffsets(forUTF8Offsets: offsets)
                }
                try apply(plan, journal: journal, to: book)
                try finish(journal, file: file, backups: backups)
            case .alreadyApplied:
                try finish(journal, file: file, backups: backups)
            case .abandon:
                try TextUTF8Converter.removeStaging(for: file, transactionID: journal.transactionID)
                if journal.kind == .convert {
                    // The original is still in place, so its copy is not needed.
                    try backups.discardPreparation(bookID: journal.bookID)
                } else {
                    // The converted file is still in place; its original stays restorable.
                    try backups.removePreparedCopies(bookID: journal.bookID)
                }
                try backups.removeJournal(bookID: journal.bookID)
            case .conflict:
                Self.logger.error("A TXT file replacement is unresolved; its journal and backup are kept.")
            }
        } catch {
            Self.logger.error("A TXT file replacement could not be reconciled: \(String(describing: error), privacy: .private)")
        }
    }

    func addBookmark(_ bookmark: Bookmark) throws {
        try requireRecordedTextFile(bookmark.bookID)
        let book = try require(bookmark.bookID)
        // The reader's bookmark query can lag behind a completed write. Deduplicate local adds
        // in the same actor turn as the save; backup and sync upserts still match by ID.
        let offset = Int64(clamping: normalizedBookmarkOffset(bookmark.byteOffset, for: book))
        guard !book.bookmarks.contains(where: { $0.byteOffset == offset && $0.bookmarkID != bookmark.id }) else { return }
        upsertBookmark(bookmark, on: book)
        try save()
    }

    func deleteBookmark(_ bookmarkID: UUID, from bookID: UUID) throws {
        let book = try require(bookID)
        if let bookmark = book.bookmarks.first(where: { $0.bookmarkID == bookmarkID }) {
            modelContext.delete(bookmark)
            try save()
        }
    }

    func catalogSelections(for ids: Set<UUID>) throws -> [ReadingSelection] {
        try ids.compactMap { id in
            try lookup(id).map { ReadingSelection(book: $0.snapshot, progress: $0.progress) }
        }
    }

    func catalogSnapshot() throws -> CatalogSnapshot {
        try Self.catalogSnapshot(in: modelContext)
    }

    /// Also used by `LibraryCatalogReader`, which reads the whole library off this writer.
    static func catalogSnapshot(in modelContext: ModelContext) throws -> CatalogSnapshot {
        let records = try modelContext.fetch(FetchDescriptor<BookRecord>())
        let all = records.map { ReadingSelection(book: $0.snapshot, progress: $0.progress) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let recent = all.filter { $0.book.lastOpenedAt != nil }
            .sorted { ReadingSelection.recentlyOpenedFirst($0.book, $1.book) }
        let folders = try modelContext.fetch(FetchDescriptor<FolderRecord>()).map(\.snapshot)
        let tags = try modelContext.fetch(FetchDescriptor<TagRecord>(sortBy: [SortDescriptor(\.name)])).map(\.snapshot)
        let collections = try modelContext.fetch(FetchDescriptor<CollectionRecord>(
            sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.name)]
        )).map(\.snapshot)
        return CatalogSnapshot(all: all, recent: recent, folders: folders, tags: tags, collections: collections)
    }

    func renameBook(_ id: UUID, title: String) throws -> Book {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LibraryStoreError.emptyTitle }
        let book = try require(id)
        if book.title != trimmed {
            book.title = trimmed
            try save()
        }
        return book.snapshot
    }

    func deleteBook(_ id: UUID) throws {
        let summary = try deleteBooks([id])
        guard summary.deletedCount > 0 else { throw LibraryStoreError.bookNotFound }
    }

    @discardableResult
    func deleteBooks(_ ids: Set<UUID>) throws -> BookDeletionSummary {
        guard !ids.isEmpty else { return BookDeletionSummary(deletedCount: 0, remainingFiles: [], remainingCovers: []) }
        do { try reconcileVaultTransfers() } catch {
            Self.logger.error("Vault transfer cleanup during delete had unresolved entries.")
        }
        let targets: [BookRecord]
        if ids.count == 1, let onlyID = ids.first {
            targets = try lookup(onlyID).map { [$0] } ?? []
        } else {
            targets = try modelContext.fetch(FetchDescriptor<BookRecord>()).filter { ids.contains($0.bookID) }
        }
        guard !targets.isEmpty else { return BookDeletionSummary(deletedCount: 0, remainingFiles: [], remainingCovers: []) }
        let snapshots = targets.map(\.snapshot)
        let deletedIDs = Set(snapshots.map(\.id))
        // Fetched before anything changes, so a failed fetch leaves nothing half-applied.
        let bookSettings = try viewerSettingsOverrideRecords(forBooks: deletedIDs)
        // Earlier leftovers first, then this deletion's files are journaled before any row goes.
        reconcileDeletionCleanup()
        try recordDeletionCleanup(snapshots)
        for record in try modelContext.fetch(FetchDescriptor<CollectionRecord>()) {
            var collection = record.snapshot
            guard !deletedIDs.isDisjoint(with: collection.bookIDs) else { continue }
            collection.bookIDs.removeAll(where: deletedIDs.contains)
            collection.updatedAt = Date()
            record.update(from: collection)
        }
        for record in bookSettings { modelContext.delete(record) }
        for book in targets {
            modelContext.delete(book)
        }
        do { try save() } catch {
            // The rows are back; replay drops their entries without touching a file.
            reconcileDeletionCleanup()
            throw error
        }
        RemoteProgressSyncService.didRemove(deletedIDs)
        let textBackups = try? TextConversionPaths.store(create: false)
        for snapshot in snapshots {
            if snapshot.format == .plainText, let textBackups {
                let key = snapshot.id.uuidString
                // The journal goes only after its staging file (found through the journal's own
                // recorded destination) and the backup; whatever is left keeps the journal, whose
                // replay with the row gone (`reconcile`) or the next launch removes it.
                do {
                    if let journal = textBackups.journal(bookID: key) {
                        guard let staging = journal.stagingURL(in: try LibraryPaths.directory(create: false)) else {
                            throw FileImportError.recoveryConflict(snapshot.id)
                        }
                        try TextUTF8BackupStore.removeFile(staging)
                    }
                    try textBackups.discardPreparation(bookID: key)
                    try textBackups.removeJournal(bookID: key)
                } catch {
                    Self.logger.error("A deleted book's TXT backup could not be removed yet.")
                }
                TextPaginationDiskCache.shared.removeAll(documentID: key)
            } else if snapshot.format == .plainText {
                TextPaginationDiskCache.shared.removeAll(documentID: snapshot.id.uuidString)
            }
        }
        // Managed files, covers and converted copies; what fails stays journaled for the next replay.
        let leftovers = reconcileDeletionCleanup()
        let remainingFiles = snapshots.filter { leftovers.files.contains($0.id) }.map(\.title)
        let remainingCovers = snapshots.filter { leftovers.covers.contains($0.id) }.map(\.title)
        if !remainingFiles.isEmpty || !remainingCovers.isEmpty {
            Self.logger.error("Deleted rows; leftover files are journaled and removed on a later replay.")
        }
        return BookDeletionSummary(deletedCount: snapshots.count, remainingFiles: remainingFiles, remainingCovers: remainingCovers)
    }

    func backup(
        settings: ViewerSettings, readingStats: ReadingStats? = nil, includeVault: Bool = false,
        authorization: VaultAuthorization? = nil
    ) throws -> LibraryBackupSnapshot {
        try backupSnapshot(
            settings: settings, readingStats: readingStats, includeVault: includeVault, authorization: authorization
        )
    }

    /// `localFiles` comes from `FullLibraryBackup.verifyLocalCopies` over `restoreContentCheckSources`.
    func restore(
        _ backup: LibraryBackupSnapshot, includeSettings: Bool,
        localFiles: [UUID: FullLibraryBackup.LocalFileCheck] = [:], authorization: VaultAuthorization? = nil
    ) throws -> BackupRestoreSummary {
        try Self.checkBackupRestoreAuthorization(authorization)
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>())
        let snapshot = Self.backupForRestore(backup, authorization: authorization)
        var stagedPreferencesID: UUID?
        do {
            try Self.checkBackupRestoreAuthorization(authorization)
            var result = try applyBackupMetadata(
                snapshot, includeSettings: includeSettings, books: books,
                verifiedDigests: verifiedDigests(books, localFiles: localFiles), allowsVault: authorization != nil
            )
            stagedPreferencesID = try stageBackupPreferences(
                from: snapshot, includeSettings: includeSettings, summary: &result, books: books,
                authorization: authorization
            )
            try Self.withBackupRestoreAuthorization(authorization) { try save() }
            return result
        } catch {
            modelContext.rollback()
            if let stagedPreferencesID { try? BackupPreferencesJournal.clear(matching: stagedPreferencesID) }
            throw error
        }
    }

    /// No save here: full restore commits the book rows and metadata together. `verifiedDigests`
    /// holds the digests of local files' current bytes (`verifiedDigests(_:localFiles:)`); a book
    /// without one can receive metadata but never positions.
    func applyBackupMetadata(
        _ backup: LibraryBackupSnapshot, includeSettings: Bool, books allBooks: [BookRecord],
        verifiedDigests: [UUID: String], allowsVault: Bool
    ) throws -> BackupRestoreSummary {
        struct AnnotationSource: Hashable {
            let bookID: UUID
            let annotationID: UUID
        }
        // Hidden UUIDs must not reserve a match or prevent fallback to a public book.
        let books = allowsVault ? allBooks : allBooks.filter { !$0.isSecretVault }
        let localFolders = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<FolderRecord>()).map { ($0.folderID, $0) }
        )
        var tagIDs = Set(try modelContext.fetch(FetchDescriptor<TagRecord>()).map(\.tagID))
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.bookID, $0) })
        // Books with a journaled TXT replacement take no encoding or position until it is
        // replayed: their offsets belong to neither file for sure.
        let textBackups = try? TextConversionPaths.store(create: false)
        let pendingText = Set(books.filter { textBackups?.hasJournal(bookID: $0.bookID.uuidString) == true }.map(\.bookID))
        // Same ID, then same content, then an unambiguous title; positional data only where the
        // backup digest equals the digest of the local file's current bytes (`BackupRestoreMatching`).
        let outcomes = BackupRestoreMatching.match(
            entries: backup.books.map(BackupRestoreMatching.Candidate.init),
            locals: books.map { Self.restoreCandidate($0, digest: verifiedDigests[$0.bookID]) }
        )
        let annotatedEntries = Set(backup.annotations.map(\.bookID))
        var result = BackupRestoreSummary()
        // Backup book ID → the local book it restored into: all matches for collections, verified
        // matches for annotations and statistics.
        var restoredBooks: [UUID: BookRecord] = [:]
        var positionalBooks: [UUID: BookRecord] = [:]

        // Folders and tags first, so books only point at ones that exist.
        var folderIDs = Set(localFolders.keys)
        for folder in backup.folders {
            if let existing = localFolders[folder.id] {
                if folder.updatedAt > existing.updatedAt {
                    existing.update(from: folder)
                    result.folders += 1
                }
            } else if folderIDs.insert(folder.id).inserted {
                modelContext.insert(FolderRecord(folder))
                result.folders += 1
            }
        }
        for tag in backup.tags where tagIDs.insert(tag.id).inserted {
            modelContext.insert(TagRecord(tag))
            result.tags += 1
        }

        func apply(_ entry: LibraryBackupSnapshot.BookEntry, to book: BookRecord, contentVerified: Bool) {
            let offsetsBlocked = pendingText.contains(book.bookID)
            if offsetsBlocked { result.textRecoveryPending += 1 }
            // An encoding choice describes the bytes of one file, like a position.
            if includeSettings, !offsetsBlocked, contentVerified { book.preferredEncodingID = entry.preferredEncodingID }
            // These fields have no timestamps, so a backup only fills values the book lacks: an old
            // backup can neither clear nor overwrite a local edit. The hash and storage mode describe
            // this device's file and stay as they are.
            if includeSettings, book.customVoiceID == nil { book.customVoiceID = entry.customVoiceID }
            if book.folderID == nil, let folderID = entry.folderID, folderIDs.contains(folderID) {
                book.folderID = folderID
            }
            let addedTags = entry.tagIDs.filter { tagIDs.contains($0) && !book.tagIDs.contains($0) }
            if !addedTags.isEmpty { book.tagIDs += addedTags }
            // Title and index describe one placement, so they are taken together or not at all.
            if book.seriesTitle == nil, book.seriesIndex == nil {
                book.seriesTitle = entry.seriesTitle
                book.seriesIndex = entry.seriesIndex
            }
            if book.author == nil { book.author = entry.author }
            // Vault membership describes the physical file. Only full restore can install it there.
            if restoredBooks[entry.bookID] == nil { restoredBooks[entry.bookID] = book }
            // Counted apart, not as matched: its text data was not restored.
            guard !offsetsBlocked else { return }
            result.matched += 1
            guard contentVerified else {
                // Another edition or a replaced file: its offsets would point into unrelated content.
                if entry.progress != nil || !entry.bookmarks.isEmpty || annotatedEntries.contains(entry.bookID) {
                    result.unverifiedPositions += 1
                }
                return
            }
            if positionalBooks[entry.bookID] == nil { positionalBooks[entry.bookID] = book }
            if let progress = entry.progress,
               book.progressUpdatedAt.map({ progress.updatedAt > $0 }) ?? true {
                setProgress(progress, on: book)
                if book.lastOpenedAt == nil { book.lastOpenedAt = progress.updatedAt }
                result.positions += 1
            }
            var bookmarkIDs = Set(book.bookmarks.map(\.bookmarkID))
            for bookmark in entry.bookmarks where bookmarkIDs.insert(bookmark.id).inserted {
                upsertBookmark(bookmark, on: book)
                result.bookmarks += 1
            }
        }

        for entry in backup.books {
            switch outcomes[entry.bookID] ?? .unmatched {
            case let .matched(localID, contentVerified):
                guard let book = byID[localID] else {
                    result.unmatched += 1
                    continue
                }
                apply(entry, to: book, contentVerified: contentVerified)
            case .vaultConflict:
                result.vaultConflicts += 1
                result.vaultConflictBookIDs.insert(entry.bookID)
            case .unmatched:
                result.unmatched += 1
            }
        }

        let localAnnotations = try modelContext.fetch(FetchDescriptor<AnnotationRecord>())
        var occupiedAnnotationIDs = Set(localAnnotations.map(\.annotationID))
        var reservedAnnotationIDs = occupiedAnnotationIDs.union(backup.annotations.map(\.id))
        let matchedBookIDs = Set(positionalBooks.values.map(\.bookID))
        var exactAnnotations: [AnnotationSource: AnnotationRecord] = [:]
        var restoredAliases: [AnnotationSource: AnnotationRecord] = [:]
        for record in localAnnotations {
            guard let bookID = record.book?.bookID, matchedBookIDs.contains(bookID) else { continue }
            exactAnnotations[AnnotationSource(bookID: bookID, annotationID: record.annotationID)] = record
            if let sourceID = record.restoreSourceAnnotationID {
                restoredAliases[AnnotationSource(bookID: bookID, annotationID: sourceID)] = record
            }
        }
        for annotation in backup.annotations {
            guard let book = positionalBooks[annotation.bookID],
                  Self.backupAnchor(annotation.anchor, fits: book.format),
                  !pendingText.contains(book.bookID) else {
                result.skippedAnnotations += 1
                continue
            }
            let source = AnnotationSource(bookID: book.bookID, annotationID: annotation.id)
            if let existing = restoredAliases[source] ?? exactAnnotations[source] {
                if annotation.updatedAt > existing.updatedAt {
                    existing.update(from: annotation)
                    result.annotations += 1
                }
                continue
            }
            if allowsVault, occupiedAnnotationIDs.contains(annotation.id) {
                result.annotationConflicts += 1
                continue
            }

            let record = AnnotationRecord(annotation)
            if !allowsVault {
                // An absent source ID and a hidden collision use the same random allocation.
                repeat { record.annotationID = UUID() } while !reservedAnnotationIDs.insert(record.annotationID).inserted
                record.restoreSourceAnnotationID = annotation.id
                restoredAliases[source] = record
            }
            modelContext.insert(record)
            record.book = book
            occupiedAnnotationIDs.insert(record.annotationID)
            exactAnnotations[AnnotationSource(bookID: book.bookID, annotationID: record.annotationID)] = record
            result.annotations += 1
        }

        try applyBackupCollections(
            backup.collections, bookIDs: restoredBooks.mapValues(\.bookID), result: &result
        )
        if includeSettings {
            try restoreViewerSettingsOverrides(backup.books, groups: backup.groupViewerSettings, into: restoredBooks)
        }
        result.restoredBookIDs = positionalBooks.mapValues(\.bookID)
        return result
    }

    /// Size of the record's library file, or nil when it is missing. A row whose stored path
    /// does not fit its format is reported as missing so one bad row cannot disable the library.
    private func storedFileSize(_ book: Book) throws -> UInt64? {
        do {
            let data = book.storageMode == .linked ? try linkedBookmarkData(for: book.id) : nil
            let access = try BookFileAccess.open(book, bookmarkData: data)
            defer { withExtendedLifetime(access.lease) {} }
            return try LibraryPaths.regularSize(access.lease.url)
        } catch FileImportError.invalidFile {
            return nil
        } catch BookFileAccessError.originalUnavailable {
            return nil
        }
    }

    private func lookup(_ id: UUID) throws -> BookRecord? {
        var descriptor = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.bookID == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func require(_ id: UUID) throws -> BookRecord {
        guard let book = try lookup(id) else { throw LibraryStoreError.bookNotFound }
        return book
    }

    private func setProgress(_ progress: ReadingProgress, on book: BookRecord) {
        let valid = progress.validated(format: book.format, fileSize: UInt64(clamping: book.fileSizeBytes))
        setValidatedProgress(valid, on: book)
    }

    private func setValidatedProgress(_ valid: ReadingProgress, on book: BookRecord) {
        book.progressByteOffset = Int64(clamping: valid.byteOffset)
        book.progressFraction = valid.fraction
        book.progressUpdatedAt = valid.updatedAt
    }

    private func upsertBookmark(_ bookmark: Bookmark, on book: BookRecord) {
        upsertBookmark(bookmark, on: book, existing: book.bookmarks.first(where: { $0.bookmarkID == bookmark.id }))
    }

    private func normalizedBookmarkOffset(_ offset: UInt64, for book: BookRecord) -> UInt64 {
        if book.format.usesChapterLocation { return EPUBLocation(packed: offset).packed }
        if book.format.isPageBased { return offset }
        return min(offset, UInt64(clamping: book.fileSizeBytes))
    }

    /// `existing` is the book's bookmark with this ID, if any (iCloud sync looks it up once per book).
    @discardableResult
    private func upsertBookmark(_ bookmark: Bookmark, on book: BookRecord, existing: BookmarkRecord?) -> BookmarkRecord {
        let offset = normalizedBookmarkOffset(bookmark.byteOffset, for: book)
        if let existing {
            existing.byteOffset = Int64(clamping: offset)
            existing.previewText = bookmark.previewText
            existing.createdAt = bookmark.createdAt
            return existing
        }
        let normalized = Bookmark(
            id: bookmark.id, bookID: book.bookID, byteOffset: offset,
            previewText: bookmark.previewText, createdAt: bookmark.createdAt
        )
        let record = BookmarkRecord(normalized)
        modelContext.insert(record)
        record.book = book
        return record
    }

    func save() throws { try save(progressOnly: nil) }

    private func save(progressOnly book: BookRecord?) throws {
        // iCloud sync learns what changed from the pending models, before they are saved.
        let progressID = book.flatMap { book -> UUID? in
            guard let index = cloudSync?.index, index.vaultByBookID[book.bookID] == book.isSecretVault,
                  index.keyByBookID[book.bookID] == CloudSyncBookKey.make(contentSHA256: book.contentSHA256, bookID: book.bookID)
            else { return nil }
            return book.bookID
        }
        let cloudChanges = progressID == nil ? cloudSync.map { _ in pendingCloudChanges() } : nil
        if let cloudChanges { publishProvisionalCloudVisibility(cloudChanges) }
        cloudSync?.saveMonitor.beginOwnSave()
        defer { cloudSync?.saveMonitor.endOwnSave() }
        do { try modelContext.save() }
        catch {
            modelContext.rollback()
            if cloudChanges != nil, let tracking = cloudSync {
                tracking.visibility.update(hidden: tracking.hiddenKeys, available: tracking.availableKeys)
            }
            throw error
        }
        if let cloudChanges { noteCloudChanges(cloudChanges) }
        if let progressID, !applyingCloudRecords {
            cloudSync?.dirty.progressBookIDs.insert(progressID)
            cloudSync?.handler()
        }
    }
}

extension LibraryStoreActor {
    /// V2 stores could record `isSecretVault = true` without moving the file into `.secret/`.
    /// Vault membership requires the physical `.secret/` file, so normalize stale flags first.
    func repairMismatchedVaultFlags() throws {
        let records = try modelContext.fetch(FetchDescriptor<BookRecord>(
            predicate: #Predicate { $0.isSecretVault == true }
        ))
        var changed = false
        for record in records where !record.relativePath.hasPrefix("Library/.secret/") {
            record.isSecretVault = false
            changed = true
        }
        if changed { try save() }
    }

    /// Database state is authoritative. A private write-ahead record lets launch finish or roll
    /// back a transfer before any catalog or import-recovery UI can see the two locations.
    func reconcileVaultTransfers() throws {
        let journalURL = try vaultJournalURL()
        guard try LibraryPaths.itemExists(journalURL) else { return }
        let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: journalURL))
        var remaining: [UUID] = []
        var firstError: Error?
        for id in ids {
            guard let record = try lookup(id) else { continue }
            let book = record.snapshot
            guard book.storageMode == .copied,
                  let destination = try? BookFileAccess.managedURL(for: book),
                  let alternate = try? BookFileAccess.managedURL(
                      for: Self.vaultDestination(for: book, intoVault: !book.isSecretVault)
                  ) else { continue }
            do {
                if try LibraryPaths.regularSize(destination) == nil {
                    guard try LibraryPaths.regularSize(alternate) != nil else { continue }
                    try Self.moveVaultFile(alternate, to: destination)
                }
                try Self.setVaultProtection(at: destination, inVault: book.isSecretVault)
                try Self.protectOriginalTextBackup(for: book, inVault: book.isSecretVault)
            } catch {
                remaining.append(id)
                if firstError == nil { firstError = error }
            }
        }
        if remaining.isEmpty {
            try FileManager.default.removeItem(at: journalURL)
        } else {
            if remaining.count != ids.count {
                try JSONEncoder().encode(remaining).write(
                    to: journalURL, options: [.atomic, .completeFileProtection]
                )
            }
            if let firstError { throw firstError }
        }
    }

    @discardableResult
    func moveBooksToVault(_ ids: Set<UUID>, intoVault: Bool,
                          authorization: VaultAuthorization) throws -> [Book] {
        try authorization.check()
        try reconcileVaultTransfers()
        let records = try bookRecords(ids).filter { $0.isSecretVault != intoVault }
        guard !records.isEmpty else { return [] }
        guard records.allSatisfy({ $0.storageMode == .copied }) else {
            throw LibraryOrganizationError.linkedCannotEnterVault
        }
        _ = try LibraryPaths.secretDirectory(create: true)
        let pending = try pendingJournals(in: LibraryPaths.incoming(create: true))
        let movingIDs = Set(records.map(\.bookID))
        guard !pending.hasUnreadable, !pending.journals.contains(where: { movingIDs.contains($0.bookID) }) else {
            throw LibraryOrganizationError.vaultTransferPending
        }
        let transfer = try records.map { record in
            try requireRecordedTextFile(record.bookID)
            let original = record.snapshot
            let changed = Self.vaultDestination(for: original, intoVault: intoVault)
            let source = try BookFileAccess.managedURL(for: original)
            let target = try BookFileAccess.managedURL(for: changed)
            guard try LibraryPaths.regularSize(source) != nil, try !LibraryPaths.itemExists(target) else {
                throw LibraryOrganizationError.vaultTransferPending
            }
            return (record: record, book: changed, source: source, target: target)
        }
        let journalURL = try vaultJournalURL()
        try authorization.check()
        try JSONEncoder().encode(Array(movingIDs)).write(to: journalURL, options: [.atomic, .completeFileProtection])
        do {
            try authorization.check()
            for item in transfer {
                if intoVault {
                    guard CoverStore.replace(for: item.book.id, jpeg: nil) else {
                        throw LibraryOrganizationError.vaultTransferPending
                    }
                    try Self.setVaultProtection(at: item.source, inVault: true)
                }
                try Self.moveVaultFile(item.source, to: item.target)
                try Self.setVaultProtection(at: item.target, inVault: intoVault)
                try Self.protectOriginalTextBackup(for: item.book, inVault: intoVault)
            }
            for item in transfer {
                item.record.relativePath = item.book.relativePath
                item.record.isSecretVault = intoVault
            }
            try authorization.withAuthorization { try self.save() }
        } catch {
            modelContext.rollback()
            do { try reconcileVaultTransfers() }
            catch {
                Self.logger.error("Vault transfer recovery is still pending.")
                throw LibraryOrganizationError.vaultTransferPending
            }
            throw error
        }
        do { try FileManager.default.removeItem(at: journalURL) }
        catch { Self.logger.error("A completed vault transfer still has its journal.") }
        return transfer.map { $0.book }
    }

    private func vaultJournalURL() throws -> URL {
        try LibraryPaths.secretDirectory(create: false).appendingPathComponent(".transfer.json")
    }

    private static func moveVaultFile(_ source: URL, to target: URL) throws {
        // These directories are on the same app volume. Do not fall back to copying: replay
        // depends on the original being at exactly one of the two paths after interruption.
        guard Darwin.renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func vaultDestination(for book: Book, intoVault: Bool) -> Book {
        var changed = book
        let name = (book.relativePath as NSString).lastPathComponent
        changed.relativePath = (intoVault ? "Library/.secret/" : "Library/") + name
        changed.isSecretVault = intoVault
        return changed
    }

    private static func setVaultProtection(at url: URL, inVault: Bool) throws {
        let protection: FileProtectionType = inVault ? .complete : .completeUntilFirstUserAuthentication
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
    }

    private static func protectOriginalTextBackup(for book: Book, inVault: Bool) throws {
        guard book.format == .plainText else { return }
        let file = try TextConversionPaths.store(create: false).backupURL(for: book.id.uuidString)
        if try LibraryPaths.regularSize(file) != nil { try setVaultProtection(at: file, inVault: inVault) }
    }

    func linkedBookmarkData(for id: UUID) throws -> Data? {
        let record = try require(id)
        guard record.storageMode == .linked else { throw BookFileAccessError.notLinked }
        return record.linkedBookmarkData
    }

    func refreshLinkedBookmark(for id: UUID, replacing previous: Data, with bookmarkData: Data) throws {
        let record = try require(id)
        guard record.storageMode == .linked, record.linkedBookmarkData == previous else { return }
        record.linkedBookmarkData = bookmarkData
        try save()
    }

    func commitLinkedImport(_ book: Book, bookmarkData: Data) throws -> Book {
        try Task.checkCancellation()
        guard book.storageMode == .linked, !book.isSecretVault else { throw FileImportError.invalidFile }
        guard try lookup(book.id) == nil else { throw LibraryStoreError.duplicateID }
        let record = BookRecord(book)
        record.linkedBookmarkData = bookmarkData
        modelContext.insert(record)
        try save()
        return record.snapshot
    }

    func relinkOriginal(_ id: UUID, to validated: Book, bookmarkData: Data) throws -> Book {
        try Task.checkCancellation()
        let record = try require(id)
        guard record.storageMode == .linked else { throw BookFileAccessError.notLinked }
        guard record.format == validated.format else { throw FileImportError.formatMismatch(expected: record.format) }
        if let original = record.contentSHA256, original != validated.contentSHA256 {
            throw BookFileAccessError.originalChanged
        }
        record.linkedBookmarkData = bookmarkData
        record.fileSizeBytes = Int64(clamping: validated.fileSizeBytes)
        record.contentSHA256 = validated.contentSHA256
        try save()
        _ = CoverStore.replace(for: id, jpeg: nil)
        return record.snapshot
    }

    @discardableResult
    func fillMissingSeries(scope: LibraryOrganizer.Scope = .library) throws -> Int {
        let records = try modelContext.fetch(FetchDescriptor<BookRecord>())
        var count = 0
        for book in records where scope.includes(book.snapshot) {
            guard book.seriesTitle == nil || book.seriesIndex == nil,
                  let series = FilenameSeriesParser.parse(book.title),
                  series.volumeNumber.isFinite else { continue }
            if let title = book.seriesTitle,
               LibraryOrganizer.normalizedSeriesTitle(title) != LibraryOrganizer.normalizedSeriesTitle(series.seriesTitle) {
                continue
            }
            book.seriesTitle = book.seriesTitle ?? series.seriesTitle
            book.seriesIndex = book.seriesIndex ?? series.volumeNumber
            count += 1
        }
        if count > 0 { try save() }
        return count
    }

    private func organizationName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LibraryOrganizationError.emptyName }
        return trimmed
    }

    func saveFolder(_ folder: BookFolder) throws {
        var value = folder
        value.name = try organizationName(value.name)
        value.updatedAt = Date()
        let records = try modelContext.fetch(FetchDescriptor<FolderRecord>())
        let existing = records.first { $0.folderID == value.id }
        // Index a newly created folder at root first so creation uses the same move validation.
        var folders = records.map(\.snapshot)
        if existing == nil {
            var root = value
            root.parentID = nil
            folders.append(root)
        }
        guard LibraryOrganizer.FolderTree(folders).canMoveFolder(value.id, to: value.parentID) else {
            throw LibraryOrganizationError.invalidFolderMove
        }
        if let existing { existing.update(from: value) }
        else { modelContext.insert(FolderRecord(value)) }
        try save()
    }

    func renameFolder(_ id: UUID, name: String) throws {
        let trimmed = try organizationName(name)
        guard let record = try folderRecord(id) else { throw LibraryOrganizationError.missingItem }
        record.name = trimmed
        record.updatedAt = Date()
        try save()
    }

    /// Removing one folder promotes its direct children and books to its parent (or root).
    /// This includes vault books without exposing their names or counts.
    func deleteFolder(_ id: UUID) throws {
        let folders = try modelContext.fetch(FetchDescriptor<FolderRecord>())
        guard let folder = folders.first(where: { $0.folderID == id }) else { return }
        let tree = LibraryOrganizer.FolderTree(folders.map(\.snapshot))
        let parent = tree.breadcrumb(for: id).dropLast().last?.id
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>(predicate: #Predicate { $0.folderID == id }))
        for child in folders where child.parentID == id && child.folderID != id {
            child.parentID = parent
            child.updatedAt = Date()
        }
        for book in books { book.folderID = parent }
        modelContext.delete(folder)
        try save()
    }

    func saveTag(_ tag: BookTag) throws {
        var value = tag
        value.name = try organizationName(value.name)
        if let record = try tagRecord(value.id) {
            record.name = value.name
            record.colorHex = value.colorHex
        } else {
            modelContext.insert(TagRecord(value))
        }
        try save()
    }

    func renameTag(_ id: UUID, name: String) throws {
        let trimmed = try organizationName(name)
        guard let record = try tagRecord(id) else { throw LibraryOrganizationError.missingItem }
        record.name = trimmed
        try save()
    }

    func deleteTag(_ id: UUID) throws {
        guard let record = try tagRecord(id) else { return }
        for book in try modelContext.fetch(FetchDescriptor<BookRecord>()) where book.tagIDs.contains(id) {
            book.tagIDs.removeAll { $0 == id }
        }
        modelContext.delete(record)
        try save()
    }

    func saveCollection(_ collection: BookCollection) throws {
        var value = collection
        value.name = try organizationName(value.name)
        value.updatedAt = Date()
        let valid = Set(try bookRecords(Set(value.bookIDs)).map(\.bookID))
        var seen = Set<UUID>()
        value.bookIDs = value.bookIDs.filter { valid.contains($0) && seen.insert($0).inserted }
        if let record = try collectionRecord(value.id) { record.update(from: value) }
        else { modelContext.insert(CollectionRecord(value)) }
        try save()
    }

    func renameCollection(_ id: UUID, name: String) throws {
        let trimmed = try organizationName(name)
        guard let record = try collectionRecord(id) else { throw LibraryOrganizationError.missingItem }
        record.name = trimmed
        record.updatedAt = Date()
        try save()
    }

    func deleteCollection(_ id: UUID) throws {
        guard let record = try collectionRecord(id) else { return }
        modelContext.delete(record)
        try save()
    }

    func moveBooks(_ ids: Set<UUID>, toFolder folderID: UUID?) throws {
        if let folderID {
            let folders = try modelContext.fetch(FetchDescriptor<FolderRecord>()).map(\.snapshot)
            guard !LibraryOrganizer.FolderTree(folders).breadcrumb(for: folderID).isEmpty else {
                throw LibraryOrganizationError.missingItem
            }
        }
        for book in try bookRecords(ids) { book.folderID = folderID }
        try save()
    }

    func setTag(_ tagID: UUID, on ids: Set<UUID>, assigned: Bool) throws {
        guard try tagRecord(tagID) != nil else { throw LibraryOrganizationError.missingItem }
        for book in try bookRecords(ids) {
            if assigned {
                if !book.tagIDs.contains(tagID) { book.tagIDs.append(tagID) }
            } else {
                book.tagIDs.removeAll { $0 == tagID }
            }
        }
        try save()
    }

    func setCollectionMembership(_ collectionID: UUID, on ids: Set<UUID>, included: Bool) throws {
        guard let record = try collectionRecord(collectionID) else { throw LibraryOrganizationError.missingItem }
        var value = record.snapshot
        if included {
            let newIDs = Set(try bookRecords(ids).map(\.bookID)).subtracting(value.bookIDs)
            value.bookIDs.append(contentsOf: newIDs.sorted { $0.uuidString < $1.uuidString })
        } else {
            value.bookIDs.removeAll(where: ids.contains)
        }
        value.updatedAt = Date()
        record.update(from: value)
        try save()
    }

    private func bookRecords(_ ids: Set<UUID>) throws -> [BookRecord] {
        guard !ids.isEmpty else { return [] }
        if ids.count == 1, let id = ids.first { return try lookup(id).map { [$0] } ?? [] }
        return try modelContext.fetch(FetchDescriptor<BookRecord>()).filter { ids.contains($0.bookID) }
    }

    private func folderRecord(_ id: UUID) throws -> FolderRecord? {
        var descriptor = FetchDescriptor<FolderRecord>(predicate: #Predicate { $0.folderID == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func tagRecord(_ id: UUID) throws -> TagRecord? {
        var descriptor = FetchDescriptor<TagRecord>(predicate: #Predicate { $0.tagID == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func collectionRecord(_ id: UUID) throws -> CollectionRecord? {
        var descriptor = FetchDescriptor<CollectionRecord>(predicate: #Predicate { $0.collectionID == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }
}

// MARK: iCloud sync

/// The library as iCloud sync records. Secret vault books and everything attached to them are
/// left out; a book whose every copy is in the vault is "hidden" and withdrawn from the cloud.
struct CloudLibraryExport: Sendable {
    /// Kinds the library store owns.
    static let kinds: Set<CloudSyncRecordKind> = [
        .bookMeta, .readingProgress, .bookmark, .annotation, .folder, .tag, .collection,
    ]

    var records: [CloudSyncLocalRecord] = []
    var scope: CloudSyncCaptureScope
    var availableBookKeys: Set<String> = []
    var hiddenBookKeys: Set<String> = []
    /// Books inserted since the previous export (or all books for a complete one).
    var hasNewBooks = false
}

/// Book identities while sync runs, kept current at every save so visibility is never stale.
struct CloudBookIndex: Sendable {
    private(set) var keyByBookID: [UUID: String] = [:]
    private(set) var vaultByBookID: [UUID: Bool] = [:]
    private(set) var publicIDs: [String: Set<UUID>] = [:]
    private(set) var vaultIDs: [String: Set<UUID>] = [:]

    mutating func set(_ id: UUID, key: String?, isVault: Bool) {
        if let old = keyByBookID[id] {
            publicIDs[old]?.remove(id)
            vaultIDs[old]?.remove(id)
            if publicIDs[old]?.isEmpty == true { publicIDs[old] = nil }
            if vaultIDs[old]?.isEmpty == true { vaultIDs[old] = nil }
        }
        keyByBookID[id] = key
        vaultByBookID[id] = key.map { _ in isVault }
        guard let key else { return }
        if isVault { vaultIDs[key, default: []].insert(id) } else { publicIDs[key, default: []].insert(id) }
    }

    /// Of several local copies of one file, the first by ID stands for all.
    func representative(_ key: String) -> UUID? {
        publicIDs[key]?.min { $0.uuidString < $1.uuidString }
    }

    var availableKeys: Set<String> { Set(publicIDs.keys) }
    var hiddenKeys: Set<String> { Set(vaultIDs.keys).subtracting(publicIDs.keys) }

    func applying(_ changes: CloudPendingChanges) -> CloudBookIndex {
        var index = self
        for book in changes.books { index.set(book.id, key: book.key, isVault: book.isVault) }
        return index
    }

    /// The synced key of a public book.
    func publicKey(of id: UUID) -> String? {
        vaultByBookID[id] == false ? keyByBookID[id] : nil
    }
}

/// What a save changed, read from the context before saving.
struct CloudPendingChanges: Sendable {
    var books: [(id: UUID, key: String?, isVault: Bool)] = []
    var insertedBooks = false
    var folderIDs = Set<UUID>()
    var tagIDs = Set<UUID>()
    var collectionIDs = Set<UUID>()
    var childBookIDs = Set<UUID>()
    var childRecordIDs = Set<String>()
}

/// Changes since the previous export.
struct CloudDirtySet: Sendable {
    var bookIDs = Set<UUID>()
    var progressBookIDs = Set<UUID>()
    /// Books added, removed, re-keyed or moved in or out of the vault.
    var memberBookIDs = Set<UUID>()
    var bookKeys = Set<String>()
    var folderIDs = Set<UUID>()
    var tagIDs = Set<UUID>()
    var collectionIDs = Set<UUID>()
    var childRecordIDs = Set<String>()
    var hasNewBooks = false
}

/// Tells own saves (tracked precisely) from saves elsewhere in the store's extensions, which make
/// the next export a complete one. Saves run on the actor's serial executor; the lock only makes
/// the flags `Sendable` for the notification observer.
final class CloudSyncSaveMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var ownSaves = 0
    private var fullExportRequired = false

    var needsFullExport: Bool { lock.withLock { fullExportRequired } }

    func beginOwnSave() { lock.withLock { ownSaves += 1 } }
    func endOwnSave() { lock.withLock { ownSaves -= 1 } }
    func setFullExportRequired(_ required: Bool) { lock.withLock { fullExportRequired = required } }

    /// Returns true when the save was not one of the store's own.
    func noteDidSave() -> Bool {
        lock.withLock {
            guard ownSaves == 0 else { return false }
            fullExportRequired = true
            return true
        }
    }
}

/// One public book's synced records while fetched records are applied or resolved again. Built
/// once per book; an applied record replaces only its own entry.
struct CloudBookRecordCache {
    let record: BookRecord
    let key: String
    private(set) var records: [String: CloudSyncLocalRecord] = [:]
    var bookmarks: [UUID: BookmarkRecord] = [:]
    var annotations: [UUID: AnnotationRecord] = [:]

    init(record: BookRecord, key: String) {
        self.record = record
        self.key = key
    }

    /// The first record of an ID wins, as when the book's records are exported.
    mutating func insert(_ local: CloudSyncLocalRecord, replacing: Bool = false) {
        if replacing || records[local.recordID] == nil { records[local.recordID] = local }
    }

    mutating func remove(_ envelope: CloudSyncEnvelope) {
        records[envelope.recordID] = nil
        switch envelope.recordKind {
        case .bookmark:
            if let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .bookmark) { bookmarks[id] = nil }
        case .annotation:
            if let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .annotation) { annotations[id] = nil }
        case .bookMeta, .readingProgress, .folder, .tag, .collection, .readingStats, .viewerSettings:
            break
        }
    }
}

struct CloudSyncTracking {
    /// The sync session's generation; calls from any other session are rejected here.
    let token: UInt64
    let handler: @Sendable () -> Void
    let visibility: CloudSyncVisibility
    let saveMonitor = CloudSyncSaveMonitor()
    var observer: NSObjectProtocol?
    var index = CloudBookIndex()
    var dirty = CloudDirtySet()
    private(set) var availableKeys = Set<String>()
    private(set) var hiddenKeys = Set<String>()

    mutating func publishIndexedVisibility() {
        availableKeys = index.availableKeys
        hiddenKeys = index.hiddenKeys
        visibility.update(hidden: hiddenKeys, available: availableKeys)
    }

    func export(scope: CloudSyncCaptureScope) -> CloudLibraryExport {
        CloudLibraryExport(scope: scope, availableBookKeys: availableKeys, hiddenBookKeys: hiddenKeys)
    }
}

extension LibraryStoreActor {
    // MARK: Tracking

    /// Starts reporting changes for a sync session and publishes which books are hidden. The next
    /// export is a complete one.
    func startCloudTracking(
        token: UInt64, handler: @escaping @Sendable () -> Void, visibility: CloudSyncVisibility
    ) throws {
        if let observer = cloudSync?.observer { NotificationCenter.default.removeObserver(observer) }
        cloudSync = nil
        var tracking = CloudSyncTracking(token: token, handler: handler, visibility: visibility)
        for record in try modelContext.fetch(FetchDescriptor<BookRecord>()) {
            tracking.index.set(
                record.bookID, key: CloudSyncBookKey.make(contentSHA256: record.contentSHA256, bookID: record.bookID),
                isVault: record.isSecretVault
            )
        }
        tracking.publishIndexedVisibility()
        let monitor = tracking.saveMonitor
        tracking.observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: modelContext, queue: nil
        ) { _ in
            if monitor.noteDidSave() { handler() }
        }
        cloudSync = tracking
    }

    /// Ends tracking for session `token`; another session's tracking is left alone.
    func stopCloudTracking(token: UInt64) {
        guard let tracking = cloudSync, tracking.token == token else { return }
        if let observer = tracking.observer { NotificationCenter.default.removeObserver(observer) }
        cloudSync = nil
    }

    /// The tracking of session `token`; any other session's call is cancelled at this actor.
    private func cloudTracking(_ token: UInt64) throws -> CloudSyncTracking {
        guard let tracking = cloudSync, tracking.token == token else { throw CancellationError() }
        return tracking
    }

    /// Hides early, reveals late: before a save, keys only become hidden or lose public copies, so
    /// nothing of a book entering the vault is published while the save runs; the final state is
    /// published after it succeeded (`noteCloudChanges`) or restored if it failed.
    private func publishProvisionalCloudVisibility(_ changes: CloudPendingChanges) {
        guard let tracking = cloudSync, !changes.books.isEmpty else { return }
        let next = tracking.index.applying(changes)
        tracking.visibility.update(
            hidden: tracking.hiddenKeys.union(next.hiddenKeys),
            available: tracking.availableKeys.intersection(next.availableKeys)
        )
    }

    private func pendingCloudChanges() -> CloudPendingChanges {
        var changes = CloudPendingChanges()
        let groups: [(models: [any PersistentModel], deleted: Bool, inserted: Bool)] = [
            (modelContext.insertedModelsArray, false, true),
            (modelContext.changedModelsArray, false, false),
            (modelContext.deletedModelsArray, true, false),
        ]
        for group in groups {
            for model in group.models {
                if let book = model as? BookRecord {
                    let key = group.deleted ? nil : CloudSyncBookKey.make(contentSHA256: book.contentSHA256, bookID: book.bookID)
                    changes.books.append((id: book.bookID, key: key, isVault: book.isSecretVault))
                    if group.inserted { changes.insertedBooks = true }
                } else if let mark = model as? BookmarkRecord {
                    changes.childRecordIDs.insert(CloudSyncRecordKind.bookmark.recordName(key: CloudSyncEntityKey.make(mark.bookmarkID)))
                    if let id = mark.book?.bookID { changes.childBookIDs.insert(id) }
                } else if let note = model as? AnnotationRecord {
                    changes.childRecordIDs.insert(CloudSyncRecordKind.annotation.recordName(key: CloudSyncEntityKey.make(note.annotationID)))
                    if let id = note.book?.bookID { changes.childBookIDs.insert(id) }
                } else if let folder = model as? FolderRecord {
                    changes.folderIDs.insert(folder.folderID)
                } else if let tag = model as? TagRecord {
                    changes.tagIDs.insert(tag.tagID)
                } else if let collection = model as? CollectionRecord {
                    changes.collectionIDs.insert(collection.collectionID)
                }
            }
        }
        return changes
    }

    /// Updates the index and visibility at once (a book moved into the vault is withheld from
    /// the next batch), then reports the change unless it came from iCloud.
    private func noteCloudChanges(_ changes: CloudPendingChanges) {
        guard var tracking = cloudSync else { return }
        // Inbound records are reported back through their apply outcomes, not as edits.
        let local = !applyingCloudRecords
        for book in changes.books {
            let old = tracking.index.keyByBookID[book.id]
            let wasVault = tracking.index.vaultByBookID[book.id]
            tracking.index.set(book.id, key: book.key, isVault: book.isVault)
            guard local else { continue }
            tracking.dirty.bookIDs.insert(book.id)
            if let old, old != book.key { tracking.dirty.bookKeys.insert(old) }
            // Collections list members by key without vault books: they change with either.
            if old != book.key || wasVault != book.isVault { tracking.dirty.memberBookIDs.insert(book.id) }
        }
        if !changes.books.isEmpty {
            tracking.publishIndexedVisibility()
        }
        if local {
            tracking.dirty.bookIDs.formUnion(changes.childBookIDs)
            tracking.dirty.folderIDs.formUnion(changes.folderIDs)
            tracking.dirty.tagIDs.formUnion(changes.tagIDs)
            tracking.dirty.collectionIDs.formUnion(changes.collectionIDs)
            tracking.dirty.childRecordIDs.formUnion(changes.childRecordIDs)
            tracking.dirty.hasNewBooks = tracking.dirty.hasNewBooks || changes.insertedBooks
        }
        cloudSync = tracking
        let touched = !changes.books.isEmpty || !changes.childRecordIDs.isEmpty || !changes.folderIDs.isEmpty
            || !changes.tagIDs.isEmpty || !changes.collectionIDs.isEmpty
        if local, touched { tracking.handler() }
    }

    // MARK: Export

    /// Every synced record; also the start of every session.
    func cloudSyncFullExport(token: UInt64) throws -> CloudLibraryExport {
        var tracking = try cloudTracking(token)
        tracking.saveMonitor.setFullExportRequired(true)
        var index = CloudBookIndex()
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>())
        for record in books {
            index.set(
                record.bookID, key: CloudSyncBookKey.make(contentSHA256: record.contentSHA256, bookID: record.bookID),
                isVault: record.isSecretVault
            )
        }
        tracking.index = index
        tracking.publishIndexedVisibility()
        cloudSync = tracking
        var export = tracking.export(scope: .complete(CloudLibraryExport.kinds))
        export.hasNewBooks = true
        for record in books {
            guard let key = index.publicKey(of: record.bookID), index.representative(key) == record.bookID else { continue }
            export.records.append(contentsOf: try Self.cloudRecords(for: record, book: record.snapshot, key: key))
        }
        for folder in try modelContext.fetch(FetchDescriptor<FolderRecord>()) {
            export.records.append(try Self.cloudFolderRecord(folder.snapshot))
        }
        for tag in try modelContext.fetch(FetchDescriptor<TagRecord>()) {
            export.records.append(try Self.cloudTagRecord(tag.snapshot))
        }
        for collection in try modelContext.fetch(FetchDescriptor<CollectionRecord>()) {
            export.records.append(try Self.cloudCollectionRecord(collection.snapshot, index: index))
        }
        tracking.dirty = CloudDirtySet()
        tracking.saveMonitor.setFullExportRequired(false)
        cloudSync = tracking
        return export
    }

    /// Records changed since the previous export. A save made outside this file's `save()` is not
    /// itemized, so it makes this a complete export.
    func cloudSyncChanges(token: UInt64) throws -> CloudLibraryExport {
        var tracking = try cloudTracking(token)
        if tracking.saveMonitor.needsFullExport { return try cloudSyncFullExport(token: token) }
        let dirty = tracking.dirty
        let index = tracking.index
        var bookKeys = dirty.bookKeys
        for id in dirty.bookIDs { if let key = index.keyByBookID[id] { bookKeys.insert(key) } }
        let progressKeys = Set(dirty.progressBookIDs.compactMap { id -> String? in
            guard let key = index.publicKey(of: id), index.representative(key) == id else { return nil }
            return key
        })
        var recordIDs = dirty.childRecordIDs
        var export = tracking.export(scope: .partial(bookKeys: [], recordIDs: []))
        export.hasNewBooks = dirty.hasNewBooks
        for key in bookKeys.union(progressKeys).sorted() {
            guard let id = index.representative(key) else { continue }
            guard let record = try lookup(id), !record.isSecretVault,
                  CloudSyncBookKey.make(contentSHA256: record.contentSHA256, bookID: id) == key
            else { return try cloudSyncFullExport(token: token) }
            if bookKeys.contains(key) {
                export.records.append(contentsOf: try Self.cloudRecords(for: record, book: record.snapshot, key: key))
            } else if let progress = try Self.cloudProgressRecord(record, key: key) {
                // A book-wide scope would turn its unexported bookmarks and annotations into deletions.
                recordIDs.insert(progress.recordID)
                export.records.append(progress)
            }
        }
        for id in dirty.folderIDs {
            recordIDs.insert(CloudSyncRecordKind.folder.recordName(key: CloudSyncEntityKey.make(id)))
            if let folder = try folderRecord(id) { export.records.append(try Self.cloudFolderRecord(folder.snapshot)) }
        }
        for id in dirty.tagIDs {
            recordIDs.insert(CloudSyncRecordKind.tag.recordName(key: CloudSyncEntityKey.make(id)))
            if let tag = try tagRecord(id) { export.records.append(try Self.cloudTagRecord(tag.snapshot)) }
        }
        // A collection's members are exported by key, so a book changing key or vault state changes it too.
        var collectionIDs = dirty.collectionIDs
        if !dirty.memberBookIDs.isEmpty {
            for collection in try modelContext.fetch(FetchDescriptor<CollectionRecord>())
                where collection.snapshot.bookIDs.contains(where: dirty.memberBookIDs.contains) {
                collectionIDs.insert(collection.collectionID)
            }
        }
        for id in collectionIDs {
            recordIDs.insert(CloudSyncRecordKind.collection.recordName(key: CloudSyncEntityKey.make(id)))
            if let collection = try collectionRecord(id) {
                export.records.append(try Self.cloudCollectionRecord(collection.snapshot, index: index))
            }
        }
        export.scope = .partial(bookKeys: bookKeys, recordIDs: recordIDs)
        tracking.dirty = CloudDirtySet()
        cloudSync = tracking
        return export
    }

    /// The current local versions of these records, to resolve stale applies again.
    func cloudRecords(for envelopes: [CloudSyncEnvelope], token: UInt64) throws -> CloudLibraryExport {
        let tracking = try cloudTracking(token)
        let index = tracking.index
        var export = tracking.export(scope: .partial(bookKeys: [], recordIDs: Set(envelopes.map(\.recordID))))
        var cache: [String: CloudBookRecordCache] = [:]
        for envelope in envelopes {
            if let record = try localCloudRecord(envelope, index: index, cache: &cache) { export.records.append(record) }
        }
        return export
    }

    /// Public books copied into the library with a known digest: iCloud Drive upload candidates.
    func cloudDriveCandidates() throws -> [Book] {
        guard let index = cloudSync?.index else { return [] }
        let copied = BookStorageMode.copied.rawValue
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>(
            predicate: #Predicate { $0.isSecretVault == false && $0.storageModeRaw == copied && $0.contentSHA256 != nil }
        ))
        return books.compactMap { record in
            guard let key = index.publicKey(of: record.bookID), index.representative(key) == record.bookID else { return nil }
            return record.snapshot
        }
    }

    /// Whether `book` is still a public library book with this digest (checked right before publishing).
    func isCloudPublishable(_ id: UUID, contentSHA256: String) throws -> Bool {
        guard let record = try lookup(id) else { return false }
        return !record.isSecretVault && record.contentSHA256?.lowercased() == contentSHA256.lowercased()
    }

    /// Local books for keys (other devices' finished books): a public copy, else a vault copy.
    func cloudBookIDs(forKeys keys: Set<String>) -> [String: UUID] {
        guard let index = cloudSync?.index else { return [:] }
        var result: [String: UUID] = [:]
        for key in keys {
            if let id = index.representative(key) ?? index.vaultIDs[key]?.min(by: { $0.uuidString < $1.uuidString }) {
                result[key] = id
            }
        }
        return result
    }

    /// Synced keys of public books (this device's finished books); vault books have none.
    func cloudBookKeys(forIDs ids: Set<UUID>) -> [UUID: String] {
        guard let index = cloudSync?.index else { return [:] }
        var result: [UUID: String] = [:]
        for id in ids { if let key = index.publicKey(of: id) { result[id] = key } }
        return result
    }

    // MARK: Records

    private static func cloudRecords(for record: BookRecord, book: Book, key: String) throws -> [CloudSyncLocalRecord] {
        var records = [try cloudMetaRecord(book, key: key)]
        if let progress = try cloudProgressRecord(record, key: key) { records.append(progress) }
        for mark in record.bookmarks { records.append(try cloudBookmarkRecord(mark, bookID: book.id, key: key)) }
        for note in record.annotations {
            if let annotation = try cloudAnnotationRecord(note, bookID: book.id, key: key) { records.append(annotation) }
        }
        return records
    }

    private static func cloudMetaRecord(_ book: Book, key: String) throws -> CloudSyncLocalRecord {
        try CloudSyncLocalRecord.make(
            .bookMeta, key: key, payload: CloudBookMetaPayload(book: book, bookKey: key), bookKey: key,
            createdAt: book.addedAt
        )
    }

    private static func cloudProgressRecord(_ record: BookRecord, key: String) throws -> CloudSyncLocalRecord? {
        guard let progress = record.progress else { return nil }
        return try CloudSyncLocalRecord.make(
            .readingProgress, key: key, payload: CloudReadingProgressPayload(bookKey: key, progress: progress),
            bookKey: key, modifiedAt: progress.updatedAt, createdAt: progress.updatedAt
        )
    }

    private static func cloudBookmarkRecord(_ mark: BookmarkRecord, bookID: UUID, key: String) throws -> CloudSyncLocalRecord {
        let bookmark = mark.snapshot(bookID: bookID)
        return try CloudSyncLocalRecord.make(
            .bookmark, key: CloudSyncEntityKey.make(bookmark.id),
            payload: CloudBookmarkPayload(bookmark: bookmark, bookKey: key), bookKey: key, createdAt: bookmark.createdAt
        )
    }

    private static func cloudAnnotationRecord(_ note: AnnotationRecord, bookID: UUID, key: String) throws -> CloudSyncLocalRecord? {
        guard let annotation = note.snapshot(bookID: bookID) else { return nil }
        return try CloudSyncLocalRecord.make(
            .annotation, key: CloudSyncEntityKey.make(annotation.id),
            payload: CloudAnnotationPayload(annotation: annotation, bookKey: key), bookKey: key,
            modifiedAt: annotation.updatedAt, createdAt: annotation.createdAt
        )
    }

    private static func cloudFolderRecord(_ folder: BookFolder) throws -> CloudSyncLocalRecord {
        try CloudSyncLocalRecord.make(
            .folder, key: CloudSyncEntityKey.make(folder.id), payload: folder,
            modifiedAt: folder.updatedAt, createdAt: folder.createdAt
        )
    }

    private static func cloudTagRecord(_ tag: BookTag) throws -> CloudSyncLocalRecord {
        try CloudSyncLocalRecord.make(.tag, key: CloudSyncEntityKey.make(tag.id), payload: tag, createdAt: tag.createdAt)
    }

    /// Members by key; vault members are left out.
    private static func cloudCollectionRecord(_ collection: BookCollection, index: CloudBookIndex) throws -> CloudSyncLocalRecord {
        var seen = Set<String>()
        let keys = collection.bookIDs.compactMap { id -> String? in
            guard let key = index.publicKey(of: id), seen.insert(key).inserted else { return nil }
            return key
        }
        return try CloudSyncLocalRecord.make(
            .collection, key: CloudSyncEntityKey.make(collection.id),
            payload: CloudCollectionPayload(collection: collection, bookKeys: keys),
            modifiedAt: collection.updatedAt, createdAt: collection.createdAt
        )
    }

    /// One public book's synced records, built once per apply or re-resolve.
    private func cloudBookCache(_ key: String, index: CloudBookIndex) throws -> CloudBookRecordCache? {
        guard let id = index.representative(key), let record = try lookup(id) else { return nil }
        let book = record.snapshot
        var cache = CloudBookRecordCache(record: record, key: key)
        cache.insert(try Self.cloudMetaRecord(book, key: key))
        if let progress = try Self.cloudProgressRecord(record, key: key) { cache.insert(progress) }
        for mark in record.bookmarks {
            if cache.bookmarks[mark.bookmarkID] == nil { cache.bookmarks[mark.bookmarkID] = mark }
            cache.insert(try Self.cloudBookmarkRecord(mark, bookID: book.id, key: key))
        }
        for note in record.annotations {
            if cache.annotations[note.annotationID] == nil { cache.annotations[note.annotationID] = note }
            if let annotation = try Self.cloudAnnotationRecord(note, bookID: book.id, key: key) { cache.insert(annotation) }
        }
        return cache
    }

    /// The local version of the record `envelope` names, nil when it does not exist here.
    private func localCloudRecord(
        _ envelope: CloudSyncEnvelope, index: CloudBookIndex, cache: inout [String: CloudBookRecordCache]
    ) throws -> CloudSyncLocalRecord? {
        switch envelope.recordKind {
        case .bookMeta, .readingProgress, .bookmark, .annotation:
            guard let key = envelope.bookKey else { return nil }
            if cache[key] == nil { cache[key] = try cloudBookCache(key, index: index) }
            return cache[key]?.records[envelope.recordID]
        case .folder:
            guard let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .folder), let folder = try folderRecord(id) else { return nil }
            return try Self.cloudFolderRecord(folder.snapshot)
        case .tag:
            guard let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .tag), let tag = try tagRecord(id) else { return nil }
            return try Self.cloudTagRecord(tag.snapshot)
        case .collection:
            guard let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .collection),
                  let collection = try collectionRecord(id) else { return nil }
            return try Self.cloudCollectionRecord(collection.snapshot, index: index)
        case .readingStats, .viewerSettings:
            return nil
        }
    }

    // MARK: Apply

    private enum CloudApplyStep {
        case applied(CloudSyncUnresolvedReferences?)
        case deferred
    }

    /// Applies fetched records in order. Each is compare-and-set: applied only while the local
    /// record still has the digest the journal resolved it against, in this one actor turn, so a
    /// reader save or remote-server progress committed in between is never overwritten; such a
    /// record comes back `.stale` and is resolved again against the current value.
    func applyCloudRecords(_ requests: [CloudSyncApplyRequest], token: UInt64) throws -> [CloudSyncApplyResult] {
        let index = try cloudTracking(token).index
        guard !requests.isEmpty else { return [] }
        applyingCloudRecords = true
        defer { applyingCloudRecords = false }
        var cache: [String: CloudBookRecordCache] = [:]
        var results: [CloudSyncApplyResult] = []
        var changed = false
        for request in requests {
            let envelope = request.envelope
            let current = try localCloudRecord(envelope, index: index, cache: &cache)
            guard current?.digest == request.expectedLocalDigest else {
                results.append(.stale(recordID: envelope.recordID))
                continue
            }
            let step: CloudApplyStep
            do { step = try applyCloudRecord(envelope, index: index, cache: &cache) } catch is DecodingError {
                // A payload this version cannot read does not become readable by retrying.
                results.append(.applied(CloudSyncApplyOutcome(appliedEnvelope: envelope, localDigest: current?.digest)))
                continue
            }
            guard case let .applied(unresolved) = step else {
                results.append(.deferred(recordID: envelope.recordID))
                continue
            }
            changed = true
            let after = try localCloudRecord(envelope, index: index, cache: &cache)
            results.append(.applied(CloudSyncApplyOutcome(
                appliedEnvelope: envelope, localDigest: after?.digest, unresolved: unresolved
            )))
        }
        if changed { try save() }
        return results
    }

    /// Applies one record. A book record updates only its own cache entry, so many records of one
    /// book stay linear; folder and tag changes can touch any book, so they drop the cache.
    private func applyCloudRecord(
        _ envelope: CloudSyncEnvelope, index: CloudBookIndex, cache: inout [String: CloudBookRecordCache]
    ) throws -> CloudApplyStep {
        switch envelope.recordKind {
        case .folder:
            let step = try applyCloudFolder(envelope)
            cache.removeAll()
            return step
        case .tag:
            let step = try applyCloudTag(envelope)
            cache.removeAll()
            return step
        case .collection: return try applyCloudCollection(envelope, index: index)
        case .bookmark, .annotation:
            if envelope.isDeleted {
                let step = try deleteCloudChild(envelope)
                if let key = envelope.bookKey { cache[key]?.remove(envelope) }
                return step
            }
            guard let key = envelope.bookKey, var book = cache[key],
                  (try? requireRecordedTextFile(book.record.bookID)) != nil else { return .deferred }
            let step = try applyCloudChild(envelope, to: &book)
            cache[key] = book
            return step
        case .bookMeta, .readingProgress:
            guard let key = envelope.bookKey, let book = cache[key] else { return .deferred }
            // A book deleted on another device stays here: its file and data are this device's.
            guard !envelope.isDeleted else { return .applied(nil) }
            let record = book.record
            if envelope.recordKind == .bookMeta {
                let unresolved = try applyCloudMeta(envelope.decodePayload(CloudBookMetaPayload.self), to: record)
                cache[key]?.insert(try Self.cloudMetaRecord(record.snapshot, key: key), replacing: true)
                return .applied(unresolved)
            }
            guard (try? requireRecordedTextFile(record.bookID)) != nil else { return .deferred }
            let state = try envelope.decodePayload(CloudReadingProgressPayload.self)
            setProgress(ReadingProgress(
                bookID: record.bookID, byteOffset: state.byteOffset, fraction: state.fraction,
                updatedAt: state.updatedAt ?? envelope.updatedAt
            ), on: record)
            if let progress = try Self.cloudProgressRecord(record, key: key) {
                cache[key]?.insert(progress, replacing: true)
            } else {
                cache[key]?.remove(envelope)
            }
            return .applied(nil)
        case .readingStats, .viewerSettings:
            return .deferred
        }
    }

    /// Folder and tags that do not exist here are reported, not dropped.
    private func applyCloudMeta(_ meta: CloudBookMetaPayload, to book: BookRecord) throws -> CloudSyncUnresolvedReferences {
        var unresolved = CloudSyncUnresolvedReferences()
        let title = meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { book.title = title }
        if let folderID = meta.folderID {
            if try folderRecord(folderID) != nil { book.folderID = folderID } else { unresolved.folderID = folderID }
        } else {
            book.folderID = nil
        }
        var tags: [UUID] = []
        for tag in meta.tagIDs {
            if try tagRecord(tag) != nil { tags.append(tag) } else { unresolved.tagIDs.append(tag) }
        }
        book.tagIDs = tags
        book.seriesTitle = meta.seriesTitle
        book.seriesIndex = meta.seriesIndex
        book.author = meta.author
        return unresolved
    }

    private func applyCloudChild(_ envelope: CloudSyncEnvelope, to cache: inout CloudBookRecordCache) throws -> CloudApplyStep {
        let book = cache.record
        if envelope.recordKind == .bookmark {
            let bookmark = try envelope.decodePayload(CloudBookmarkPayload.self).bookmark(bookID: book.bookID)
            let mark = upsertBookmark(bookmark, on: book, existing: cache.bookmarks[bookmark.id])
            cache.bookmarks[bookmark.id] = mark
            cache.insert(try Self.cloudBookmarkRecord(mark, bookID: book.bookID, key: cache.key), replacing: true)
            return .applied(nil)
        }
        let annotation = try envelope.decodePayload(CloudAnnotationPayload.self).annotation(bookID: book.bookID)
        let id = annotation.id
        let note: AnnotationRecord
        if let existing = cache.annotations[id] {
            existing.update(from: annotation)
            note = existing
        } else {
            // `annotationID` is unique, so this lookup is indexed.
            var descriptor = FetchDescriptor<AnnotationRecord>(predicate: #Predicate { $0.annotationID == id })
            descriptor.fetchLimit = 1
            // The same ID on another local book is left alone.
            guard try modelContext.fetch(descriptor).first == nil else { return .applied(nil) }
            note = AnnotationRecord(annotation)
            modelContext.insert(note)
            note.book = book
            cache.annotations[id] = note
        }
        if let record = try Self.cloudAnnotationRecord(note, bookID: book.bookID, key: cache.key) {
            cache.insert(record, replacing: true)
        } else {
            cache.remove(envelope)
        }
        return .applied(nil)
    }

    private func deleteCloudChild(_ envelope: CloudSyncEnvelope) throws -> CloudApplyStep {
        if envelope.recordKind == .bookmark {
            guard let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .bookmark) else { return .applied(nil) }
            let marks = try modelContext.fetch(FetchDescriptor<BookmarkRecord>(predicate: #Predicate { $0.bookmarkID == id }))
            for mark in marks where mark.book?.isSecretVault != true { modelContext.delete(mark) }
        } else {
            guard let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .annotation) else { return .applied(nil) }
            let notes = try modelContext.fetch(FetchDescriptor<AnnotationRecord>(predicate: #Predicate { $0.annotationID == id }))
            for note in notes where note.book?.isSecretVault != true { modelContext.delete(note) }
        }
        return .applied(nil)
    }

    private func applyCloudFolder(_ envelope: CloudSyncEnvelope) throws -> CloudApplyStep {
        if envelope.isDeleted {
            if let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .folder) { try deleteFolder(id) }
            return .applied(nil)
        }
        var folder = try envelope.decodePayload(BookFolder.self)
        let records = try modelContext.fetch(FetchDescriptor<FolderRecord>())
        if let parent = folder.parentID, records.contains(where: { $0.folderID == parent }) {
            // Concurrent moves on two devices can form a cycle or exceed the depth limit.
            var root = folder
            root.parentID = nil
            let tree = LibraryOrganizer.FolderTree(records.map(\.snapshot).filter { $0.id != folder.id } + [root])
            if !tree.canMoveFolder(folder.id, to: parent) { folder.parentID = nil }
        }
        if let existing = records.first(where: { $0.folderID == folder.id }) {
            existing.update(from: folder)
        } else {
            modelContext.insert(FolderRecord(folder))
        }
        return .applied(nil)
    }

    private func applyCloudTag(_ envelope: CloudSyncEnvelope) throws -> CloudApplyStep {
        if envelope.isDeleted {
            if let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .tag) { try deleteTag(id) }
            return .applied(nil)
        }
        let tag = try envelope.decodePayload(BookTag.self)
        if let existing = try tagRecord(tag.id) {
            existing.name = tag.name
            existing.colorHex = tag.colorHex
        } else {
            modelContext.insert(TagRecord(tag))
        }
        return .applied(nil)
    }

    /// Members whose book is not here are reported, so the journal keeps them for local edits
    /// and applies the collection again once the book arrives.
    private func applyCloudCollection(_ envelope: CloudSyncEnvelope, index: CloudBookIndex) throws -> CloudApplyStep {
        if envelope.isDeleted {
            if let id = CloudSyncEntityKey.id(in: envelope.recordID, kind: .collection) { try deleteCollection(id) }
            return .applied(nil)
        }
        let payload = try envelope.decodePayload(CloudCollectionPayload.self)
        var unresolved = CloudSyncUnresolvedReferences()
        var seen = Set<UUID>()
        var members: [UUID] = []
        for key in payload.bookKeys {
            if let id = index.representative(key) {
                if seen.insert(id).inserted { members.append(id) }
            } else if !unresolved.bookKeys.contains(key) {
                unresolved.bookKeys.append(key)
            }
        }
        let existing = try collectionRecord(payload.id)
        if let existing {
            // Vault members are never uploaded, so the cloud list cannot speak for them.
            for id in existing.snapshot.bookIDs where index.vaultByBookID[id] == true && seen.insert(id).inserted {
                members.append(id)
            }
        }
        let collection = BookCollection(
            id: payload.id, name: payload.name, bookIDs: members,
            createdAt: payload.createdAt, updatedAt: payload.updatedAt
        )
        if let existing { existing.update(from: collection) } else { modelContext.insert(CollectionRecord(collection)) }
        return .applied(unresolved)
    }
}
