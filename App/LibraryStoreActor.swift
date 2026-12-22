import ArchiveKit
import Darwin
import Foundation
import OSLog
import ReaderCore
import SwiftData
import TextEngine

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

private struct VaultTransferRecoveryError: LocalizedError {
    let pending: [UUID]
    let underlying: any Error

    var errorDescription: String? { underlying.localizedDescription }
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
    var restoredBookIDs: [UUID: UUID] = [:]
    var unverifiedPositions = 0
    var skippedCompletions = 0
    var vaultConflictBookIDs: Set<UUID> = []
    var annotationConflicts = 0
    var textRecoveryPending = 0
}

@ModelActor
actor LibraryStoreActor {
    private static let logger = Logger(subsystem: "com.local.textview", category: "storage")
    private var failedReplays = Set<UUID>()
    private var onBookOpened: (@Sendable (UUID) -> Void)?
    private var cloudSync: CloudSyncTracking?
    private var applyingCloudRecords = false

    func initialCatalog(onBookOpened handler: @escaping @Sendable (UUID) -> Void) throws -> CatalogSnapshot {
        onBookOpened = handler
        do { return try catalogSnapshot() } catch {
            throw LibraryOpeningError(failure: .catalogRead, underlying: error)
        }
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
            guard let recovery = error as? VaultTransferRecoveryError,
                  recovery.pending.allSatisfy({ vaultTransferIsIsolated($0) }) else {
                throw LibraryOpeningError(failure: .vaultRepair, underlying: error)
            }
            Self.logger.error("Vault transfer recovery will retry on the next library open.")
        }
        do { try repairMismatchedVaultFlags() } catch {
            throw LibraryOpeningError(failure: .vaultRepair, underlying: error)
        }
        reconcileDeletionCleanup()
        let initialInventory: LibraryInventory
        if publicationReady, let reconciled = await reconcileImports() {
            initialInventory = reconciled
        } else {
            initialInventory = LibraryInventory(unfinishedImports: true)
        }
        discardUnjournaledTextPreparations()
        await reconcileTextReplacements()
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
            // LiveContainer external storage can refuse cross-container moves.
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
            Self.logger.error("Install coordination failed (\(coordinationError.domain, privacy: .public) \(coordinationError.code)); installing directly.")
            install(verified.file, destination)
        }
        if let outcome { result = try outcome.get() }
        else { throw conflict }
        if result.format == .epub { CoverStore.replace(for: result.id, jpeg: verified.coverJPEG) }
        journal.discard()
        return result
    }

    func reconcileImports() async -> LibraryInventory? {
        do {
            return try await replayImports()
        } catch {
            Self.logger.error("Import cleanup could not finish: \(String(describing: error), privacy: .private)")
            return nil
        }
    }

    private func replayImports() async throws -> LibraryInventory {
        let incoming = try LibraryPaths.incoming(create: true)
        let staging = try LibraryPaths.privateStaging(create: true)
        let stagedEntries = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        let entries = try FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil)
        var cleanup = ImportReplayCleanup()
        var unfinished = false
        for file in entries {
            guard let transaction = ImportJournal.transaction(at: file, extensionName: "json"),
                  cleanup.claim(transaction, isActive: ImportTransactions.isActive(transaction)) else { continue }
            do {
                let journal = try ImportJournal.read(file, transaction: transaction)
                let destination = try BookFileAccess.managedURL(for: journal.book)
                guard journal.sha256 != nil else { throw FileImportError.recoveryConflict(journal.bookID) }
                let existing = try lookup(journal.bookID)
                if let existing, existing.isSecretVault || existing.storageMode == .linked {
                    throw FileImportError.recoveryConflict(journal.bookID)
                }
                if let existing, journal.replacesMissing, existing.format != journal.book.format {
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
                let destinationExists = try LibraryPaths.itemExists(destination)
                let candidate = try journal.candidate(destination: destination, incoming: incoming, staging: staging)
                let step = try ImportReplayStep(
                    journalPath: journal.book.relativePath, replacesMissing: journal.replacesMissing,
                    recordPath: existing?.relativePath,
                    recordFileMissing: { try existing.map { try storedFileSize($0.snapshot) == nil } ?? true },
                    destinationExists: destinationExists, candidateExists: { try LibraryPaths.itemExists(candidate) }
                )
                if step == .conflict { throw FileImportError.recoveryConflict(journal.bookID) }
                if step == .discard {
                    journal.discard()
                    continue
                }
                if step == .checkInstalled {
                    let destinationIdentity = try await ImportContentValidator.offWriter {
                        try journal.verifiedIdentity(at: destination)
                    }
                    try withVerifiedIdentity(at: destination, expected: destinationIdentity, bookID: journal.bookID) { file in
                        _ = file
                        }
                        if journal.book.format == .epub,
                   existing?.format == .epub, existing?.relativePath == journal.book.relativePath {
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
                } else if step == .indexInstalled {
                    let verified = try await RecoveryContentCheck.snapshot(
                        destination, for: journal.book, expectedDigest: journal.sha256
                    )
                    defer { verified.discard() }
                    try Task.checkCancellation()
                    try commitSnapshot(verified, indexing: journal.book, replacing: existing)
                } else {
                    let verified = try await Self.verifyReplay(journal, at: candidate, staging: staging)
                    cleanup.keepStagedCopy(transaction)
                    try Task.checkCancellation()
                    do {
                        _ = try installStaged(journal, verified: verified, rollBackToStagedOnSaveFailure: false)
                    } catch FileImportError.alreadyPresent, FileImportError.formatMismatch,
                            LibraryStoreError.duplicateID, LibraryStoreError.bookNotFound {
                        if ImportReplayCleanup.mayRemoveVerifiedFile(verified.file, readFrom: candidate) {
                            ImportJournal.removeRegularFile(verified.file)
                        }
                        throw FileImportError.recoveryConflict(journal.bookID)
                    }
                }
                journal.discard()
                failedReplays.remove(transaction)
            } catch FileImportError.recoveryConflict {
                cleanup.keepStagedCopy(transaction)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unfinished = true
                failedReplays.insert(transaction)
                cleanup.keepStagedCopy(transaction)
                Self.logger.error("Interrupted import could not reconcile: \(String(describing: error), privacy: .private)")
            }
        }
        func removeUnowned(_ files: [URL], in location: ImportReplayCleanup.Location) {
            for file in files {
                guard let transaction = ImportJournal.transaction(at: file, extensionName: "part"),
                      cleanup.mayRemovePart(
                          of: transaction, in: location, isActive: { ImportTransactions.isActive(transaction) },
                          hasJournal: {
                              (try? LibraryPaths.itemExists(ImportJournal.metadataFile(for: transaction, in: incoming))) != false
                          }
                      ) else { continue }
                ImportJournal.removeRegularFile(file)
            }
        }
        removeUnowned(entries, in: .incoming)
        removeUnowned(stagedEntries, in: .privateStaging)
        var result = try await scanInventory(pruneCovers: true)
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

    func inventory() async throws -> LibraryInventory {
        try reconcileBackupPublications()
        return try await scanInventory(pruneCovers: false)
    }

    private struct InventoryBook {
        let id: UUID
        let relativePath: String
        let format: BookFormat
        let isPublicCopy: Bool
    }

    private func scanInventory(pruneCovers: Bool) async throws -> LibraryInventory {
        let deletion = reconcileDeletionCleanup()
        var fetch = FetchDescriptor<BookRecord>()
        fetch.propertiesToFetch = [\.bookID, \.relativePath, \.formatRaw, \.storageModeRaw, \.isSecretVault]
        let books = Dictionary(uniqueKeysWithValues: try modelContext.fetch(fetch).map { record in
            (record.bookID, InventoryBook(
                id: record.bookID, relativePath: record.relativePath, format: record.format,
                isPublicCopy: record.storageMode == .copied && !record.isSecretVault
            ))
        })
        if pruneCovers { CoverStore.removeOrphans(keeping: Set(books.keys)) }
        let paths = Set(books.values.lazy.map(\.relativePath))
        var result = LibraryInventory()
        let incoming = try LibraryPaths.incoming(create: true)
        let staging = try LibraryPaths.privateStaging(create: true)
        let pending = try pendingJournals(in: incoming)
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
        for book in books.values where book.isPublicCopy {
            if !Self.hasPresentRegularFile(for: book, in: regularFilesByName) {
                result.missing.insert(book.id)
            }
        }
        for journal in journals {
            guard let book = books[journal.bookID], book.isPublicCopy, book.format == journal.book.format,
                  try ImportReplayStep.lostToInstalledReplacement(
                      journalPath: journal.book.relativePath, replacesMissing: journal.replacesMissing,
                      recordPath: book.relativePath, recordFileMissing: { result.missing.contains(book.id) },
                      candidateExists: {
                          try LibraryPaths.itemExists(journal.candidate(
                              destination: BookFileAccess.managedURL(for: journal.book),
                              incoming: incoming, staging: staging
                          ))
                      }
                  ) else { continue }
            conflicts.insert(journal.bookID)
        }
        for (name, entry) in regularFilesByName {
            let file = entry.url
            let extensionName = file.pathExtension
            let path = "Library/\(name)"
            guard let format = BookFormat(importableExtension: extensionName),
                  let id = ImportJournal.transaction(at: file, extensionName: extensionName),
                  !paths.contains(path), books[id] == nil || result.missing.contains(id),
                  !deletion.fenced.contains(id), entry.size > 0 else { continue }
            if let journals = journalsByBook[id], journals.contains(where: { $0.book.relativePath != path }) {
                conflicts.insert(id)
                continue
            }
            // An unreadable journal can hide which files must not be adopted.
            guard !pending.hasUnreadable, !deletion.hasUnknownPending else { continue }
            result.orphans.append(Book(id: id, title: name, format: format, relativePath: path, fileSizeBytes: entry.size))
        }
        result.orphans.sort { $0.relativePath < $1.relativePath }
        result.showRecoveryConflicts(conflicts)
        return result
    }

    private static func hasPresentRegularFile(
        for book: InventoryBook, in files: [String: (url: URL, size: UInt64)]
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
        try commitSnapshot(verified, indexing: indexed, replacing: existing)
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
        _ verified: RecoveryContentCheck.VerifiedFile, indexing book: Book, replacing existing: BookRecord?
    ) throws {
        try Self.replaceOriginal(with: verified, bookID: book.id) { _ = try indexImport(book, replacing: existing) }
        if book.format == .epub { CoverStore.replace(for: book.id, jpeg: verified.content.coverJPEG) }
    }

    // The original path must keep a complete book even if recording it fails.
    static func replaceOriginal(
        with verified: RecoveryContentCheck.VerifiedFile, bookID: UUID, record: () throws -> Void
    ) throws {
        let destination = verified.original
        let conflict = FileImportError.recoveryConflict(bookID)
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
                try record()
            }
        }
        if let outcome { try outcome.get() }
        else if let coordinationError { throw coordinationError }
        else { throw conflict }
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

    func duplicateCandidates(size: UInt64, format: BookFormat, mode: BookStorageMode) throws -> [Book] {
        let target = Int64(clamping: size)
        let formatRaw = format.rawValue
        let modeRaw = mode.rawValue
        let descriptor = FetchDescriptor<BookRecord>(
            predicate: #Predicate {
                $0.fileSizeBytes == target && $0.formatRaw == formatRaw &&
                    $0.storageModeRaw == modeRaw && $0.isSecretVault == false
            }
        )
        return try modelContext.fetch(descriptor).map(\.snapshot)
    }

    // Deletes and vault moves can invalidate a match while its file is hashed.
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
        let book = try recordedProgressBook(id)
        return ReadingSelection(book: book.snapshot, progress: book.progress)
    }

    func recordedProgressBook(_ id: UUID, replayingReplacement _: Bool = false) throws -> BookRecord {
        try requireRecordedTextFile(id)
        return try require(id)
    }

    private func requireRecordedTextFile(_ id: UUID) throws {
        let hasJournal: Bool
        do {
            hasJournal = try TextConversionPaths.store(create: false).journalExists(bookID: id.uuidString)
        } catch let error as NSError where LibraryPaths.isMissing(error)
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue)) {
            return
        } catch {
            throw LibraryStoreError.textRecoveryPending
        }
        if hasJournal { throw LibraryStoreError.textRecoveryPending }
    }

    func updateProgress(_ progress: ReadingProgress, checkingCompletion: Bool) throws -> Date? {
        try Task.checkCancellation()
        let book = try recordedProgressBook(progress.bookID)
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

    enum TextConversionState: Sendable, Equatable {
        case none
        case committed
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
            journal = proposed.replacing(fileNamed: file.lastPathComponent)
            guard let destination = journal.destinationURL(in: try LibraryPaths.directory(create: false)),
                  LibraryPaths.isSameLocation(destination, file) else {
                throw FileImportError.recoveryConflict(id)
            }
            plan = try remapPlan(for: book, remap: remap)
        } catch {
            Self.abandonUnjournaled(abandon)
            throw error
        }
        do {
            try backups.writeJournal(journal)
        } catch {
            Self.abandonUnjournaled(abandon)
            throw error
        }
        do {
            // Abandonment is safe only because the replacement cannot throw after rename.
            try withVerifiedIdentity(at: file, expected: expected, bookID: id, access: .replace) { try replace($0) }
        } catch {
            do {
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

    private static func abandonUnjournaled(_ abandon: () throws -> Void) {
        do {
            try abandon()
        } catch {
            logger.error("An unjournaled TXT replacement attempt could not be cleaned up; launch retries it.")
        }
    }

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

    private func remapPlan(
        for book: BookRecord, keepingDates: Bool = false, remap: ([UInt64]) throws -> [UInt64]
    ) throws -> TextRemapPlan {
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
            if !keepingDates { moved.updatedAt = Date() }
            plan.annotations.append((record, moved))
        }
        return plan
    }

    private func apply(
        _ plan: TextRemapPlan, journal: TextConversionJournal, to book: BookRecord, keepingDates: Bool = false
    ) throws {
        let size = journal.toByteCount
        book.fileSizeBytes = Int64(clamping: size)
        book.preferredEncodingID = journal.toEncodingID
        book.contentSHA256 = journal.toSHA256
        book.lastTextReplacementID = journal.transactionID
        if let progress = plan.progress {
            let offset = min(progress, size)
            let now = Date()
            let updatedAt = book.progressUpdatedAt.map { keepingDates ? $0 : max(now, $0.addingTimeInterval(0.001)) } ?? now
            setProgress(ReadingProgress(
                bookID: book.bookID, byteOffset: offset, fraction: size > 0 ? Double(offset) / Double(size) : 0,
                updatedAt: updatedAt
            ), on: book)
        }
        for (record, offset) in plan.bookmarks { record.byteOffset = Int64(clamping: min(offset, size)) }
        for (record, annotation) in plan.annotations { record.update(from: annotation) }
        try save()
    }

    // Conversions create these before their journal, so only an opening without a live session may discard them.
    private func discardUnjournaledTextPreparations() {
        guard let backups = try? TextConversionPaths.store(create: false) else { return }
        for id in backups.preparingBookIDs() where !backups.hasJournal(bookID: id) {
            do {
                try backups.discardPreparation(bookID: id)
            } catch {
                Self.logger.error("An interrupted TXT conversion could not be cleaned up; it is retried next launch.")
            }
        }
        for id in backups.restoreCopyBookIDs() where !backups.hasJournal(bookID: id) {
            do {
                try backups.removeRestoreCopy(bookID: id)
            } catch {
                Self.logger.error("An interrupted TXT restore copy could not be removed; it is retried next launch.")
            }
        }
    }

    func reconcileTextReplacements() async {
        guard let backups = try? TextConversionPaths.store(create: false) else { return }
        for journal in backups.journals() {
            await reconcile(journal, backups: backups)
        }
    }

    func reconcileTextReplacement(for id: UUID) async {
        guard let backups = try? TextConversionPaths.store(create: false),
              let journal = backups.journal(bookID: id.uuidString) else { return }
        await reconcile(journal, backups: backups)
    }

    private func reconcile(_ journal: TextConversionJournal, backups: TextUTF8BackupStore) async {
        do {
            try Task.checkCancellation()
            guard backups.journal(bookID: journal.bookID) == journal else { return }
            let library = try LibraryPaths.directory(create: false)
            guard let staging = journal.stagingURL(in: library) else {
                Self.logger.error("A TXT replacement journal names no valid file; it and its backup are kept.")
                return
            }
            guard let id = UUID(uuidString: journal.bookID), let book = try lookup(id) else {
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
            let recorded = book.lastTextReplacementID == journal.transactionID
            let backup = backups.backupURL(for: journal.bookID)
            let verified = try await ImportContentValidator.offWriter {
                () -> (FileIdentity, TextConversionJournal.Resolution, (TextOffsetRemapper, FileIdentity)?) in
                let (identity, resolution) = try CoordinatedFileRead.read(file) { input, _ in
                    guard LibraryPaths.isSameLocation(input, file), let identity = try FileIdentity(of: input),
                          identity.size == journal.toByteCount || identity.size == journal.fromByteCount,
                          let digest = try FileDigest.sha256(at: input, byteCount: identity.size),
                          try FileIdentity(of: input) == identity else { throw LibraryStoreError.textRecoveryPending }
                    return (identity, journal.resolve(
                        fileSHA256: digest.map { String(format: "%02x", $0) }.joined(), recordApplied: recorded
                    ))
                }
                guard resolution == .apply else { return (identity, resolution, nil) }
                guard let backupIdentity = try FileIdentity(of: backup) else { throw LibraryStoreError.textRecoveryPending }
                let remapper = try backups.verifiedRemapper(for: journal)
                guard try FileIdentity(of: backup) == backupIdentity else { throw LibraryStoreError.textRecoveryPending }
                return (identity, resolution, (remapper, backupIdentity))
            }
            try Task.checkCancellation()
            guard backups.journal(bookID: journal.bookID) == journal, let current = try lookup(id),
                  (current.lastTextReplacementID == journal.transactionID) == recorded,
                  LibraryPaths.isSameLocation(try BookFileAccess.managedURL(for: current.snapshot), file) else { return }
            let (identity, resolution, verifiedBackup) = verified
            try withVerifiedIdentity(at: file, expected: identity, bookID: id) { _ in
                switch resolution {
                case .apply:
                    guard let (remapper, backupIdentity) = verifiedBackup,
                          try FileIdentity(of: backup) == backupIdentity else { throw LibraryStoreError.textRecoveryPending }
                    let plan = try remapPlan(for: current) { offsets in
                        try journal.kind == .convert
                            ? remapper.utf8Offsets(forSourceOffsets: offsets)
                            : remapper.sourceOffsets(forUTF8Offsets: offsets)
                    }
                    try apply(plan, journal: journal, to: current)
                    try finish(journal, file: file, backups: backups)
                case .alreadyApplied:
                    try finish(journal, file: file, backups: backups)
                case .abandon:
                    try TextUTF8Converter.removeStaging(for: file, transactionID: journal.transactionID)
                    if journal.kind == .convert {
                        try backups.discardPreparation(bookID: journal.bookID)
                    } else {
                        try backups.removePreparedCopies(bookID: journal.bookID)
                    }
                    try backups.removeJournal(bookID: journal.bookID)
                case .conflict:
                    Self.logger.error("A TXT file replacement is unresolved; its journal and backup are kept.")
                }
            }
        } catch is CancellationError {
        } catch {
            Self.logger.error("A TXT file replacement could not be reconciled: \(String(describing: error), privacy: .private)")
        }
    }

    func addBookmark(_ bookmark: Bookmark) throws -> Bool {
        try requireRecordedTextFile(bookmark.bookID)
        let book = try require(bookmark.bookID)
        let offset = Int64(clamping: normalizedBookmarkOffset(bookmark.byteOffset, for: book))
        guard !book.bookmarks.contains(where: { $0.byteOffset == offset && $0.bookmarkID != bookmark.id }) else { return false }
        upsertBookmark(bookmark, on: book)
        try save()
        return true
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

    func updateBookMetadata(
        id: UUID, title: String, author: String?, seriesTitle: String?, seriesIndex: Double?,
        authorization: VaultAuthorization? = nil
    ) throws -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LibraryStoreError.emptyTitle }
        if let seriesIndex, !seriesIndex.isFinite || seriesIndex < 0 { throw CocoaError(.formatting) }
        let book = try require(id)
        guard book.isSecretVault == (authorization != nil) else { throw LibraryOrganizationError.vaultLocked }
        try authorization?.check()
        let seriesChanged = book.seriesTitle != seriesTitle
        if book.title != trimmed || book.author != author || seriesChanged || book.seriesIndex != seriesIndex {
            book.title = trimmed
            book.author = author
            book.seriesTitle = seriesTitle
            book.seriesIndex = seriesIndex
            try save()
        }
        return seriesChanged
    }

    func clearLastOpened(_ id: UUID) throws {
        let book = try require(id)
        guard !book.isSecretVault else { throw LibraryOrganizationError.vaultLocked }
        if book.lastOpenedAt != nil {
            book.lastOpenedAt = nil
            try save()
        }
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
        let bookSettings = try viewerSettingsOverrideRecords(forBooks: deletedIDs)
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
            reconcileDeletionCleanup()
            throw error
        }
        RemoteProgressSyncService.didRemove(deletedIDs)
        let textBackups = try? TextConversionPaths.store(create: false)
        for snapshot in snapshots {
            if snapshot.format == .plainText, let textBackups {
                let key = snapshot.id.uuidString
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

    func applyBackupMetadata(
        _ backup: LibraryBackupSnapshot, includeSettings: Bool, books allBooks: [BookRecord],
        verifiedDigests: [UUID: String], allowsVault: Bool
    ) throws -> BackupRestoreSummary {
        struct AnnotationSource: Hashable {
            let bookID: UUID
            let annotationID: UUID
        }
        // A hidden UUID must not block a match to a public copy.
        let books = allowsVault ? allBooks : allBooks.filter { !$0.isSecretVault }
        let localFolders = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(FetchDescriptor<FolderRecord>()).map { ($0.folderID, $0) }
        )
        var tagIDs = Set(try modelContext.fetch(FetchDescriptor<TagRecord>()).map(\.tagID))
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.bookID, $0) })
        let textBackups = try? TextConversionPaths.store(create: false)
        let pendingText = Set(books.filter { textBackups?.hasJournal(bookID: $0.bookID.uuidString) == true }.map(\.bookID))
        let outcomes = BackupRestoreMatching.match(
            entries: backup.books.map(BackupRestoreMatching.Candidate.init),
            locals: books.map { Self.restoreCandidate($0, digest: verifiedDigests[$0.bookID]) }
        )
        let annotatedEntries = Set(backup.annotations.map(\.bookID))
        var result = BackupRestoreSummary()
        var restoredBooks: [UUID: BookRecord] = [:]
        var positionalBooks: [UUID: BookRecord] = [:]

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
            if includeSettings, !offsetsBlocked, contentVerified { book.preferredEncodingID = entry.preferredEncodingID }
            if includeSettings, book.customVoiceID == nil { book.customVoiceID = entry.customVoiceID }
            if book.folderID == nil, let folderID = entry.folderID, folderIDs.contains(folderID) {
                book.folderID = folderID
            }
            let addedTags = entry.tagIDs.filter { tagIDs.contains($0) && !book.tagIDs.contains($0) }
            if !addedTags.isEmpty { book.tagIDs += addedTags }
            if book.seriesTitle == nil, book.seriesIndex == nil {
                book.seriesTitle = entry.seriesTitle
                book.seriesIndex = entry.seriesIndex
            }
            if book.author == nil { book.author = entry.author }
            if restoredBooks[entry.bookID] == nil { restoredBooks[entry.bookID] = book }
            guard !offsetsBlocked else { return }
            result.matched += 1
            guard contentVerified else {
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
                // A locked restore must not reveal a hidden annotation ID collision.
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
    // Books moved in or out of the vault after the backup keep their files, so the files decide.
    func reconcileRestoredStore() throws {
        do {
            try repairMismatchedVaultFlags()
            let fenced = reconcileDeletionCleanup().fenced
            let secret = try LibraryPaths.secretDirectory(create: true)
            let vaultFiles = try FileManager.default.contentsOfDirectory(at: secret, includingPropertiesForKeys: nil)
            for record in try modelContext.fetch(FetchDescriptor<BookRecord>()) where record.storageMode == .copied {
                let book = record.snapshot
                let moved = Self.vaultDestination(for: book, intoVault: !book.isSecretVault)
                guard let expected = try? BookFileAccess.managedURL(for: book),
                      let alternate = try? BookFileAccess.managedURL(for: moved) else { continue }
                guard try !LibraryPaths.itemExists(expected), try LibraryPaths.regularSize(alternate) != nil else { continue }
                record.relativePath = moved.relativePath
                record.isSecretVault = moved.isSecretVault
            }
            for file in vaultFiles {
                let name = file.lastPathComponent
                guard let format = BookFormat(importableExtension: file.pathExtension),
                      let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                      name == "\(id.uuidString).\(file.pathExtension)", !fenced.contains(id), try lookup(id) == nil,
                      let size = try LibraryPaths.regularSize(file), size > 0,
                      let digest = try FileDigest.sha256(at: file, byteCount: size, allowCancellation: false) else { continue }
                modelContext.insert(BookRecord(Book(
                    id: id, title: name, format: format, relativePath: "Library/.secret/" + name,
                    fileSizeBytes: size, contentSHA256: Self.hexadecimal(digest), isSecretVault: true
                )))
            }
            if modelContext.hasChanges { try save() }
            for record in try modelContext.fetch(FetchDescriptor<BookRecord>()) where record.storageMode == .copied {
                try matchRestoredRecordToFile(record)
            }
        } catch {
            modelContext.rollback()
            throw LibraryOpeningError(failure: .vaultRepair, underlying: error)
        }
    }

    // A file replaced after the backup no longer has the size, encoding or offsets the old record describes.
    // Dates stay as they were so that newer iCloud positions and notes still win over the restored ones.
    private func matchRestoredRecordToFile(_ record: BookRecord) throws {
        guard let file = try? BookFileAccess.managedURL(for: record.snapshot),
              let size = try LibraryPaths.regularSize(file), size > 0 else { return }
        let backups = record.format == .plainText ? try? TextConversionPaths.store(create: false) : nil
        let key = record.bookID.uuidString
        if let backups, backups.hasJournal(bookID: key) { return }
        let conversion = backups.flatMap { $0.hasBackup(bookID: key) ? try? $0.info(bookID: key) : nil }
        guard size != UInt64(clamping: record.fileSizeBytes) || conversion != nil,
              let digest = try FileDigest.sha256(at: file, byteCount: size, allowCancellation: false) else { return }
        let sha256 = Self.hexadecimal(digest)
        guard record.contentSHA256?.lowercased() != sha256 else { return }
        if let backups, let conversion, conversion.utf8SHA256 == sha256,
           UInt64(clamping: record.fileSizeBytes) == conversion.sourceByteCount,
           record.contentSHA256.map({ $0.lowercased() == conversion.sourceSHA256 }) ?? true,
           let remapper = try? backups.verifiedRemapper(bookID: key),
           let plan = try? remapPlan(for: record, keepingDates: true, remap: { try remapper.utf8Offsets(forSourceOffsets: $0) }) {
            try apply(plan, journal: TextConversionJournal(
                kind: .convert, bookID: key, transactionID: UUID(), fromByteCount: conversion.sourceByteCount,
                fromSHA256: conversion.sourceSHA256, toByteCount: size, toSHA256: sha256,
                toEncodingID: TextEncodingKind.utf8.rawValue
            ), to: record, keepingDates: true)
            return
        }
        let progress = record.progress
        record.fileSizeBytes = Int64(clamping: size)
        record.contentSHA256 = sha256
        if record.format == .plainText {
            record.preferredEncodingID = nil
            if let progress {
                setProgress(ReadingProgress(
                    bookID: record.bookID, byteOffset: min(UInt64(progress.fraction * Double(size)), size),
                    fraction: progress.fraction, updatedAt: progress.updatedAt
                ), on: record)
            }
        }
        try save()
    }

    private static func hexadecimal(_ digest: Data) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    // V2 stores could set the vault flag without moving the file.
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

    func reconcileVaultTransfers(allowCancellation: Bool = true) throws {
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
                try removeOwnedVaultMoveCopies(for: id)
                let alternateCopy = try FileIdentity(of: alternate)
                let step = try VaultTransferRecoveryStep(
                    inVault: book.isSecretVault, fileExists: LibraryPaths.regularSize(destination) != nil,
                    alternateExists: alternateCopy != nil,
                    alternateDuplicatesFile: { try Self.hasSameContent(alternate, destination, allowCancellation: allowCancellation) }
                )
                switch step {
                case .retire:
                    break
                case .protect:
                    if !book.isSecretVault, let alternateCopy, let original = try FileIdentity(of: destination),
                       try Self.hasSameContent(destination, alternate, allowCancellation: allowCancellation) {
                        try withVerifiedIdentity(at: alternate, expected: alternateCopy, bookID: id, access: .delete) {
                            guard try FileIdentity(of: destination) == original else {
                                throw LibraryOrganizationError.vaultTransferPending
                            }
                            try FileManager.default.removeItem(at: $0)
                        }
                    }
                case .moveIntoPlace:
                    try moveVaultFile(
                        alternate, to: destination, bookID: id, intoVault: book.isSecretVault,
                        allowCancellation: allowCancellation
                    )
                case .removeExposedCopy:
                    guard let alternateCopy else { throw LibraryOrganizationError.vaultTransferPending }
                    try withVerifiedIdentity(at: alternate, expected: alternateCopy, bookID: id, access: .delete) {
                        try FileManager.default.removeItem(at: $0)
                    }
                case .keepPending:
                    throw LibraryOrganizationError.vaultTransferPending
                }
                if step != .retire {
                    try Self.setVaultProtection(at: destination, inVault: book.isSecretVault)
                    try Self.protectOriginalTextBackup(for: book, inVault: book.isSecretVault)
                }
                if book.isSecretVault, try LibraryPaths.itemExists(alternate) {
                    throw LibraryOrganizationError.vaultTransferPending
                }
            } catch {
                remaining.append(id)
                if firstError == nil { firstError = error }
            }
        }
        do {
            if remaining.isEmpty {
                try FileManager.default.removeItem(at: journalURL)
                if let copiesURL = try? vaultCopiesURL() { try? FileManager.default.removeItem(at: copiesURL) }
            } else if remaining.count != ids.count {
                try JSONEncoder().encode(remaining).write(
                    to: journalURL, options: [.atomic, .completeFileProtection]
                )
            }
        } catch {
            // Replaying an already finished transfer is harmless, so only the remaining books are affected.
            throw VaultTransferRecoveryError(pending: remaining, underlying: firstError ?? error)
        }
        if let firstError { throw VaultTransferRecoveryError(pending: remaining, underlying: firstError) }
    }

    // A failed transfer can leave vault content outside the vault or without vault protection.
    private func vaultTransferIsIsolated(_ id: UUID) -> Bool {
        do {
            guard let record = try lookup(id), record.isSecretVault else { return true }
            let book = record.snapshot
            let file = try BookFileAccess.managedURL(for: book)
            let exposed = try BookFileAccess.managedURL(for: Self.vaultDestination(for: book, intoVault: false))
            guard try !LibraryPaths.itemExists(exposed),
                  try !LibraryPaths.itemExists(Self.vaultMoveCopy(nextTo: exposed)),
                  try Self.hasVaultProtection(file) else { return false }
            guard book.format == .plainText else { return true }
            let backup = try TextConversionPaths.store(create: false).backupURL(for: book.id.uuidString)
            return try LibraryPaths.regularSize(backup) == nil || Self.hasVaultProtection(backup)
        } catch {
            return false
        }
    }

    private static func hasSameContent(_ lhs: URL, _ rhs: URL, allowCancellation: Bool = true) throws -> Bool {
        guard let size = try LibraryPaths.regularSize(lhs), try LibraryPaths.regularSize(rhs) == size,
              let digest = try FileDigest.sha256(at: lhs, byteCount: size, allowCancellation: allowCancellation) else { return false }
        return try FileDigest.sha256(at: rhs, byteCount: size, allowCancellation: allowCancellation) == digest
    }

    private static func hasVaultProtection(_ url: URL) throws -> Bool {
        try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType == .complete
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
                try moveVaultFile(item.source, to: item.target, bookID: item.book.id, intoVault: intoVault)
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
            do { try reconcileVaultTransfers(allowCancellation: false) }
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

    private struct OwnedVaultMoveCopy: Codable, Equatable {
        let path: String
        let device: Int32
        let inode: UInt64
    }

    private func vaultCopiesURL() throws -> URL {
        try LibraryPaths.secretDirectory(create: false).appendingPathComponent(".transfer-copies.json")
    }

    private func readOwnedVaultMoveCopies() throws -> [String: [OwnedVaultMoveCopy]] {
        let url = try vaultCopiesURL()
        guard try LibraryPaths.itemExists(url) else { return [:] }
        return try JSONDecoder().decode([String: [OwnedVaultMoveCopy]].self, from: Data(contentsOf: url))
    }

    private func writeOwnedVaultMoveCopies(_ map: [String: [OwnedVaultMoveCopy]]) throws {
        let url = try vaultCopiesURL()
        if map.isEmpty {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as NSError where LibraryPaths.isMissing(error)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue)) {
                return
            }
            return
        }
        try JSONEncoder().encode(map).write(to: url, options: [.atomic, .completeFileProtection])
    }

    private func recordOwnedVaultMoveCopy(_ copy: OwnedVaultMoveCopy, for bookID: UUID) throws {
        var map = try readOwnedVaultMoveCopies()
        var list = map[bookID.uuidString] ?? []
        if !list.contains(copy) { list.append(copy) }
        map[bookID.uuidString] = list
        try writeOwnedVaultMoveCopies(map)
    }

    private func removeOwnedVaultMoveCopyRecord(_ copy: OwnedVaultMoveCopy, for bookID: UUID) throws {
        var map = try readOwnedVaultMoveCopies()
        guard var list = map[bookID.uuidString] else { return }
        list.removeAll { $0 == copy }
        map[bookID.uuidString] = list.isEmpty ? nil : list
        try writeOwnedVaultMoveCopies(map)
    }

    private func removeOwnedVaultMoveCopies(for bookID: UUID) throws {
        var map = try readOwnedVaultMoveCopies()
        guard let list = map[bookID.uuidString], !list.isEmpty else { return }
        for entry in list {
            try Self.unlinkOwnedVaultMoveCopy(entry)
        }
        map[bookID.uuidString] = nil
        try writeOwnedVaultMoveCopies(map)
    }

    private static func unlinkOwnedVaultMoveCopy(_ copy: OwnedVaultMoveCopy) throws {
        var attributes = stat()
        guard Darwin.lstat(copy.path, &attributes) == 0 else {
            let code = errno
            if code == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard (attributes.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              attributes.st_dev == copy.device, attributes.st_ino == copy.inode else { return }
        guard Darwin.unlink(copy.path) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func vaultMoveCopy(nextTo target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).vault-transfer")
    }

    private func moveVaultFile(
        _ source: URL, to target: URL, bookID: UUID, intoVault: Bool, allowCancellation: Bool = true
    ) throws {
        if Darwin.renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == EXDEV || code == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

        let conflict = LibraryOrganizationError.vaultTransferPending
        guard let original = try FileIdentity(of: source),
              let expected = try FileDigest.sha256(at: source, byteCount: original.size, allowCancellation: allowCancellation) else {
            throw conflict
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let copy = Self.vaultMoveCopy(nextTo: target)
        let fd = Darwin.open(copy.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var created = stat()
        guard Darwin.fstat(fd, &created) == 0 else {
            let statError = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: statError) ?? .EIO)
        }
        let owned = OwnedVaultMoveCopy(path: copy.path, device: created.st_dev, inode: created.st_ino)
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var ownsCopy = true
        defer {
            if ownsCopy {
                if (try? Self.unlinkOwnedVaultMoveCopy(owned)) != nil {
                    try? removeOwnedVaultMoveCopyRecord(owned, for: bookID)
                }
            } else {
                try? removeOwnedVaultMoveCopyRecord(owned, for: bookID)
            }
        }
        try recordOwnedVaultMoveCopy(owned, for: bookID)
        do {
            try Self.setVaultProtection(at: copy, inVault: true)
            var remaining = original.size
            while let block = try input.read(upToCount: 256 * 1024), !block.isEmpty {
                if allowCancellation { try Task.checkCancellation() }
                let count = UInt64(block.count)
                guard count <= remaining else { throw conflict }
                try output.write(contentsOf: block)
                remaining -= count
            }
            guard remaining == 0 else { throw conflict }
            try output.synchronize()
            try output.close()
        } catch {
            try? output.close()
            throw error
        }
        guard let copied = try FileIdentity(of: copy),
              try FileDigest.sha256(at: copy, byteCount: original.size, allowCancellation: allowCancellation) == expected,
              try FileIdentity(of: copy) == copied else { throw conflict }

        try withVerifiedIdentity(at: source, expected: original, bookID: bookID, access: .delete) { file in
            guard try FileIdentity(of: copy) == copied else { throw conflict }
            if Darwin.renamex_np(copy.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                ownsCopy = false
            } else {
                let code = errno
                guard code == EXDEV || code == ENOTSUP else {
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                guard Darwin.link(copy.path, target.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            do {
                if ownsCopy {
                    try Self.unlinkOwnedVaultMoveCopy(owned)
                    ownsCopy = false
                }
                try Self.setVaultProtection(at: target, inVault: intoVault)
                guard let current = try FileIdentity(of: target), copied.matchesAfterRename(current),
                      try FileIdentity(of: file) == original else { throw conflict }
                try FileManager.default.removeItem(at: file)
            } catch {
                if (try? FileIdentity(of: file)) == original,
                   let current = try? FileIdentity(of: target), copied.matchesAfterRename(current) {
                    try? FileManager.default.removeItem(at: target)
                }
                throw error
            }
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
        if !applyingCloudRecords { try save() }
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
        if !applyingCloudRecords { try save() }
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
        if !applyingCloudRecords { try save() }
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

struct CloudLibraryExport: Sendable {
    static let kinds: Set<CloudSyncRecordKind> = [
        .bookMeta, .readingProgress, .bookmark, .annotation, .folder, .tag, .collection,
    ]

    var records: [CloudSyncLocalRecord] = []
    var scope: CloudSyncCaptureScope
    var availableBookKeys: Set<String> = []
    var hiddenBookKeys: Set<String> = []
    var hasNewBooks = false
}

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

    func publicKey(of id: UUID) -> String? {
        vaultByBookID[id] == false ? keyByBookID[id] : nil
    }
}

struct CloudPendingChanges: Sendable {
    var books: [(id: UUID, key: String?, isVault: Bool)] = []
    var insertedBooks = false
    var folderIDs = Set<UUID>()
    var tagIDs = Set<UUID>()
    var collectionIDs = Set<UUID>()
    var childBookIDs = Set<UUID>()
    var childRecordIDs = Set<String>()
}

struct CloudDirtySet: Sendable {
    var bookIDs = Set<UUID>()
    var progressBookIDs = Set<UUID>()
    var memberBookIDs = Set<UUID>()
    var bookKeys = Set<String>()
    var folderIDs = Set<UUID>()
    var tagIDs = Set<UUID>()
    var collectionIDs = Set<UUID>()
    var childRecordIDs = Set<String>()
    var hasNewBooks = false
}

// The save observer accesses these flags outside actor isolation.
final class CloudSyncSaveMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var ownSaves = 0
    private var fullExportRequired = false

    var needsFullExport: Bool { lock.withLock { fullExportRequired } }

    func beginOwnSave() { lock.withLock { ownSaves += 1 } }
    func endOwnSave() { lock.withLock { ownSaves -= 1 } }
    func setFullExportRequired(_ required: Bool) { lock.withLock { fullExportRequired = required } }

    func noteDidSave() -> Bool {
        lock.withLock {
            guard ownSaves == 0 else { return false }
            fullExportRequired = true
            return true
        }
    }
}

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

    func stopCloudTracking(token: UInt64) {
        guard let tracking = cloudSync, tracking.token == token else { return }
        if let observer = tracking.observer { NotificationCenter.default.removeObserver(observer) }
        cloudSync = nil
    }

    private func cloudTracking(_ token: UInt64) throws -> CloudSyncTracking {
        guard let tracking = cloudSync, tracking.token == token else { throw CancellationError() }
        return tracking
    }

    // Hide before commit so sync cannot publish a book mid-vault move.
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

    private func noteCloudChanges(_ changes: CloudPendingChanges) {
        guard var tracking = cloudSync else { return }
        let local = !applyingCloudRecords
        for book in changes.books {
            let old = tracking.index.keyByBookID[book.id]
            let wasVault = tracking.index.vaultByBookID[book.id]
            tracking.index.set(book.id, key: book.key, isVault: book.isVault)
            guard local else { continue }
            tracking.dirty.bookIDs.insert(book.id)
            if let old, old != book.key { tracking.dirty.bookKeys.insert(old) }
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

    func isCloudPublishable(_ id: UUID, contentSHA256: String) throws -> Bool {
        guard let record = try lookup(id) else { return false }
        return !record.isSecretVault && record.contentSHA256?.lowercased() == contentSHA256.lowercased()
    }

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

    func cloudBookKeys(forIDs ids: Set<UUID>) -> [UUID: String] {
        guard let index = cloudSync?.index else { return [:] }
        var result: [UUID: String] = [:]
        for id in ids { if let key = index.publicKey(of: id) { result[id] = key } }
        return result
    }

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

    private enum CloudApplyStep {
        case applied(CloudSyncUnresolvedReferences?)
        case deferred
    }

    func withCloudBatch<T>(_ apply: () throws -> T) throws -> T {
        applyingCloudRecords = true
        defer { applyingCloudRecords = false }
        do {
            let result = try apply()
            if modelContext.hasChanges { try save() }
            return result
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    // Compare and apply in one actor turn so a cloud fetch cannot overwrite newer reader or server progress.
    func applyCloudRecords(_ requests: [CloudSyncApplyRequest], token: UInt64) throws -> [CloudSyncApplyResult] {
        let index = try cloudTracking(token).index
        guard !requests.isEmpty else { return [] }
        return try withCloudBatch { try stageCloudRecords(requests, index: index) }
    }

    private func stageCloudRecords(_ requests: [CloudSyncApplyRequest], index: CloudBookIndex) throws -> [CloudSyncApplyResult] {
        var cache: [String: CloudBookRecordCache] = [:]
        var results: [CloudSyncApplyResult] = []
        for request in requests {
            try Task.checkCancellation()
            let envelope = request.envelope
            let current = try localCloudRecord(envelope, index: index, cache: &cache)
            guard current?.digest == request.expectedLocalDigest else {
                results.append(.stale(recordID: envelope.recordID))
                continue
            }
            let step: CloudApplyStep
            do { step = try applyCloudRecord(envelope, index: index, cache: &cache) } catch is DecodingError {
                results.append(.applied(CloudSyncApplyOutcome(appliedEnvelope: envelope, localDigest: current?.digest)))
                continue
            }
            guard case let .applied(unresolved) = step else {
                results.append(.deferred(recordID: envelope.recordID))
                continue
            }
            let after = try localCloudRecord(envelope, index: index, cache: &cache)
            results.append(.applied(CloudSyncApplyOutcome(
                appliedEnvelope: envelope, localDigest: after?.digest, unresolved: unresolved
            )))
        }
        return results
    }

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
            var descriptor = FetchDescriptor<AnnotationRecord>(predicate: #Predicate { $0.annotationID == id })
            descriptor.fetchLimit = 1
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
