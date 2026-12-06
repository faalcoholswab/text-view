import Darwin
import Foundation
import OSLog
import ReaderCore
import SwiftData

extension LibraryStoreActor {
    private static let deletionLogger = Logger(subsystem: "com.local.textview", category: "storage")

    struct DeletionLeftovers: Sendable {
        var files = Set<UUID>()
        var covers = Set<UUID>()
        var fenced = Set<UUID>()
        var hasUnknownPending = false
    }

    func recordDeletionCleanup(_ books: [Book]) throws {
        for vault in [false, true] {
            let tier = books.filter { $0.isSecretVault == vault }
            guard !tier.isEmpty else { continue }
            let entries = try tier.map { LibraryDeletionJournal.Entry($0, files: try Self.presentManagedFiles(of: $0)) }
            let url = try Self.deletionJournalURL(vault: vault, create: true)
            var journal: LibraryDeletionJournal
            do {
                journal = try Self.readDeletionJournal(at: url) ?? LibraryDeletionJournal()
            } catch is DecodingError {
                try Self.quarantineDeletionJournal(at: url, vault: vault)
                journal = LibraryDeletionJournal()
            }
            journal.record(entries)
            try Self.writeDeletionJournal(journal, to: url, vault: vault)
        }
    }

    @discardableResult
    func reconcileDeletionCleanup() -> DeletionLeftovers {
        var leftovers = DeletionLeftovers()
        if Self.hasQuarantinedDeletionJournals() { leftovers.hasUnknownPending = true }
        for vault in [false, true] {
            let url: URL
            let journal: LibraryDeletionJournal
            do {
                url = try Self.deletionJournalURL(vault: vault, create: false)
            } catch {
                leftovers.hasUnknownPending = true
                continue
            }
            do {
                guard let read = try Self.readDeletionJournal(at: url) else { continue }
                journal = read
            } catch is DecodingError {
                leftovers.hasUnknownPending = true
                do { try Self.quarantineDeletionJournal(at: url, vault: vault) } catch {
                    Self.deletionLogger.error("An unreadable deleted-book cleanup journal could not be set aside.")
                }
                continue
            } catch {
                // Data Protection can make the vault journal unreadable while locked.
                leftovers.hasUnknownPending = true
                Self.deletionLogger.error("Deleted-book cleanup will retry: \(String(describing: error), privacy: .private)")
                continue
            }
            leftovers.fenced.formUnion(journal.entries.map(\.bookID))
            var remaining: [LibraryDeletionJournal.Entry] = []
            for entry in journal.entries {
                do {
                    if let pending = try cleanUpDeletedBook(entry, leftovers: &leftovers) { remaining.append(pending) }
                } catch {
                    leftovers.files.insert(entry.bookID)
                    remaining.append(entry)
                }
            }
            do {
                if remaining.isEmpty {
                    try FileManager.default.removeItem(at: url)
                } else if remaining != journal.entries {
                    try Self.writeDeletionJournal(LibraryDeletionJournal(entries: remaining), to: url, vault: vault)
                }
            } catch {
                Self.deletionLogger.error("Deleted-book cleanup progress could not be saved; it is replayed again.")
            }
        }
        return leftovers
    }

    private func cleanUpDeletedBook(
        _ entry: LibraryDeletionJournal.Entry, leftovers: inout DeletionLeftovers
    ) throws -> LibraryDeletionJournal.Entry? {
        let id = entry.bookID
        var byID = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.bookID == id })
        byID.fetchLimit = 1
        let liveIDs: Set<UUID> = try modelContext.fetch(byID).isEmpty ? [] : [id]
        var pendingFiles: [LibraryDeletionJournal.ManagedFile] = []
        for file in LibraryDeletionJournal.candidateFiles(for: entry) {
            let path = file.path
            var byPath = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.relativePath == path })
            byPath.fetchLimit = 1
            let referenced = try !modelContext.fetch(byPath).isEmpty
            do {
                let url = try Self.managedFileURL(path, of: entry)
                let current = try Self.fingerprint(of: url)
                guard LibraryDeletionJournal.action(for: file, referenced: referenced, current: current) == .remove else {
                    continue
                }
                try FileManager.default.removeItem(at: url)
            } catch FileImportError.invalidFile {
                Self.deletionLogger.error("Deleted row with invalid file path; no managed library file removed.")
            } catch {
                leftovers.files.insert(id)
                pendingFiles.append(file)
            }
        }
        var idKeyedDone = true
        if LibraryDeletionJournal.removesIDKeyedFiles(for: entry, liveIDs: liveIDs) {
            if !CoverStore.replace(for: id, jpeg: nil) {
                leftovers.covers.insert(id)
                idKeyedDone = false
            }
            if !entry.isSecretVault, entry.format.convertsToEPUB {
                let book = Book(id: id, title: "", format: entry.format, relativePath: entry.relativePath,
                                fileSizeBytes: 0, contentSHA256: entry.contentSHA256, storageMode: entry.storageMode)
                do { try ConvertedBookStore.removePublicCopies(for: [book]) } catch { idKeyedDone = false }
            }
        }
        guard !pendingFiles.isEmpty || !idKeyedDone else { return nil }
        var next = entry
        next.files = pendingFiles
        return next
    }

    private static func presentManagedFiles(of book: Book) throws -> [LibraryDeletionJournal.ManagedFile] {
        let entry = LibraryDeletionJournal.Entry(book)
        guard book.storageMode == .copied, let paths = LibraryDeletionJournal.managedPaths(for: entry) else { return [] }
        return try paths.compactMap { path in
            guard let fingerprint = try fingerprint(of: managedFileURL(path, of: entry)) else { return nil }
            return LibraryDeletionJournal.ManagedFile(path: path, fingerprint: fingerprint)
        }
    }

    private static func managedFileURL(_ path: String, of entry: LibraryDeletionJournal.Entry) throws -> URL {
        let book = Book(id: entry.bookID, title: "", format: entry.format, relativePath: path, fileSizeBytes: 0,
                        isSecretVault: path.hasPrefix("Library/.secret/"))
        return try BookFileAccess.managedURL(for: book)
    }

    private static func fingerprint(of url: URL) throws -> LibraryDeletionJournal.FileFingerprint? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size >= 0 else { return nil }
        let modified = Int64(info.st_mtimespec.tv_sec).multipliedReportingOverflow(by: 1_000_000_000).partialValue
            &+ Int64(info.st_mtimespec.tv_nsec)
        return LibraryDeletionJournal.FileFingerprint(
            size: UInt64(info.st_size), inode: UInt64(info.st_ino), device: Int64(info.st_dev),
            modifiedNanoseconds: modified
        )
    }

    private static func deletionJournalURL(vault: Bool, create: Bool) throws -> URL {
        if vault { return try LibraryPaths.secretDirectory(create: create).appendingPathComponent(".deletions.json") }
        return try applicationSupport(create: create).appendingPathComponent("LibraryDeletionCleanup.json")
    }

    private static func applicationSupport(create: Bool) throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
    }

    private static func deletionQuarantineDirectory(create: Bool) throws -> URL {
        let directory = try applicationSupport(create: create)
            .appendingPathComponent("LibraryDeletionCleanup.unreadable", isDirectory: true)
        if create { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return directory
    }

    private static func quarantineDeletionJournal(at url: URL, vault: Bool) throws {
        let directory = try deletionQuarantineDirectory(create: true)
        let name = "\(vault ? "vault" : "public")-\(UUID().uuidString).json"
        try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent(name))
        deletionLogger.error("Set aside an unreadable deleted-book cleanup journal.")
    }

    private static func hasQuarantinedDeletionJournals() -> Bool {
        do {
            let directory = try deletionQuarantineDirectory(create: false)
            return !(try FileManager.default.contentsOfDirectory(atPath: directory.path)).isEmpty
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return false
        } catch {
            return true
        }
    }

    private static func readDeletionJournal(at url: URL) throws -> LibraryDeletionJournal? {
        guard try LibraryPaths.itemExists(url) else { return nil }
        return try JSONDecoder().decode(LibraryDeletionJournal.self, from: Data(contentsOf: url))
    }

    private static func writeDeletionJournal(_ journal: LibraryDeletionJournal, to url: URL, vault: Bool) throws {
        let protection: Data.WritingOptions = vault ? .completeFileProtection : .completeFileProtectionUntilFirstUserAuthentication
        try JSONEncoder().encode(journal).write(to: url, options: [.atomic, protection])
    }
}
