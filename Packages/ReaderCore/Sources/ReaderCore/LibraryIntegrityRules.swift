import Foundation

/// A dedup decision is made while the import is suspended (hashing candidates off the writer), so
/// the matched row can be deleted, moved into the vault or have its file replaced meanwhile.
public enum ImportDuplicateRevalidation {
    /// Whether `current` (the row re-read by the writer at commit) is still the public book that
    /// was matched: same ID, storage, format, path, size and recorded digest.
    public static func stillMatches(current: Book?, matched: Book) -> Bool {
        guard let current, current.id == matched.id, !current.isSecretVault, !matched.isSecretVault else { return false }
        return current.storageMode == matched.storageMode && current.format == matched.format
            && current.relativePath == matched.relativePath && current.fileSizeBytes == matched.fileSizeBytes
            && current.contentSHA256?.lowercased() == matched.contentSHA256?.lowercased()
    }

    /// Whether the file the writer sees now is the one that was hashed: the same file identity and,
    /// for a linked book, the row still holds the bookmark that was resolved for hashing (a relink
    /// may point the row at another original with the same size).
    public static func isSameFile<Identity: Equatable>(
        hashed: Identity?, current: Identity?, linked: Bool, hashedBookmark: Data?, currentBookmark: Data?
    ) -> Bool {
        guard let hashed, current == hashed else { return false }
        return !linked || (hashedBookmark != nil && hashedBookmark == currentBookmark)
    }
}

/// Durable intent to remove a deleted book's app-owned files. It is written before the rows are
/// deleted and replayed (at launch and before later deletions) until every file is gone, so a kill
/// or I/O error between the catalog commit and the removal cannot leave unreferenced bytes behind.
public struct LibraryDeletionJournal: Codable, Hashable, Sendable {
    /// What identifies one file on disk when its book was deleted. A file found at the same path
    /// later with another fingerprint is someone else's (a restore or import reused the ID).
    public struct FileFingerprint: Codable, Hashable, Sendable {
        public var size: UInt64
        public var inode: UInt64
        public var device: Int64
        public var modifiedNanoseconds: Int64

        public init(size: UInt64, inode: UInt64, device: Int64, modifiedNanoseconds: Int64) {
            self.size = size
            self.inode = inode
            self.device = device
            self.modifiedNanoseconds = modifiedNanoseconds
        }
    }

    /// A managed file of the deleted book, tracked per path so cleanup of one location never
    /// depends on what happens at the other.
    public struct ManagedFile: Codable, Hashable, Sendable {
        public var path: String
        /// Nil for entries written before fingerprints were recorded.
        public var fingerprint: FileFingerprint?

        public init(path: String, fingerprint: FileFingerprint?) {
            self.path = path
            self.fingerprint = fingerprint
        }
    }

    public struct Entry: Codable, Hashable, Sendable {
        public var bookID: UUID
        public var relativePath: String
        public var format: BookFormat
        public var storageMode: BookStorageMode
        public var isSecretVault: Bool
        public var contentSHA256: String?
        /// The managed files present when the book was deleted, or still to be removed. Nil in
        /// entries written before files were recorded: both managed locations are then candidates.
        public var files: [ManagedFile]?

        public init(_ book: Book, files: [ManagedFile]? = nil) {
            bookID = book.id
            relativePath = book.relativePath
            format = book.format
            storageMode = book.storageMode
            isSecretVault = book.isSecretVault
            contentSHA256 = book.contentSHA256
            self.files = files
        }

        private enum CodingKeys: String, CodingKey {
            case bookID, relativePath, format, storageMode, isSecretVault, contentSHA256, files
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            bookID = try values.decode(UUID.self, forKey: .bookID)
            relativePath = try values.decode(String.self, forKey: .relativePath)
            format = try values.decode(BookFormat.self, forKey: .format)
            // An unknown storage mode is treated as linked: its file is never removed.
            storageMode = ((try? values.decodeIfPresent(BookStorageMode.self, forKey: .storageMode)) ?? nil) ?? .linked
            isSecretVault = try values.decodeIfPresent(Bool.self, forKey: .isSecretVault) ?? false
            contentSHA256 = try values.decodeIfPresent(String.self, forKey: .contentSHA256)
            files = try values.decodeIfPresent([ManagedFile].self, forKey: .files)
        }
    }

    public enum FileAction: Hashable, Sendable {
        /// Still the deleted book's file and no row references it.
        case remove
        /// Gone, replaced by another file, or referenced by a live row: done without touching it.
        case release
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    /// Adds entries, replacing an older entry for the same book.
    public mutating func record(_ new: [Entry]) {
        let ids = Set(new.map(\.bookID))
        entries.removeAll { ids.contains($0.bookID) }
        entries.append(contentsOf: new)
    }

    /// The managed files replay has to consider: the recorded ones (only at the book's own managed
    /// locations), or both locations for entries without a record. Never a linked original.
    public static func candidateFiles(for entry: Entry) -> [ManagedFile] {
        guard entry.storageMode == .copied, let paths = managedPaths(for: entry) else { return [] }
        guard let files = entry.files else { return paths.map { ManagedFile(path: $0, fingerprint: nil) } }
        return files.filter { paths.contains($0.path) }
    }

    /// `referenced`: a live row records this path. `current`: the fingerprint of the file now at the
    /// path, nil when there is none.
    public static func action(for file: ManagedFile, referenced: Bool, current: FileFingerprint?) -> FileAction {
        guard !referenced, let current else { return .release }
        if let recorded = file.fingerprint, recorded != current { return .release }
        return .remove
    }

    /// Covers and converted copies are keyed by book ID, so a live row with the ID (a rolled-back
    /// deletion or a restore that brought the ID back) owns them now.
    public static func removesIDKeyedFiles(for entry: Entry, liveIDs: Set<UUID>) -> Bool {
        !liveIDs.contains(entry.bookID)
    }

    /// The public and vault locations of a managed file named after its own book ID, or nil when
    /// the recorded path is anything else.
    public static func managedPaths(for entry: Entry) -> [String]? {
        let publicPrefix = "Library/"
        let vaultPrefix = "Library/.secret/"
        let path = entry.relativePath
        let name: String
        if path.hasPrefix(vaultPrefix) {
            name = String(path.dropFirst(vaultPrefix.count))
        } else if path.hasPrefix(publicPrefix) {
            name = String(path.dropFirst(publicPrefix.count))
        } else {
            return nil
        }
        let suffix = (name as NSString).pathExtension
        guard !suffix.isEmpty, name == "\(entry.bookID.uuidString).\(suffix)", !name.contains("/") else { return nil }
        let primary = entry.isSecretVault ? vaultPrefix + name : publicPrefix + name
        let alternate = entry.isSecretVault ? publicPrefix + name : vaultPrefix + name
        guard primary == path || alternate == path else { return nil }
        return [path, path == primary ? alternate : primary]
    }
}
