import Foundation

/// Decides which local book a backup entry restores into, and whether its positional data
/// (progress, bookmarks, annotations, text offsets) may be applied there.
///
/// Positions are only meaningful in the exact file they were recorded in, so they are applied
/// only when the backup's stored digest equals the digest of the local file's current bytes
/// (hashed by the caller, see `contentCheckCandidates`; a recorded digest can be stale). A same-ID or
/// unambiguous same-title match without that proof still receives fill-only metadata (tags,
/// folder, series, author). A match on size and format alone is never made.
public enum BackupRestoreMatching {
    public struct Candidate: Hashable, Sendable {
        public var id: UUID
        public var title: String
        public var fileSizeBytes: UInt64
        public var format: BookFormat
        public var isSecretVault: Bool
        public var contentSHA256: String?

        public init(id: UUID, title: String, fileSizeBytes: UInt64, format: BookFormat,
                    isSecretVault: Bool, contentSHA256: String?) {
            self.id = id
            self.title = title
            self.fileSizeBytes = fileSizeBytes
            self.format = format
            self.isSecretVault = isSecretVault
            self.contentSHA256 = contentSHA256
        }

        public init(_ entry: LibraryBackupSnapshot.BookEntry) {
            self.init(id: entry.bookID, title: entry.title, fileSizeBytes: entry.fileSizeBytes, format: entry.format,
                      isSecretVault: entry.isSecretVault, contentSHA256: entry.contentSHA256)
        }

        fileprivate var digest: String? { BackupRestoreMatching.normalizedDigest(contentSHA256) }
    }

    public enum Outcome: Hashable, Sendable {
        /// `contentVerified`: the stored digests prove the same file, so positional data applies.
        case matched(localID: UUID, contentVerified: Bool)
        /// The entry's ID belongs to a vault book but the entry is public.
        case vaultConflict
        case unmatched
    }

    /// Lowercase 64-digit hex, or nil for anything that cannot identify content.
    public static func normalizedDigest(_ digest: String?) -> String? {
        guard let value = digest?.lowercased(), value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    /// Both sides carry the same stored digest for a file of the same size and format.
    public static func isSameContent(_ entry: Candidate, _ local: Candidate) -> Bool {
        guard let digest = entry.digest, digest == local.digest else { return false }
        return entry.format == local.format && entry.fileSizeBytes == local.fileSizeBytes
    }

    /// Local books whose file has to be hashed before matching: only a file of the same format and
    /// size as an entry with a digest can be proved to hold that entry's content. The caller hashes
    /// their bytes (a recorded digest can be stale) and passes the result as their `contentSHA256`.
    public static func contentCheckCandidates(entries: [Candidate], locals: [Candidate]) -> Set<UUID> {
        struct SizeKey: Hashable {
            let format: BookFormat
            let size: UInt64
        }
        let keys = Set(entries.lazy.filter { $0.digest != nil }.map { SizeKey(format: $0.format, size: $0.fileSizeBytes) })
        return Set(locals.lazy.filter { keys.contains(SizeKey(format: $0.format, size: $0.fileSizeBytes)) }.map(\.id))
    }

    /// One side of a content-based reuse decision: a book and the verified digest of its file.
    public struct ContentRef: Hashable, Sendable {
        public var id: UUID
        public var format: BookFormat
        public var digest: String

        public init(id: UUID, format: BookFormat, digest: String) {
            self.id = id
            self.format = format
            self.digest = digest
        }
    }

    /// Entry ID → local ID for archived files that may reuse an existing local copy instead of being
    /// installed again. Only a match unique on both sides counts: two entries or two local copies
    /// with the same content leave every one of them to be installed separately, whatever their order.
    public static func uniqueContentMatches(entries: [ContentRef], locals: [ContentRef]) -> [UUID: UUID] {
        struct Key: Hashable {
            let format: BookFormat
            let digest: String
        }
        func grouped(_ refs: [ContentRef]) -> [Key: [UUID]] {
            var result: [Key: [UUID]] = [:]
            for ref in refs {
                guard let digest = normalizedDigest(ref.digest) else { continue }
                result[Key(format: ref.format, digest: digest), default: []].append(ref.id)
            }
            return result
        }
        let localsByKey = grouped(locals)
        var result: [UUID: UUID] = [:]
        for (key, ids) in grouped(entries) {
            guard ids.count == 1, let entryID = ids.first, let matches = localsByKey[key], matches.count == 1,
                  let localID = matches.first else { continue }
            result[entryID] = localID
        }
        return result
    }

    /// Outcomes keyed by entry ID. `locals` are the books this restore may touch. Every
    /// tier requires a match that is unambiguous on both sides, so the result never depends on
    /// backup order, and a local book is claimed at most once. Entries sharing one ID cannot be
    /// told apart by their key, so every one of them stays unmatched and their ID is claimed.
    public static func match(entries allEntries: [Candidate], locals: [Candidate]) -> [UUID: Outcome] {
        struct ContentKey: Hashable {
            let digest: String
            let format: BookFormat
            let vault: Bool
        }
        struct TitleKey: Hashable {
            let title: String
            let size: UInt64
            let format: BookFormat
            let vault: Bool
        }
        var byID: [UUID: Candidate] = [:]
        for local in locals { byID[local.id] = local }
        var claimed = Set<UUID>()
        var outcomes: [UUID: Outcome] = [:]
        var entryIDCounts: [UUID: Int] = [:]
        for entry in allEntries { entryIDCounts[entry.id, default: 0] += 1 }
        let duplicatedIDs = Set(entryIDCounts.lazy.filter { $0.value > 1 }.map(\.key))
        for id in duplicatedIDs {
            outcomes[id] = .unmatched
            claimed.insert(id)
        }
        let entries = duplicatedIDs.isEmpty ? allEntries : allEntries.filter { !duplicatedIDs.contains($0.id) }

        // 1. Same ID: the same record, but its file may have been replaced since the backup.
        var fallback: [Candidate] = []
        for entry in entries {
            guard let local = byID[entry.id] else {
                fallback.append(entry)
                continue
            }
            if local.isSecretVault && !entry.isSecretVault {
                outcomes[entry.id] = .vaultConflict
            } else if local.format == entry.format, local.isSecretVault == entry.isSecretVault,
                      claimed.insert(local.id).inserted {
                outcomes[entry.id] = .matched(localID: local.id, contentVerified: isSameContent(entry, local))
            } else {
                outcomes[entry.id] = .unmatched
            }
        }

        // 2. Same stored content under another ID (e.g. the book was imported again on this device).
        var localsByContent: [ContentKey: [Candidate]] = [:]
        for local in locals {
            guard let digest = local.digest else { continue }
            localsByContent[ContentKey(digest: digest, format: local.format, vault: local.isSecretVault), default: []]
                .append(local)
        }
        var entryContentCounts: [ContentKey: Int] = [:]
        for entry in fallback {
            guard let digest = entry.digest else { continue }
            entryContentCounts[ContentKey(digest: digest, format: entry.format, vault: entry.isSecretVault), default: 0] += 1
        }
        var afterContent: [Candidate] = []
        for entry in fallback {
            if let digest = entry.digest {
                let key = ContentKey(digest: digest, format: entry.format, vault: entry.isSecretVault)
                if entryContentCounts[key] == 1, let candidates = localsByContent[key], candidates.count == 1,
                   let local = candidates.first, isSameContent(entry, local), claimed.insert(local.id).inserted {
                    outcomes[entry.id] = .matched(localID: local.id, contentVerified: true)
                    continue
                }
            }
            afterContent.append(entry)
        }

        // 3. Unambiguous title, size and format: metadata always, positions only with equal digests.
        var localsByTitle: [TitleKey: [Candidate]] = [:]
        for local in locals {
            localsByTitle[TitleKey(title: local.title, size: local.fileSizeBytes, format: local.format,
                                   vault: local.isSecretVault), default: []].append(local)
        }
        var entryTitleCounts: [TitleKey: Int] = [:]
        for entry in afterContent {
            entryTitleCounts[TitleKey(title: entry.title, size: entry.fileSizeBytes, format: entry.format,
                                      vault: entry.isSecretVault), default: 0] += 1
        }
        for entry in afterContent {
            let key = TitleKey(title: entry.title, size: entry.fileSizeBytes, format: entry.format, vault: entry.isSecretVault)
            if entryTitleCounts[key] == 1, let candidates = localsByTitle[key], candidates.count == 1,
               let local = candidates.first, claimed.insert(local.id).inserted {
                outcomes[entry.id] = .matched(localID: local.id, contentVerified: isSameContent(entry, local))
            } else {
                outcomes[entry.id] = .unmatched
            }
        }
        return outcomes
    }
}
