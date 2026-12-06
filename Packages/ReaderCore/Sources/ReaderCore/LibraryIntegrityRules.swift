import Foundation

// Matches are made while the import is suspended; recheck the row and file at commit.
public enum ImportDuplicateRevalidation {
    public static func stillMatches(current: Book?, matched: Book) -> Bool {
        guard let current, current.id == matched.id, !current.isSecretVault, !matched.isSecretVault else { return false }
        return current.storageMode == matched.storageMode && current.format == matched.format
            && current.relativePath == matched.relativePath && current.fileSizeBytes == matched.fileSizeBytes
            && current.contentSHA256?.lowercased() == matched.contentSHA256?.lowercased()
    }

    public static func isSameFile<Identity: Equatable>(
        hashed: Identity?, current: Identity?, linked: Bool, hashedBookmark: Data?, currentBookmark: Data?
    ) -> Bool {
        guard let hashed, current == hashed else { return false }
        return !linked || (hashedBookmark != nil && hashedBookmark == currentBookmark)
    }
}

// Write before deleting rows, and replay until every file is gone.
public struct LibraryDeletionJournal: Codable, Hashable, Sendable {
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

    public struct ManagedFile: Codable, Hashable, Sendable {
        public var path: String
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
        case remove
        case release
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    public mutating func record(_ new: [Entry]) {
        let ids = Set(new.map(\.bookID))
        entries.removeAll { ids.contains($0.bookID) }
        entries.append(contentsOf: new)
    }

    public static func candidateFiles(for entry: Entry) -> [ManagedFile] {
        guard entry.storageMode == .copied, let paths = managedPaths(for: entry) else { return [] }
        guard let files = entry.files else { return paths.map { ManagedFile(path: $0, fingerprint: nil) } }
        return files.filter { paths.contains($0.path) }
    }

    public static func action(for file: ManagedFile, referenced: Bool, current: FileFingerprint?) -> FileAction {
        guard !referenced, let current else { return .release }
        if let recorded = file.fingerprint, recorded != current { return .release }
        return .remove
    }

    public static func removesIDKeyedFiles(for entry: Entry, liveIDs: Set<UUID>) -> Bool {
        !liveIDs.contains(entry.bookID)
    }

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
