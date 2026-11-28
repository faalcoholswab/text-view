import Foundation

/// What a synced record describes. The raw value is the prefix of the record name; `recordType`
/// is the CloudKit record type.
public enum CloudSyncRecordKind: String, Codable, CaseIterable, Sendable, Hashable {
    case bookMeta, readingProgress, bookmark, annotation, folder, tag, collection, readingStats, viewerSettings

    public var recordType: String {
        switch self {
        case .bookMeta: return "BookMeta"
        case .readingProgress: return "ReadingProgress"
        case .bookmark: return "Bookmark"
        case .annotation: return "Annotation"
        case .folder: return "Folder"
        case .tag: return "Tag"
        case .collection: return "Collection"
        case .readingStats: return "ReadingStats"
        case .viewerSettings: return "ViewerSettings"
        }
    }

    public init?(recordType: String) {
        guard let kind = Self.allCases.first(where: { $0.recordType == recordType }) else { return nil }
        self = kind
    }

    /// Records that belong to one book. When the book is missing locally (deleted, not downloaded
    /// yet, or moved into the secret vault) they are parked, never tombstoned.
    public var isBookScoped: Bool {
        switch self {
        case .readingProgress, .bookmark, .annotation: return true
        case .bookMeta, .folder, .tag, .collection, .readingStats, .viewerSettings: return false
        }
    }

    /// Inbound records are applied in this order so folders and tags exist before books refer to
    /// them, and books before their progress, bookmarks, annotations and collections.
    public var applyOrder: Int {
        switch self {
        case .folder: return 0
        case .tag: return 1
        case .bookMeta: return 2
        case .collection: return 3
        case .readingProgress: return 4
        case .bookmark: return 5
        case .annotation: return 6
        case .readingStats: return 7
        case .viewerSettings: return 8
        }
    }

    /// `<kind>.<key>`: ASCII, well under CloudKit's 255-character record name limit.
    public func recordName(key: String) -> String { "\(rawValue).\(key)" }
}

/// Identifies a book across devices: the content digest when known, otherwise the local ID
/// (which then only matches on the device that created it).
public enum CloudSyncBookKey {
    public static func make(contentSHA256: String?, bookID: UUID) -> String {
        if let digest = contentSHA256?.lowercased(), digest.utf8.count == 64,
           digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            return "sha-\(digest)"
        }
        return "id-\(bookID.uuidString.lowercased())"
    }

    /// The content digest inside a key made from one.
    public static func contentSHA256(of key: String) -> String? {
        key.hasPrefix("sha-") ? String(key.dropFirst(4)) : nil
    }

    /// `<sha256>.<ext>` under `Documents/LibraryAssets/` in the iCloud Drive container.
    public static func assetFileName(contentSHA256: String, fileExtension: String) -> String {
        let suffix = fileExtension.lowercased().filter { $0.isLetter || $0.isNumber }
        return suffix.isEmpty ? contentSHA256.lowercased() : "\(contentSHA256.lowercased()).\(suffix)"
    }
}

/// One synced record: the merge metadata plus a JSON payload. A tombstone (`isDeleted`) keeps its
/// record name and timestamp so an older live copy delivered later cannot resurrect it.
public struct CloudSyncEnvelope: Codable, Sendable, Hashable {
    /// Records of any other version (the pre-release format was 1) are ignored on arrival.
    public static let currentVersion = 2

    public var version: Int
    public var recordID: String
    public var recordKind: CloudSyncRecordKind
    public var updatedAt: Date
    public var deviceID: String
    public var isDeleted: Bool
    /// The book a book-scoped or book-meta record belongs to.
    public var bookKey: String?
    /// Sorted-key JSON of the payload; empty for tombstones.
    public var payload: Data

    public init(
        version: Int = CloudSyncEnvelope.currentVersion, recordID: String, recordKind: CloudSyncRecordKind,
        updatedAt: Date, deviceID: String, isDeleted: Bool = false, bookKey: String? = nil, payload: Data = Data()
    ) {
        self.version = version
        self.recordID = recordID
        self.recordKind = recordKind
        self.updatedAt = updatedAt
        self.deviceID = deviceID
        self.isDeleted = isDeleted
        self.bookKey = bookKey
        self.payload = isDeleted ? Data() : payload
    }

    public static func make<Payload: Encodable>(
        _ kind: CloudSyncRecordKind, key: String, payload: Payload, updatedAt: Date, deviceID: String,
        bookKey: String? = nil
    ) throws -> CloudSyncEnvelope {
        CloudSyncEnvelope(
            recordID: kind.recordName(key: key), recordKind: kind, updatedAt: updatedAt, deviceID: deviceID,
            bookKey: bookKey, payload: try CloudSyncCoding.encode(payload)
        )
    }

    public func tombstone(at date: Date, deviceID: String) -> CloudSyncEnvelope {
        CloudSyncEnvelope(
            recordID: recordID, recordKind: recordKind, updatedAt: date, deviceID: deviceID,
            isDeleted: true, bookKey: bookKey
        )
    }

    public func decodePayload<Payload: Decodable>(_ type: Payload.Type) throws -> Payload {
        try CloudSyncCoding.decode(type, from: payload)
    }
}

/// Deterministic JSON for payloads and the journal file: equal values encode to equal bytes.
public enum CloudSyncCoding {
    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        try JSONDecoder().decode(type, from: data)
    }
}

/// Stable 64-bit FNV-1a digest (Swift's `Hasher` is seeded per process, so it cannot be stored).
public enum CloudSyncDigest {
    public static func hex(of data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}

/// A record as the local stores currently describe it, before it is compared with the journal.
public struct CloudSyncLocalRecord: Sendable, Hashable {
    public var recordID: String
    public var kind: CloudSyncRecordKind
    public var bookKey: String?
    public var payload: Data
    /// The record's own modification time (progress, folders, collections, annotations), or nil
    /// when the store keeps none; such records are stamped with the capture time when they change.
    public var modifiedAt: Date?
    /// Timestamp for the first upload of a record without `modifiedAt`, so enabling sync on a
    /// device does not make its old data look newer than edits made elsewhere.
    public var createdAt: Date

    public init(
        recordID: String, kind: CloudSyncRecordKind, bookKey: String? = nil, payload: Data,
        modifiedAt: Date? = nil, createdAt: Date
    ) {
        self.recordID = recordID
        self.kind = kind
        self.bookKey = bookKey
        self.payload = payload
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
    }

    public static func make<Payload: Encodable>(
        _ kind: CloudSyncRecordKind, key: String, payload: Payload, bookKey: String? = nil,
        modifiedAt: Date? = nil, createdAt: Date
    ) throws -> CloudSyncLocalRecord {
        CloudSyncLocalRecord(
            recordID: kind.recordName(key: key), kind: kind, bookKey: bookKey,
            payload: try CloudSyncCoding.encode(payload), modifiedAt: modifiedAt, createdAt: createdAt
        )
    }

    public var digest: String { CloudSyncDigest.hex(of: payload) }
}

// MARK: Payloads

/// Library metadata of a book; the file itself travels through iCloud Drive, if at all.
public struct CloudBookMetaPayload: Codable, Sendable, Hashable {
    public var bookKey: String
    public var title: String
    public var format: BookFormat
    public var fileExtension: String
    public var fileSizeBytes: UInt64
    public var contentSHA256: String?
    public var folderID: UUID?
    public var tagIDs: [UUID]
    public var seriesTitle: String?
    public var seriesIndex: Double?
    public var author: String?
    public var addedAt: Date

    public init(book: Book, bookKey: String) {
        self.bookKey = bookKey
        title = book.title
        format = book.format
        fileExtension = (book.relativePath as NSString).pathExtension.lowercased()
        fileSizeBytes = book.fileSizeBytes
        contentSHA256 = book.contentSHA256?.lowercased()
        folderID = book.folderID
        tagIDs = book.tagIDs
        seriesTitle = book.seriesTitle
        seriesIndex = book.seriesIndex
        author = book.author
        addedAt = book.addedAt
    }

    /// `<sha256>.<ext>` when the content digest is known.
    public var assetFileName: String? {
        contentSHA256.map { CloudSyncBookKey.assetFileName(contentSHA256: $0, fileExtension: fileExtension) }
    }
}

/// One device's latest reading position of a book, a candidate in `CloudReadingProgressMerge`.
public struct CloudReadingProgressCandidate: Codable, Sendable, Hashable {
    public var deviceID: String
    public var updatedAt: Date
    public var byteOffset: UInt64
    public var fraction: Double

    public init(deviceID: String, updatedAt: Date, byteOffset: UInt64, fraction: Double) {
        self.deviceID = deviceID
        self.updatedAt = updatedAt
        self.byteOffset = byteOffset
        self.fraction = fraction
    }
}

/// A book's reading position. A local record carries one position and no candidates; a synced
/// record carries the merge state (every device's latest position inside the tie window) and its
/// top-level fields name the winner.
public struct CloudReadingProgressPayload: Codable, Sendable, Hashable {
    public var bookKey: String
    public var byteOffset: UInt64
    public var fraction: Double
    public var updatedAt: Date?
    public var candidates: [CloudReadingProgressCandidate]

    public init(bookKey: String, progress: ReadingProgress) {
        self.init(
            bookKey: bookKey, byteOffset: progress.byteOffset, fraction: progress.fraction, updatedAt: progress.updatedAt
        )
    }

    public init(
        bookKey: String, byteOffset: UInt64, fraction: Double, updatedAt: Date? = nil,
        candidates: [CloudReadingProgressCandidate] = []
    ) {
        self.bookKey = bookKey
        self.byteOffset = byteOffset
        self.fraction = fraction
        self.updatedAt = updatedAt
        self.candidates = candidates
    }
}

/// Order-independent progress merge. The state keeps each device's latest position; positions
/// more than `window` seconds older than the newest one are dropped, and the furthest position
/// left wins (ties: later time, then larger device ID, then larger offset). Joining two states
/// is commutative, associative and idempotent, so every device converges on the same winner
/// whatever order the saves arrive in.
public enum CloudReadingProgressMerge {
    public static let window: TimeInterval = 5

    public static func normalized(_ candidates: [CloudReadingProgressCandidate]) -> [CloudReadingProgressCandidate] {
        var latest: [String: CloudReadingProgressCandidate] = [:]
        for candidate in candidates where candidate.fraction.isFinite
            && candidate.updatedAt.timeIntervalSinceReferenceDate.isFinite {
            if let existing = latest[candidate.deviceID], !supersedes(candidate, existing) { continue }
            latest[candidate.deviceID] = candidate
        }
        guard let newest = latest.values.map(\.updatedAt).max() else { return [] }
        let floor = newest.addingTimeInterval(-window)
        return latest.values.filter { $0.updatedAt >= floor }.sorted { $0.deviceID < $1.deviceID }
    }

    public static func winner(_ candidates: [CloudReadingProgressCandidate]) -> CloudReadingProgressCandidate? {
        candidates.max { lhs, rhs in
            (lhs.fraction, lhs.updatedAt, lhs.deviceID, lhs.byteOffset) < (rhs.fraction, rhs.updatedAt, rhs.deviceID, rhs.byteOffset)
        }
    }

    /// The merge state of `candidates`; nil when none is valid.
    public static func state(bookKey: String, candidates: [CloudReadingProgressCandidate]) -> CloudReadingProgressPayload? {
        let kept = normalized(candidates)
        guard let best = winner(kept) else { return nil }
        return CloudReadingProgressPayload(
            bookKey: bookKey, byteOffset: best.byteOffset, fraction: best.fraction, updatedAt: best.updatedAt,
            candidates: kept
        )
    }

    public static func join(_ lhs: CloudReadingProgressPayload, _ rhs: CloudReadingProgressPayload) -> CloudReadingProgressPayload? {
        state(bookKey: lhs.bookKey, candidates: lhs.candidates + rhs.candidates)
    }

    /// The record for a merge state: stamped with its newest time and the winner's device, so
    /// two devices holding the same state hold byte-identical envelopes.
    public static func envelope(recordID: String, state: CloudReadingProgressPayload) throws -> CloudSyncEnvelope {
        let newest = state.candidates.map(\.updatedAt).max() ?? state.updatedAt ?? Date(timeIntervalSinceReferenceDate: 0)
        let device = winner(state.candidates)?.deviceID ?? ""
        return CloudSyncEnvelope(
            recordID: recordID, recordKind: .readingProgress, updatedAt: newest, deviceID: device,
            bookKey: state.bookKey, payload: try CloudSyncCoding.encode(state)
        )
    }

    /// A device's newer position replaces its older one.
    private static func supersedes(_ lhs: CloudReadingProgressCandidate, _ rhs: CloudReadingProgressCandidate) -> Bool {
        (lhs.updatedAt, lhs.fraction, lhs.byteOffset) > (rhs.updatedAt, rhs.fraction, rhs.byteOffset)
    }
}

public struct CloudBookmarkPayload: Codable, Sendable, Hashable {
    public var id: UUID
    public var bookKey: String
    public var byteOffset: UInt64
    public var previewText: String
    public var createdAt: Date

    public init(bookmark: Bookmark, bookKey: String) {
        id = bookmark.id
        self.bookKey = bookKey
        byteOffset = bookmark.byteOffset
        previewText = bookmark.previewText
        createdAt = bookmark.createdAt
    }

    public func bookmark(bookID: UUID) -> Bookmark {
        Bookmark(id: id, bookID: bookID, byteOffset: byteOffset, previewText: previewText, createdAt: createdAt)
    }
}

/// An annotation without its device-local book ID.
public struct CloudAnnotationPayload: Codable, Sendable, Hashable {
    public var id: UUID
    public var bookKey: String
    public var kind: BookAnnotation.Kind
    public var anchor: AnnotationAnchor
    public var selectedText: String
    public var noteText: String?
    public var color: HighlightColor
    public var createdAt: Date
    public var updatedAt: Date

    public init(annotation: BookAnnotation, bookKey: String) {
        id = annotation.id
        self.bookKey = bookKey
        kind = annotation.kind
        anchor = annotation.anchor
        selectedText = annotation.selectedText
        noteText = annotation.noteText
        color = annotation.color
        createdAt = annotation.createdAt
        updatedAt = annotation.updatedAt
    }

    public func annotation(bookID: UUID) -> BookAnnotation {
        BookAnnotation(
            id: id, bookID: bookID, kind: kind, anchor: anchor, selectedText: selectedText,
            noteText: noteText, color: color, createdAt: createdAt, updatedAt: updatedAt
        )
    }
}

/// A collection whose members are book keys rather than device-local IDs.
public struct CloudCollectionPayload: Codable, Sendable, Hashable {
    public var id: UUID
    public var name: String
    public var bookKeys: [String]
    public var createdAt: Date
    public var updatedAt: Date

    public init(collection: BookCollection, bookKeys: [String]) {
        id = collection.id
        name = collection.name
        self.bookKeys = bookKeys
        createdAt = collection.createdAt
        updatedAt = collection.updatedAt
    }
}

// MARK: Applying inbound records

/// References in an applied record that this library could not satisfy yet: collection members
/// whose book is not here, a book's folder or tags that do not exist here. Kept with the journal
/// entry so a local edit does not drop them and the record is applied again once they arrive.
public struct CloudSyncUnresolvedReferences: Codable, Sendable, Hashable {
    public var bookKeys: [String]
    public var folderID: UUID?
    public var tagIDs: [UUID]

    public init(bookKeys: [String] = [], folderID: UUID? = nil, tagIDs: [UUID] = []) {
        self.bookKeys = bookKeys
        self.folderID = folderID
        self.tagIDs = tagIDs
    }

    public var isEmpty: Bool { bookKeys.isEmpty && folderID == nil && tagIDs.isEmpty }

    /// Record names of the folder and tags referred to.
    public var entityRecordIDs: [String] {
        (folderID.map { [CloudSyncRecordKind.folder.recordName(key: CloudSyncEntityKey.make($0))] } ?? [])
            + tagIDs.map { CloudSyncRecordKind.tag.recordName(key: CloudSyncEntityKey.make($0)) }
    }
}

/// Record keys of folders, tags, collections, bookmarks and annotations.
public enum CloudSyncEntityKey {
    public static func make(_ id: UUID) -> String { id.uuidString.lowercased() }

    /// The entity ID in a record name made by `make`.
    public static func id(in recordID: String, kind: CloudSyncRecordKind) -> UUID? {
        let prefix = kind.rawValue + "."
        guard recordID.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(recordID.dropFirst(prefix.count)))
    }
}

/// A record to apply locally, valid only while the local record still has the digest the journal
/// resolved it against (`nil`: the record did not exist locally).
public struct CloudSyncApplyRequest: Sendable, Hashable {
    public var envelope: CloudSyncEnvelope
    public var expectedLocalDigest: String?

    public init(envelope: CloudSyncEnvelope, expectedLocalDigest: String?) {
        self.envelope = envelope
        self.expectedLocalDigest = expectedLocalDigest
    }
}

/// The result of applying `appliedEnvelope`: the local digest afterwards (nil when the record does
/// not exist locally) and what it still refers to that is missing here.
public struct CloudSyncApplyOutcome: Sendable, Hashable {
    public var appliedEnvelope: CloudSyncEnvelope
    public var localDigest: String?
    public var unresolved: CloudSyncUnresolvedReferences?

    public init(appliedEnvelope: CloudSyncEnvelope, localDigest: String?, unresolved: CloudSyncUnresolvedReferences? = nil) {
        self.appliedEnvelope = appliedEnvelope
        self.localDigest = localDigest
        self.unresolved = unresolved.flatMap { $0.isEmpty ? nil : $0 }
    }

    public var recordID: String { appliedEnvelope.recordID }
}

public enum CloudSyncApplyResult: Sendable, Hashable {
    case applied(CloudSyncApplyOutcome)
    /// The local record changed after the journal resolved the request; it is captured again.
    case stale(recordID: String)
    /// Cannot be applied yet (book file mid-replacement); stays pending.
    case deferred(recordID: String)
}

/// Where a library book's file is with respect to iCloud Drive.
public enum BookCloudAssetState: String, Codable, CaseIterable, Sendable, Hashable {
    case localOnly, inCloudNotDownloaded, downloading, downloaded, uploading

    public var koreanName: String {
        switch self {
        case .localOnly: return "이 기기에만 있음"
        case .inCloudNotDownloaded: return "iCloud에 있음 (내려받지 않음)"
        case .downloading: return "내려받는 중"
        case .downloaded: return "iCloud와 이 기기에 있음"
        case .uploading: return "iCloud에 올리는 중"
        }
    }
}
