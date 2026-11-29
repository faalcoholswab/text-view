import Foundation

public enum ReadingStatsBackupProvenance: String, Codable, Hashable, Sendable {
    case publicOnly
}

public struct LibraryBackupSnapshot: Codable, Hashable, Sendable {
    /// Organization, reading stats, theme presets and archive member paths are additive
    /// keys: older app versions can still read the V1 JSON and skip keys they don't recognize.
    public static let currentVersion = 1

    /// On restore, match by bookID first, then by (title, fileSizeBytes).
    public struct BookEntry: Codable, Hashable, Sendable {
        public var bookID: UUID
        public var title: String
        public var fileSizeBytes: UInt64
        public var preferredEncodingID: String?
        public var progress: ReadingProgress?
        public var bookmarks: [Bookmark]
        /// Absent in Stage 1 backups, which only contained text; positions are only
        /// meaningful for a book of the same format (byte offset vs. page index).
        public var format: BookFormat
        // Absent in backups written before library organization; they decode with the `Book` defaults.
        public var contentSHA256: String?
        public var folderID: UUID?
        public var tagIDs: [UUID]
        public var seriesTitle: String?
        public var seriesIndex: Double?
        public var author: String?
        public var isSecretVault: Bool
        public var storageMode: BookStorageMode
        public var customVoiceID: String?
        /// Relative ZIP member path in a full `.tvbackup` archive; nil for a JSON-only backup.
        /// Archive readers must validate this untrusted path before extracting any files.
        public var archiveFilePath: String?
        /// The book's own viewer settings (`ViewerSettingsScope.book`); nil when it uses the app
        /// default, and absent in backups written before per-book settings.
        public var viewerSettingsOverride: ViewerSettingsOverride?

        public init(
            bookID: UUID, title: String, fileSizeBytes: UInt64, preferredEncodingID: String?,
            progress: ReadingProgress?, bookmarks: [Bookmark], format: BookFormat = .plainText,
            contentSHA256: String? = nil, folderID: UUID? = nil, tagIDs: [UUID] = [],
            seriesTitle: String? = nil, seriesIndex: Double? = nil, author: String? = nil,
            isSecretVault: Bool = false, storageMode: BookStorageMode = .copied, customVoiceID: String? = nil,
            archiveFilePath: String? = nil, viewerSettingsOverride: ViewerSettingsOverride? = nil
        ) {
            self.viewerSettingsOverride = viewerSettingsOverride
            self.bookID = bookID
            self.title = title
            self.fileSizeBytes = fileSizeBytes
            self.preferredEncodingID = preferredEncodingID
            self.progress = progress
            self.bookmarks = bookmarks
            self.format = format
            self.contentSHA256 = contentSHA256
            self.folderID = folderID
            self.tagIDs = tagIDs
            self.seriesTitle = seriesTitle
            self.seriesIndex = seriesIndex
            self.author = author
            self.isSecretVault = isSecretVault
            self.storageMode = storageMode
            self.customVoiceID = customVoiceID
            self.archiveFilePath = archiveFilePath
        }

        private enum CodingKeys: String, CodingKey {
            case bookID, title, fileSizeBytes, preferredEncodingID, progress, bookmarks, format
            case contentSHA256, folderID, tagIDs, seriesTitle, seriesIndex, author, isSecretVault, storageMode
            case customVoiceID, archiveFilePath, viewerSettingsOverride
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                bookID: try values.decode(UUID.self, forKey: .bookID),
                title: try values.decode(String.self, forKey: .title),
                fileSizeBytes: try values.decode(UInt64.self, forKey: .fileSizeBytes),
                preferredEncodingID: try values.decodeIfPresent(String.self, forKey: .preferredEncodingID),
                progress: try values.decodeIfPresent(ReadingProgress.self, forKey: .progress),
                bookmarks: try values.decode([Bookmark].self, forKey: .bookmarks),
                format: try values.decodeIfPresent(BookFormat.self, forKey: .format) ?? .plainText,
                contentSHA256: try values.decodeIfPresent(String.self, forKey: .contentSHA256),
                folderID: try values.decodeIfPresent(UUID.self, forKey: .folderID),
                tagIDs: try values.decodeIfPresent([UUID].self, forKey: .tagIDs) ?? [],
                seriesTitle: try values.decodeIfPresent(String.self, forKey: .seriesTitle),
                seriesIndex: try values.decodeIfPresent(Double.self, forKey: .seriesIndex),
                author: try values.decodeIfPresent(String.self, forKey: .author),
                isSecretVault: try values.decodeIfPresent(Bool.self, forKey: .isSecretVault) ?? false,
                // A storage mode from a newer app version reads as the default, like `Book`.
                storageMode: ((try? values.decodeIfPresent(BookStorageMode.self, forKey: .storageMode)) ?? nil) ?? .copied,
                customVoiceID: try values.decodeIfPresent(String.self, forKey: .customVoiceID),
                archiveFilePath: try values.decodeIfPresent(String.self, forKey: .archiveFilePath),
                // Unreadable book settings never cost the rest of the backup.
                viewerSettingsOverride: (try? values.decodeIfPresent(ViewerSettingsOverride.self, forKey: .viewerSettingsOverride)) ?? nil
            )
        }
    }

    /// A book a full archive lists without its file, and why the export could not include it.
    public struct MissingBookFile: Codable, Hashable, Sendable {
        public enum Reason: String, Codable, Hashable, Sendable {
            /// The original could not be opened or read (e.g. a linked file that is gone or not downloaded).
            case unavailable
            /// The file no longer matched its recorded size or digest while it was copied.
            case changed

            public init(from decoder: Decoder) throws {
                // A reason from a newer app version still reads as a missing file.
                self = Reason(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unavailable
            }
        }

        public var bookID: UUID
        public var reason: Reason

        public init(bookID: UUID, reason: Reason) {
            self.bookID = bookID
            self.reason = reason
        }
    }

    public enum BackupError: Error, Equatable, Sendable { case unsupportedVersion(Int), malformed }

    public var version: Int
    public var exportedAt: Date
    public var books: [BookEntry]
    public var viewerSettings: ViewerSettings
    public var folders: [BookFolder]
    public var tags: [BookTag]
    public var collections: [BookCollection]
    /// `bookID` refers to `BookEntry.bookID`, which may differ from the matched book's ID on restore.
    public var annotations: [BookAnnotation]
    /// Nil when the backup did not include reading history.
    public var readingStats: ReadingStats?
    /// Absent for mixed-vault snapshots and older backups whose daily counters have no provenance.
    public var readingStatsProvenance: ReadingStatsBackupProvenance?
    /// Optional standalone preset payload. Nil leaves `viewerSettings.customThemePresets` as the
    /// only preset source; an explicit empty list is preserved separately from an absent key.
    public var customThemePresets: [CustomThemePreset]?
    /// Full archives only: books listed without a file. Absent in JSON backups and in archives
    /// written before it was recorded; `archiveMissingBookIDs` covers those too.
    public var missingBookFiles: [MissingBookFile]?
    /// Series and folder viewer settings layers by `ViewerSettingsScope.storageKey`, only those
    /// the backup's books use; book layers travel in `BookEntry.viewerSettingsOverride`. Empty in
    /// older backups.
    public var groupViewerSettings: [String: ViewerSettingsOverride] = [:]

    /// Books in a full archive that carry no file (every archived book records its member path).
    public var archiveMissingBookIDs: [UUID] {
        books.lazy.filter { $0.archiveFilePath == nil }.map(\.bookID)
    }

    /// A full archive that contains the file of every book it lists.
    public var isCompleteArchive: Bool { books.allSatisfy { $0.archiveFilePath != nil } }

    public init(
        exportedAt: Date = Date(), books: [BookEntry], viewerSettings: ViewerSettings,
        folders: [BookFolder] = [], tags: [BookTag] = [], collections: [BookCollection] = [],
        annotations: [BookAnnotation] = [], readingStats: ReadingStats? = nil,
        customThemePresets: [CustomThemePreset]? = nil,
        readingStatsProvenance: ReadingStatsBackupProvenance? = nil
    ) {
        version = Self.currentVersion
        self.exportedAt = exportedAt
        self.books = books
        self.viewerSettings = viewerSettings
        self.folders = folders
        self.tags = tags
        self.collections = collections
        self.annotations = annotations
        self.readingStats = readingStats
        self.readingStatsProvenance = readingStats == nil ? nil : readingStatsProvenance
        self.customThemePresets = customThemePresets
    }

    private enum CodingKeys: String, CodingKey {
        case version, exportedAt, books, viewerSettings, folders, tags, collections, annotations
        case readingStats, customThemePresets, readingStatsProvenance, missingBookFiles, groupViewerSettings
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        exportedAt = try values.decode(Date.self, forKey: .exportedAt)
        books = try values.decode([BookEntry].self, forKey: .books)
        viewerSettings = try values.decode(ViewerSettings.self, forKey: .viewerSettings)
        folders = try values.decodeIfPresent([BookFolder].self, forKey: .folders) ?? []
        tags = try values.decodeIfPresent([BookTag].self, forKey: .tags) ?? []
        collections = try values.decodeIfPresent([BookCollection].self, forKey: .collections) ?? []
        annotations = try values.decodeIfPresent([BookAnnotation].self, forKey: .annotations) ?? []
        readingStats = try values.decodeIfPresent(ReadingStats.self, forKey: .readingStats)
        if readingStats != nil {
            readingStatsProvenance = try? values.decodeIfPresent(ReadingStatsBackupProvenance.self, forKey: .readingStatsProvenance)
        } else {
            readingStatsProvenance = nil
        }
        customThemePresets = try values.decodeIfPresent([CustomThemePreset].self, forKey: .customThemePresets)
        // Informational only; a malformed list must not make the backup unrestorable.
        missingBookFiles = (try? values.decodeIfPresent([MissingBookFile].self, forKey: .missingBookFiles)) ?? nil
        // Unreadable layers never cost the rest of the backup.
        groupViewerSettings = ((try? values.decodeIfPresent(
            [String: ViewerSettingsOverride].self, forKey: .groupViewerSettings
        )) ?? nil) ?? [:]
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(Self.timestamp(for: date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(fromJSON data: Data) throws -> LibraryBackupSnapshot {
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            return try Self.parseTimestamp(value)
        }
        guard let header = try? decoder.decode(Header.self, from: data) else { throw BackupError.malformed }
        guard header.version <= currentVersion else { throw BackupError.unsupportedVersion(header.version) }
        guard header.version > 0, let snapshot = try? decoder.decode(Self.self, from: data) else {
            throw BackupError.malformed
        }
        return snapshot
    }

    // Format the fractional part separately: Foundation's fractional
    // formatter can round to milliseconds on older SDKs.
    private static func timestamp(for date: Date) throws -> String {
        let interval = date.timeIntervalSinceReferenceDate
        guard interval.isFinite else { throw BackupError.malformed }
        var whole = interval.rounded(.down)
        var fraction = Int(((interval - whole) * 1_000_000_000).rounded())
        if fraction == 1_000_000_000 {
            whole += 1
            fraction = 0
        }
        let seconds = Date.ISO8601FormatStyle().format(Date(timeIntervalSinceReferenceDate: whole))
        let digits = String(fraction)
        return "\(seconds.dropLast()).\(String(repeating: "0", count: 9 - digits.count))\(digits)Z"
    }

    private static func parseTimestamp(_ value: String) throws -> Date {
        let style = Date.ISO8601FormatStyle()
        guard let dot = value.firstIndex(of: ".") else { return try style.parse(value) }
        let start = value.index(after: dot)
        guard let zone = value[start...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) else {
            throw BackupError.malformed
        }
        let digits = value[start..<zone]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let fraction = Double("0." + digits) else { throw BackupError.malformed }
        let whole = try style.parse(String(value[..<dot]) + value[zone...])
        return whole.addingTimeInterval(fraction)
    }
}
