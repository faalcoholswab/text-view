import Foundation

public struct ArchiveEntry: Codable, Sendable, Hashable, Identifiable {
    /// Stable within an open archive; callers must not interpret the value as a path.
    public struct ID: Codable, Sendable, Hashable {
        private let value: UUID

        public init() {
            value = UUID()
        }
    }

    public enum Kind: String, Codable, Sendable, Hashable {
        case file, directory, symlink, hardlink, other
    }

    public let id: ID
    public let path: String
    public let kind: Kind

    public init(id: ID = ID(), path: String, kind: Kind) {
        self.id = id
        self.path = path
        self.kind = kind
    }

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "bmp"]

    fileprivate var isImagePage: Bool {
        kind == .file && Self.imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}

public struct ArchiveOpenLimits: Sendable, Hashable {
    public let maxEntryCount: UInt64
    public let maxTotalUncompressedBytes: UInt64
    public let maxEntryBytes: UInt64
    /// Maximum uncompressed bytes per compressed byte. `.max` disables the check.
    public let maxCompressionRatio: UInt64
    /// Ratio checks apply only above this uncompressed byte count.
    public let compressionRatioFloorBytes: UInt64
    /// ZIP: Maximum encoded byte length of each filename or Unicode path override.
    public let maxPathBytes: UInt64
    /// ZIP: Maximum number of slash-separated components per path.
    public let maxPathComponents: UInt64
    /// ZIP: Total encoded filename bytes, including ignored entries and CRC-matched override candidates.
    /// An ambiguous filename is charged twice to budget for both collision keys.
    public let maxIndexNameBytes: UInt64

    public init(
        maxEntryCount: UInt64,
        maxTotalUncompressedBytes: UInt64,
        maxEntryBytes: UInt64 = .max,
        maxCompressionRatio: UInt64 = .max,
        compressionRatioFloorBytes: UInt64 = 0,
        maxPathBytes: UInt64 = .max,
        maxPathComponents: UInt64 = .max,
        maxIndexNameBytes: UInt64 = .max
    ) {
        self.maxEntryCount = maxEntryCount
        self.maxTotalUncompressedBytes = maxTotalUncompressedBytes
        self.maxEntryBytes = maxEntryBytes
        self.maxCompressionRatio = maxCompressionRatio
        self.compressionRatioFloorBytes = compressionRatioFloorBytes
        self.maxPathBytes = maxPathBytes
        self.maxPathComponents = maxPathComponents
        self.maxIndexNameBytes = maxIndexNameBytes
    }

    public static let comicBook = ArchiveOpenLimits(
        maxEntryCount: 20_000,
        maxTotalUncompressedBytes: 4 * 1_024 * 1_024 * 1_024,
        maxEntryBytes: 256 * 1_024 * 1_024,
        maxCompressionRatio: 200,
        compressionRatioFloorBytes: 256 * 1_024,
        maxPathBytes: 1_024,
        maxPathComponents: 64,
        maxIndexNameBytes: 16 * 1_024 * 1_024
    )
}

public struct ZipArchiveFile: ArchiveOpening {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func open(limits: ArchiveOpenLimits) throws -> any ArchiveReading {
        try ZipArchiveReader(fileURL: fileURL, limits: limits)
    }
}

public protocol ArchiveOpening: Sendable {
    /// Reject over-limit archives, links, and unsafe paths before exposing entries.
    /// Paths must be nonempty and relative, with no dot components, backslashes,
    /// NULs, or colon (including drive-qualified paths). Count all entries and
    /// their cumulative uncompressed sizes without integer overflow.
    func open(limits: ArchiveOpenLimits) throws -> any ArchiveReading
}

public protocol ArchiveReading: Sendable {
    func listEntries() throws -> [ArchiveEntry]
    /// Read a regular file by ID without extracting to disk. Enforce the caller's
    /// cap and the archive-wide size limit against actual uncompressed sizes
    /// during decoding; do not trust header sizes alone or return partial output.
    func readEntry(id: ArchiveEntry.ID, maxOutputBytes: UInt64) throws -> Data
    /// The uncompressed size a regular file declares, or nil when unknown. A planning hint only:
    /// `readEntry` still enforces the actual size.
    func declaredSize(id: ArchiveEntry.ID) -> UInt64?
}

extension ArchiveReading {
    public func declaredSize(id: ArchiveEntry.ID) -> UInt64? { nil }

    /// Selects image entries and sorts their full paths numerically, ignoring case.
    public func imagePages() throws -> [ArchiveEntry] {
        try listEntries()
            .filter(\.isImagePage)
            .sorted { ArchivePathOrder.areInIncreasingOrder($0.path, $1.path) }
    }

    public func firstImagePage() throws -> ArchiveEntry? {
        try listEntries().lazy.filter(\.isImagePage)
            .min { ArchivePathOrder.areInIncreasingOrder($0.path, $1.path) }
    }
}

public enum StreamingComicValidation: Equatable, Sendable {
    case noPages, unreadablePages, readable, pageTooLarge

    /// Both callbacks consume and validate the current member to EOF; only `probe` retains its bytes.
    public mutating func consume(
        _ entry: ArchiveEntry, size: UInt64, maxPageBytes: UInt64,
        probe: () throws -> Bool, drain: () throws -> Void
    ) throws {
        if entry.isImagePage {
            if size > maxPageBytes {
                self = .pageTooLarge
            } else if self == .noPages || self == .unreadablePages {
                self = try probe() ? .readable : .unreadablePages
                return
            }
        }
        try drain()
    }
}

public enum ArchiveReadError: Error, Equatable, Sendable {
    case entryNotFound(ArchiveEntry.ID)
    case entryIsNotFile(ArchiveEntry.ID)
    case outputLimitExceeded(limit: UInt64)
    case unsupportedCompressionMethod(UInt16)
    case unsupportedEntryExtraField(UInt16)
    case corruptedEntry
    case checksumMismatch
    case entryTooLarge(limit: UInt64)
    case compressionRatioExceeded(limit: UInt64)
    case unreadableFile
}

public enum ArchiveOpenError: Error, Equatable, Sendable {
    case unsafePath(String)
    case disallowedLink(String)
    case duplicateEntryID(ArchiveEntry.ID)
    case entryCountLimitExceeded(limit: UInt64)
    case totalUncompressedLimitExceeded(limit: UInt64)
    case notZipArchive
    case corruptedArchive
    case encryptedArchive
    case unsupportedArchive
    case unreadableFile
    case unsupportedEntryType(String)
    case unsupportedEntryExtraField(UInt16)
    case duplicatePath(String)
    case pathByteLimitExceeded(limit: UInt64)
    case pathComponentLimitExceeded(limit: UInt64)
    case indexNameByteLimitExceeded(limit: UInt64)
    case entryTooLarge(limit: UInt64)
    case compressionRatioExceeded(limit: UInt64)
}

/// An archive backed by already-materialized records, useful as a test double.
public struct InMemoryArchive: ArchiveReading {
    public struct Record: Sendable {
        public let entry: ArchiveEntry
        public let bytes: Data

        public init(entry: ArchiveEntry, bytes: Data = Data()) {
            self.entry = entry
            self.bytes = bytes
        }
    }

    private let entries: [ArchiveEntry]
    private let records: [ArchiveEntry.ID: Record]

    public init(entries: [Record], limits: ArchiveOpenLimits) throws {
        guard UInt64(entries.count) <= limits.maxEntryCount else {
            throw ArchiveOpenError.entryCountLimitExceeded(limit: limits.maxEntryCount)
        }
        var records: [ArchiveEntry.ID: Record] = [:]
        var remaining = limits.maxTotalUncompressedBytes
        for record in entries {
            let entry = record.entry
            guard Self.isSafePath(entry.path) else { throw ArchiveOpenError.unsafePath(entry.path) }
            guard entry.kind != .symlink, entry.kind != .hardlink else {
                throw ArchiveOpenError.disallowedLink(entry.path)
            }
            guard records[entry.id] == nil else { throw ArchiveOpenError.duplicateEntryID(entry.id) }
            let size = UInt64(record.bytes.count)
            guard size <= limits.maxEntryBytes else {
                throw ArchiveOpenError.entryTooLarge(limit: limits.maxEntryBytes)
            }
            guard size <= remaining else {
                throw ArchiveOpenError.totalUncompressedLimitExceeded(limit: limits.maxTotalUncompressedBytes)
            }
            remaining -= size
            records[entry.id] = record
        }
        self.entries = entries.map(\.entry)
        self.records = records
    }

    public func listEntries() throws -> [ArchiveEntry] {
        entries
    }

    public func readEntry(id: ArchiveEntry.ID, maxOutputBytes: UInt64) throws -> Data {
        guard let record = records[id] else { throw ArchiveReadError.entryNotFound(id) }
        guard record.entry.kind == .file else { throw ArchiveReadError.entryIsNotFile(id) }
        // Unlike a compressed entry, these bytes are already materialized; their
        // true length can be checked before returning any output.
        guard UInt64(record.bytes.count) <= maxOutputBytes else {
            throw ArchiveReadError.outputLimitExceeded(limit: maxOutputBytes)
        }
        return record.bytes
    }

    public func declaredSize(id: ArchiveEntry.ID) -> UInt64? {
        records[id].flatMap { $0.entry.kind == .file ? UInt64($0.bytes.count) : nil }
    }

    private static func isSafePath(_ path: String) -> Bool {
        let bytes = path.utf8
        guard let first = bytes.first, first != 0x2F,
              !bytes.contains(where: { $0 == 0 || $0 == 0x5C || $0 == 0x3A }) else { return false }
        return !bytes.split(separator: 0x2F).contains {
            $0.elementsEqual([0x2E]) || $0.elementsEqual([0x2E, 0x2E])
        }
    }
}
