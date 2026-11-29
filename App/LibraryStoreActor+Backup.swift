import Foundation
import ReaderCore
import SwiftData

extension LibraryStoreActor {
    func fullBackupEstimatedBytes(includeVault: Bool = false) throws -> UInt64 {
        var total: UInt64 = 0
        for book in try modelContext.fetch(FetchDescriptor<BookRecord>()) {
            if book.isSecretVault && !includeVault { continue }
            let (next, overflow) = total.addingReportingOverflow(UInt64(clamping: book.fileSizeBytes))
            if overflow { return .max }
            total = next
        }
        return total
    }

    func fullBackupPlan(
        settings: ViewerSettings, readingStats: ReadingStats, includeVault: Bool = false,
        readingStatsProvenance: ReadingStatsBackupProvenance? = nil,
        authorization: VaultAuthorization? = nil, uncommittedViewerSettings: [String: ViewerSettingsOverride?] = [:]
    ) throws -> FullBackupPlan {
        if includeVault {
            guard let authorization else { throw LibraryOrganizationError.vaultLocked }
            try Self.checkBackupRestoreAuthorization(authorization)
        }
        let allBooks = try modelContext.fetch(FetchDescriptor<BookRecord>(sortBy: [SortDescriptor(\.addedAt)]))
        let includedBooks = includeVault ? allBooks : allBooks.filter { !$0.isSecretVault }
        let snapshot = try backupSnapshot(
            settings: settings, readingStats: readingStats, includeVault: includeVault, allBooks: allBooks,
            readingStatsProvenance: readingStatsProvenance, authorization: authorization,
            uncommittedViewerSettings: uncommittedViewerSettings
        )
        let sources = includedBooks.map {
            FullBackupPlan.Source(book: $0.snapshot, bookmarkData: $0.linkedBookmarkData)
        }
        if includeVault { try Self.checkBackupRestoreAuthorization(authorization) }
        return FullBackupPlan(snapshot: snapshot, sources: sources)
    }

    /// Local books whose file a restore of `backup` has to hash before matching or reusing it: only
    /// files of the same format and size as a backup entry with a digest
    /// (`BackupRestoreMatching.contentCheckCandidates`). They are hashed off the writer
    /// (`FullLibraryBackup.verifyLocalCopies`); the commit only rechecks identities (`verifiedDigests`).
    func restoreContentCheckSources(
        _ backup: LibraryBackupSnapshot, authorization: VaultAuthorization? = nil
    ) throws -> [FullBackupPlan.Source] {
        try Self.checkBackupRestoreAuthorization(authorization)
        let entries = Self.backupForRestore(backup, authorization: authorization).books
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>()).filter { authorization != nil || !$0.isSecretVault }
        let ids = BackupRestoreMatching.contentCheckCandidates(
            entries: entries.map(BackupRestoreMatching.Candidate.init),
            locals: books.map { Self.restoreCandidate($0, digest: nil) }
        )
        return books.filter { ids.contains($0.bookID) }.map {
            FullBackupPlan.Source(book: $0.snapshot, bookmarkData: $0.linkedBookmarkData)
        }
    }

    static func restoreCandidate(_ book: BookRecord, digest: String?) -> BackupRestoreMatching.Candidate {
        BackupRestoreMatching.Candidate(
            id: book.bookID, title: book.title, fileSizeBytes: UInt64(clamping: book.fileSizeBytes),
            format: book.format, isSecretVault: book.isSecretVault, contentSHA256: digest
        )
    }

    /// Book ID → digest of its file's current bytes, for the checks that still describe the file the
    /// row references now: the same identity at the row's managed path or, for a linked original, the
    /// same bookmark and resolved file. Runs on the writer, so the result holds for this commit.
    func verifiedDigests(
        _ books: [BookRecord], localFiles: [UUID: FullLibraryBackup.LocalFileCheck]
    ) -> [UUID: String] {
        guard !localFiles.isEmpty else { return [:] }
        var result: [UUID: String] = [:]
        for book in books {
            guard let check = localFiles[book.bookID], check.identity.size == UInt64(clamping: book.fileSizeBytes)
            else { continue }
            let linked = book.storageMode == .linked
            let url: URL?
            if linked { url = check.lease.url } else { url = try? BookFileAccess.managedURL(for: book.snapshot) }
            let now = url.flatMap { try? FileIdentity(of: $0) }
            guard ImportDuplicateRevalidation.isSameFile(
                hashed: check.identity, current: now, linked: linked,
                hashedBookmark: check.bookmarkData, currentBookmark: book.linkedBookmarkData
            ) else { continue }
            result[book.bookID] = check.hexDigest
        }
        return result
    }

    /// `localFiles` comes from `FullLibraryBackup.verifyLocalCopies` over `restoreContentCheckSources`;
    /// a local file without a still-valid check is never reused (the archived file is installed) and
    /// receives no positions.
    func commitFullBackup(
        _ prepared: PreparedFullBackup, includeSettings: Bool, localFiles: [UUID: FullLibraryBackup.LocalFileCheck] = [:],
        authorization: VaultAuthorization? = nil
    ) throws -> BackupRestoreSummary {
        try Self.checkBackupRestoreAuthorization(authorization)
        try reconcileBackupPublications(excluding: prepared.workspace.directory)
        // A deleted book's leftover file must not collide with a restored one at the same path.
        reconcileDeletionCleanup()
        let books = try modelContext.fetch(FetchDescriptor<BookRecord>())
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.bookID, $0) })
        let source = Self.backupForRestore(prepared.snapshot, authorization: authorization)
        let sourceIDs = Set(source.books.map(\.bookID))
        var reserved = Set(byID.keys).union(sourceIDs)
        var snapshot = source
        var remapped: [UUID: UUID] = [:]
        var publications: [(record: BookRecord, item: BackupPublication, file: PreparedFullBackup.File)] = []
        var stagedPreferencesID: UUID?
        // Digests of local files as they are now: hashed off this actor, identities rechecked here.
        let liveDigests = verifiedDigests(books, localFiles: localFiles)

        func keepsExisting(_ book: BookRecord, entry: LibraryBackupSnapshot.BookEntry, file: PreparedFullBackup.File) -> Bool {
            // Never replace a live local file, a linked original or a pending import.
            book.isSecretVault == entry.isSecretVault && book.format == entry.format
                && book.storageMode == .copied && liveDigests[book.bookID] == file.sha256
        }

        // Exact UUIDs are reserved first. Another visible copy is reused only when its content
        // matches exactly one remaining archived file and no other copy has it, so the result never
        // depends on order and distinct entries with identical contents restore separately.
        var reuse: [UUID: UUID] = [:]
        if authorization == nil {
            let entries = source.books.compactMap { entry -> BackupRestoreMatching.ContentRef? in
                guard let file = prepared.files[entry.bookID] else { return nil }
                if let existing = byID[entry.bookID], keepsExisting(existing, entry: entry, file: file) { return nil }
                return .init(id: entry.bookID, format: entry.format, digest: file.sha256)
            }
            let locals = books.compactMap { book -> BackupRestoreMatching.ContentRef? in
                guard !book.isSecretVault, book.storageMode == .copied, !sourceIDs.contains(book.bookID),
                      let digest = liveDigests[book.bookID] else { return nil }
                return .init(id: book.bookID, format: book.format, digest: digest)
            }
            reuse = BackupRestoreMatching.uniqueContentMatches(entries: entries, locals: locals)
        }

        do {
            for index in snapshot.books.indices {
                try Self.checkBackupRestoreAuthorization(authorization)
                let entry = snapshot.books[index]
                if authorization != nil, byID[entry.bookID]?.isSecretVault == true, !entry.isSecretVault {
                    continue
                }
                guard let file = prepared.files[entry.bookID] else { continue }
                var id = entry.bookID
                if let existing = byID[id], keepsExisting(existing, entry: entry, file: file) { continue }
                if let localID = reuse[entry.bookID] {
                    remapped[entry.bookID] = localID
                    snapshot.books[index].bookID = localID
                    continue
                }
                if authorization == nil || byID[id] != nil {
                    // Assign every new locked restore the same fresh-ID policy, whether or not
                    // the source UUID is occupied by a vault book.
                    repeat { id = UUID() } while !reserved.insert(id).inserted
                    remapped[entry.bookID] = id
                    snapshot.books[index].bookID = id
                }
                let prefix = entry.isSecretVault ? "Library/.secret/" : "Library/"
                let book = Book(
                    id: id, title: entry.title, format: entry.format,
                    relativePath: prefix + "\(id.uuidString).\(file.url.pathExtension)",
                    fileSizeBytes: file.identity.size, contentSHA256: file.sha256,
                    isSecretVault: entry.isSecretVault, storageMode: .copied
                )
                publications.append((
                    BookRecord(book), BackupPublication(book: book, stagedName: file.url.lastPathComponent), file
                ))
            }
            if !remapped.isEmpty {
                for index in snapshot.annotations.indices {
                    let id = snapshot.annotations[index].bookID
                    if let newID = remapped[id] {
                        let note = snapshot.annotations[index]
                        snapshot.annotations[index] = BookAnnotation(
                            id: note.id, bookID: newID, kind: note.kind, anchor: note.anchor,
                            selectedText: note.selectedText, noteText: note.noteText, color: note.color,
                            createdAt: note.createdAt, updatedAt: note.updatedAt
                        )
                    }
                }
                for index in snapshot.collections.indices {
                    snapshot.collections[index].bookIDs = snapshot.collections[index].bookIDs.map { remapped[$0] ?? $0 }
                }
            }
            let journal = publications.map(\.item)
            if !journal.isEmpty {
                try Self.withBackupRestoreAuthorization(authorization) {
                    try BackupPublication.write(journal, in: prepared.workspace.directory)
                }
                for publication in publications {
                    try Self.withBackupRestoreAuthorization(authorization) {
                        try publication.item.publish(publication.file)
                    }
                    modelContext.insert(publication.record)
                }
            }
            try Self.checkBackupRestoreAuthorization(authorization)
            // Installed files were verified against the archive digest while unpacking.
            var digests = liveDigests
            for publication in publications { digests[publication.record.bookID] = publication.file.sha256 }
            var summary = try applyBackupMetadata(
                snapshot, includeSettings: includeSettings, books: books + publications.map(\.record),
                verifiedDigests: digests, allowsVault: authorization != nil
            )
            if !remapped.isEmpty {
                var finalMap = summary.restoredBookIDs
                for (sourceID, newID) in remapped {
                    if let localID = finalMap.removeValue(forKey: newID) {
                        finalMap[sourceID] = localID
                    }
                }
                summary.restoredBookIDs = finalMap
            }
            stagedPreferencesID = try stageBackupPreferences(
                from: source, includeSettings: includeSettings, summary: &summary, books: books + publications.map(\.record),
                authorization: authorization
            )
            try Self.withBackupRestoreAuthorization(authorization) { try modelContext.save() }
            BackupPublication.clearJournal(in: prepared.workspace.directory)
            summary.installed = publications.count
            summary.skippedFiles = source.books.lazy.filter { prepared.files[$0.bookID] == nil }.count
            return summary
        } catch {
            modelContext.rollback()
            if let stagedPreferencesID { try? BackupPreferencesJournal.clear(matching: stagedPreferencesID) }
            do {
                for publication in publications.reversed() {
                    try publication.item.removeUncommitted(in: prepared.workspace.directory)
                }
                BackupPublication.clearJournal(in: prepared.workspace.directory)
            } catch {
                throw FullBackupError.rollbackFailed(error)
            }
            throw error
        }
    }

    static func backupForRestore(
        _ backup: LibraryBackupSnapshot, authorization: VaultAuthorization?
    ) -> LibraryBackupSnapshot {
        guard authorization == nil else { return backup }
        let vaultIDs = Set(backup.books.lazy.filter(\.isSecretVault).map(\.bookID))
        guard !vaultIDs.isEmpty else { return backup }
        var result = backup
        result.books.removeAll { vaultIDs.contains($0.bookID) }
        result.annotations.removeAll { vaultIDs.contains($0.bookID) }
        for index in result.collections.indices {
            result.collections[index].bookIDs.removeAll { vaultIDs.contains($0) }
        }
        // Statistics have independent provenance and are filtered when staging the journal.
        return result
    }

    static func checkBackupRestoreAuthorization(_ authorization: VaultAuthorization?) throws {
        try Task.checkCancellation()
        try authorization?.check()
    }

    static func withBackupRestoreAuthorization(
        _ authorization: VaultAuthorization?, _ write: () throws -> Void
    ) throws {
        try Task.checkCancellation()
        if let authorization {
            try authorization.withAuthorization(write)
        } else {
            try write()
        }
    }

    func reconcileBackupPublications(excluding excludedDirectory: URL? = nil) throws {
        let root = try BackupWorkspace.restoreRoot(create: false)
        guard try LibraryPaths.itemExists(root) else { return }
        let manager = FileManager.default
        let ids = Set(try modelContext.fetch(FetchDescriptor<BookRecord>()).map(\.bookID))
        for directory in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            if let excludedDirectory, LibraryPaths.isSameLocation(directory, excludedDirectory) { continue }
            // A restore still unpacking or committing in this process owns its folder.
            if BackupWorkspace.isActiveRestore(directory) { continue }
            // A workspace released during this scan may already have removed its own folder.
            guard try LibraryPaths.itemExists(directory) else { continue }
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  directory.resolvingSymlinksInPath().path == directory.path,
                  try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            if let journal = try BackupPublication.read(in: directory) {
                for item in journal where !ids.contains(item.book.id) {
                    try item.removeUncommitted(in: directory)
                }
            }
            try manager.removeItem(at: directory)
        }
    }

    func stageBackupPreferences(
        from backup: LibraryBackupSnapshot, includeSettings: Bool,
        summary: inout BackupRestoreSummary, books: [BookRecord], authorization: VaultAuthorization?
    ) throws -> UUID? {
        let restoredSettings: ViewerSettings?
        if includeSettings {
            var updated = backup.viewerSettings
            if let presets = backup.customThemePresets { updated.customThemePresets = presets }
            restoredSettings = updated
        } else {
            restoredSettings = nil
        }
        let restoredStats: ReadingStats?
        if let stats = backup.readingStats, authorization != nil || backup.readingStatsProvenance == .publicOnly {
            let transformed: ReadingStats
            if authorization == nil {
                // Unmatched and hidden books are indistinguishable. Only positively matched
                // public destinations may contribute a completion under locked restore.
                let publicIDs = Set(books.lazy.filter { !$0.isSecretVault }.map(\.bookID))
                let publicMatches = summary.restoredBookIDs.filter { publicIDs.contains($0.value) }
                transformed = stats.remappingFinishedBooks(publicMatches, keepingOnlyMapped: true)
            } else {
                transformed = stats.remappingFinishedBooks(summary.restoredBookIDs, excluding: summary.vaultConflictBookIDs)
            }
            summary.readingStatsEntries = transformed.logs.count
            // Completions of books the restore could not match (or verify, for a locked restore)
            // are not restored; local public completions stay (`CloudReadingStatsState.restore`).
            summary.skippedCompletions = stats.allFinishedBookIDs.count - transformed.allFinishedBookIDs.count
            restoredStats = transformed
        } else {
            restoredStats = nil
        }
        guard restoredSettings != nil || restoredStats != nil else { return nil }
        // One journal file: a newer restore must not overwrite (or, on rollback, delete) committed,
        // still-unapplied preferences. Read-only here, since a save would commit this restore early.
        let markers = try modelContext.fetch(FetchDescriptor<PendingPreferencesRecord>())
        do {
            if let pending = try BackupPreferencesJournal.read(), markers.contains(where: { $0.journalID == pending.id }) {
                throw BackupPreferencesError.previousPending
            }
        } catch let error as BackupPreferencesError {
            throw error
        } catch is DecodingError where markers.isEmpty {
            // An uncommitted, malformed journal has no commit marker; discard it so a fresh restore can proceed.
            try BackupPreferencesJournal.discard()
        } catch {
            // Propagate read errors whenever a pending marker exists (or I/O failed) so committed preferences are never overwritten.
            if !markers.isEmpty { throw BackupPreferencesError.previousPending }
            throw error
        }
        let journal = BackupPreferencesJournal(
            id: UUID(), viewerSettings: restoredSettings, readingStats: restoredStats,
            readingStatsProvenance: restoredStats == nil ? nil : backup.readingStatsProvenance,
            preservePrivateReadingStats: restoredStats == nil ? nil : authorization == nil
        )
        try Self.withBackupRestoreAuthorization(authorization) { try BackupPreferencesJournal.write(journal) }
        // Saved by the caller's catalog commit; rolled back with it.
        modelContext.insert(PendingPreferencesRecord(journalID: journal.id))
        return journal.id
    }

    /// The pending preferences journal, only if its restore committed. Runs on the actor, so it never
    /// interleaves with a restore between its journal write and catalog save. A journal without its
    /// marker belongs to a rolled-back restore and is discarded, as are markers without a journal.
    func committedBackupPreferences() throws -> BackupPreferencesJournal? {
        let markers = try modelContext.fetch(FetchDescriptor<PendingPreferencesRecord>())
        var journal: BackupPreferencesJournal?
        do {
            journal = try BackupPreferencesJournal.read()
        } catch is DecodingError {
            // An unreadable journal can never be applied; drop it instead of retrying forever.
            try BackupPreferencesJournal.discard()
            try deletePreferencesMarkers(markers)
            return nil
        }
        if let pending = journal, !markers.contains(where: { $0.journalID == pending.id }) {
            try BackupPreferencesJournal.clear(matching: pending.id)
            journal = nil
        }
        try deletePreferencesMarkers(markers.filter { $0.journalID != journal?.id })
        return journal
    }

    /// Called after both stores acknowledged the journal's contents.
    func finishBackupPreferences(_ journalID: UUID) throws {
        try BackupPreferencesJournal.clear(matching: journalID)
        let markers = try modelContext.fetch(FetchDescriptor<PendingPreferencesRecord>())
        try deletePreferencesMarkers(markers.filter { $0.journalID == journalID })
    }

    private func deletePreferencesMarkers(_ markers: [PendingPreferencesRecord]) throws {
        guard !markers.isEmpty else { return }
        for marker in markers { modelContext.delete(marker) }
        try modelContext.save()
    }

    func backup(
        settings: ViewerSettings, readingStats: ReadingStats, includeVault: Bool,
        readingStatsProvenance: ReadingStatsBackupProvenance?,
        authorization: VaultAuthorization? = nil, uncommittedViewerSettings: [String: ViewerSettingsOverride?] = [:]
    ) throws -> LibraryBackupSnapshot {
        try backupSnapshot(settings: settings, readingStats: readingStats, includeVault: includeVault,
                           readingStatsProvenance: readingStatsProvenance, authorization: authorization,
                           uncommittedViewerSettings: uncommittedViewerSettings)
    }

    /// `uncommittedViewerSettings` are the settings store's layer changes not yet saved here
    /// (`ViewerSettingsStore.uncommittedLayers`), so the backup holds every book's current settings.
    func backupSnapshot(
        settings: ViewerSettings, readingStats: ReadingStats?, includeVault: Bool = false,
        allBooks suppliedBooks: [BookRecord]? = nil, readingStatsProvenance: ReadingStatsBackupProvenance? = nil,
        authorization: VaultAuthorization? = nil, uncommittedViewerSettings: [String: ViewerSettingsOverride?] = [:]
    ) throws -> LibraryBackupSnapshot {
        if includeVault {
            guard let authorization else { throw LibraryOrganizationError.vaultLocked }
            try Self.checkBackupRestoreAuthorization(authorization)
        }
        let allBooks = try suppliedBooks ?? modelContext.fetch(FetchDescriptor<BookRecord>(sortBy: [SortDescriptor(\.addedAt)]))
        let books = includeVault ? allBooks : allBooks.filter { !$0.isSecretVault }
        let vaultIDs = includeVault ? Set<UUID>() : Set(allBooks.filter(\.isSecretVault).map(\.bookID))
        let bookSettings = try viewerSettingsOverridesForBackup(books, uncommitted: uncommittedViewerSettings)
        let entries = books.map { book in
            LibraryBackupSnapshot.BookEntry(
                bookID: book.bookID, title: book.title, fileSizeBytes: UInt64(clamping: book.fileSizeBytes),
                preferredEncodingID: book.preferredEncodingID, progress: book.progress,
                bookmarks: book.bookmarks.map { $0.snapshot(bookID: book.bookID) }
                    .sorted { $0.createdAt < $1.createdAt },
                format: book.format,
                contentSHA256: book.contentSHA256, folderID: book.folderID, tagIDs: book.tagIDs,
                seriesTitle: book.seriesTitle, seriesIndex: book.seriesIndex, author: book.author,
                isSecretVault: book.isSecretVault, storageMode: book.storageMode, customVoiceID: book.customVoiceID,
                viewerSettingsOverride: bookSettings.books[book.bookID]
            )
        }
        let folders = try modelContext.fetch(FetchDescriptor<FolderRecord>(sortBy: [SortDescriptor(\.createdAt)]))
        let tags = try modelContext.fetch(FetchDescriptor<TagRecord>(sortBy: [SortDescriptor(\.createdAt)]))
        let collections = try modelContext.fetch(FetchDescriptor<CollectionRecord>(
            sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)]
        )).map { record in
            var collection = record.snapshot
            if !vaultIDs.isEmpty {
                collection.bookIDs = collection.bookIDs.filter { !vaultIDs.contains($0) }
            }
            return collection
        }
        let annotations = books.flatMap { book in
            book.annotations.compactMap { $0.snapshot(bookID: book.bookID) }.sorted { $0.createdAt < $1.createdAt }
        }
        let filteredStats = readingStats?.excludingFinishedBooks(vaultIDs)
        if includeVault { try Self.checkBackupRestoreAuthorization(authorization) }
        var snapshot = LibraryBackupSnapshot(
            books: entries, viewerSettings: settings, folders: folders.map(\.snapshot),
            tags: tags.map(\.snapshot), collections: collections, annotations: annotations,
            readingStats: filteredStats, customThemePresets: settings.customThemePresets,
            readingStatsProvenance: includeVault ? nil : readingStatsProvenance
        )
        snapshot.groupViewerSettings = bookSettings.groups
        return snapshot
    }

    func applyBackupCollections(
        _ collections: [BookCollection], bookIDs: [UUID: UUID], result: inout BackupRestoreSummary
    ) throws {
        guard !collections.isEmpty else { return }
        let existing = try modelContext.fetch(FetchDescriptor<CollectionRecord>())
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.collectionID, $0) })
        var order = (existing.map(\.sortOrder).max() ?? -1)
        let matchedLocalIDs = Set(bookIDs.values)
        for var collection in collections {
            let local = byID[collection.id]
            if let local, local.updatedAt >= collection.updatedAt { continue }
            var seen = Set<UUID>()
            var merged = collection.bookIDs.compactMap { id -> UUID? in
                guard let localID = bookIDs[id] else {
                    result.unmatchedCollectionBooks += 1
                    return nil
                }
                return seen.insert(localID).inserted ? localID : nil
            }
            if let local {
                // Preserve local-only books outside the backup's matched set instead of dropping them.
                for localID in local.snapshot.bookIDs where !matchedLocalIDs.contains(localID) {
                    if seen.insert(localID).inserted { merged.append(localID) }
                }
            }
            collection.bookIDs = merged
            if let local {
                local.update(from: collection)
            } else {
                let record = CollectionRecord(collection)
                if order < Int.max { order += 1 }
                record.sortOrder = order
                modelContext.insert(record)
                byID[collection.id] = record
            }
            result.collections += 1
        }
    }

    static func backupAnchor(_ anchor: AnnotationAnchor, fits format: BookFormat) -> Bool {
        switch anchor {
        case .textByteRange: return format == .plainText
        case .epubChapter: return format.usesChapterLocation
        case .pdfPage: return format == .pdf
        }
    }
}
