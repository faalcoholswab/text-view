import Foundation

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

    public var isBookScoped: Bool {
        switch self {
        case .readingProgress, .bookmark, .annotation: return true
        case .bookMeta, .folder, .tag, .collection, .readingStats, .viewerSettings: return false
        }
    }

    // Apply dependencies first so book metadata and collections can resolve references.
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

    // CloudKit record names are limited to 255 characters.
    public func recordName(key: String) -> String { "\(rawValue).\(key)" }
}

public enum CloudSyncBookKey {
    public static func make(contentSHA256: String?, bookID: UUID) -> String {
        if let digest = normalizedContentSHA256(contentSHA256) { return "sha-\(digest)" }
        return "id-\(bookID.uuidString.lowercased())"
    }

    static func normalizedContentSHA256(_ value: String?) -> String? {
        guard let value, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return value.lowercased()
    }

    public static func contentSHA256(of key: String) -> String? {
        key.hasPrefix("sha-") ? String(key.dropFirst(4)) : nil
    }

    // Relative to Documents/LibraryAssets in the iCloud Drive container.
    public static func assetFileName(contentSHA256: String, fileExtension: String) -> String? {
        guard let digest = normalizedContentSHA256(contentSHA256) else { return nil }
        // A prepended letter can carry ASCII punctuation such as `/` inside one Character.
        let suffix = fileExtension.lowercased().filter { character in
            (character.isLetter || character.isNumber) && character.unicodeScalars.allSatisfy {
                !$0.isASCII || $0.properties.isAlphabetic || $0.properties.numericType != nil
            }
        }
        return suffix.isEmpty ? digest : "\(digest).\(suffix)"
    }
}

public struct CloudSyncEnvelope: Codable, Sendable, Hashable {
    public static let currentVersion = 2

    public var version: Int
    public var recordID: String
    public var recordKind: CloudSyncRecordKind
    public var updatedAt: Date
    public var deviceID: String
    public var isDeleted: Bool
    public var bookKey: String?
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

public enum CloudSyncCoding {
    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        try JSONDecoder().decodeUTF8(type, from: data)
    }
}

// Persisted FNV-1a digest; Swift's Hasher varies by process.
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

public struct CloudSyncLocalRecord: Sendable, Hashable {
    public var recordID: String
    public var kind: CloudSyncRecordKind
    public var bookKey: String?
    public var payload: Data
    public var modifiedAt: Date?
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

    public var assetFileName: String? {
        contentSHA256.flatMap { CloudSyncBookKey.assetFileName(contentSHA256: $0, fileExtension: fileExtension) }
    }
}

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

public struct CloudReadingProgressPayload: Codable, Sendable, Hashable {
    public var bookKey: String
    public var byteOffset: UInt64
    public var fraction: Double
    public var updatedAt: Date?
    public var candidates: [CloudReadingProgressCandidate]
    public var deletedThrough: Date?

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

    func candidates(recordedIn envelope: CloudSyncEnvelope) -> [CloudReadingProgressCandidate] {
        guard candidates.isEmpty else { return candidates }
        return [CloudReadingProgressCandidate(
            deviceID: envelope.deviceID, updatedAt: envelope.updatedAt, byteOffset: byteOffset, fraction: fraction
        )]
    }
}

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

    public static func state(
        bookKey: String, candidates: [CloudReadingProgressCandidate], deletedThrough: Date? = nil
    ) -> CloudReadingProgressPayload? {
        let kept = normalized(candidates.filter { candidate in deletedThrough.map { candidate.updatedAt > $0 } ?? true })
        guard let best = winner(kept) else { return nil }
        var state = CloudReadingProgressPayload(
            bookKey: bookKey, byteOffset: best.byteOffset, fraction: best.fraction, updatedAt: best.updatedAt,
            candidates: kept
        )
        state.deletedThrough = deletedThrough
        return state
    }

    public static func join(_ lhs: CloudReadingProgressPayload, _ rhs: CloudReadingProgressPayload) -> CloudReadingProgressPayload? {
        state(
            bookKey: lhs.bookKey, candidates: lhs.candidates + rhs.candidates,
            deletedThrough: [lhs.deletedThrough, rhs.deletedThrough].compactMap { $0 }.max()
        )
    }

    public static func envelope(recordID: String, state: CloudReadingProgressPayload) throws -> CloudSyncEnvelope {
        let newest = state.candidates.map(\.updatedAt).max() ?? state.updatedAt ?? Date(timeIntervalSinceReferenceDate: 0)
        let device = winner(state.candidates)?.deviceID ?? ""
        return CloudSyncEnvelope(
            recordID: recordID, recordKind: .readingProgress, updatedAt: newest, deviceID: device,
            bookKey: state.bookKey, payload: try CloudSyncCoding.encode(state)
        )
    }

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

    public var entityRecordIDs: [String] {
        (folderID.map { [CloudSyncRecordKind.folder.recordName(key: CloudSyncEntityKey.make($0))] } ?? [])
            + tagIDs.map { CloudSyncRecordKind.tag.recordName(key: CloudSyncEntityKey.make($0)) }
    }
}

public enum CloudSyncEntityKey {
    public static func make(_ id: UUID) -> String { id.uuidString.lowercased() }

    public static func id(in recordID: String, kind: CloudSyncRecordKind) -> UUID? {
        let prefix = kind.rawValue + "."
        guard recordID.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(recordID.dropFirst(prefix.count)))
    }
}

// Apply only while the local digest equals `expectedLocalDigest`; nil expects no local record.
public struct CloudSyncApplyRequest: Sendable, Hashable {
    public var envelope: CloudSyncEnvelope
    public var expectedLocalDigest: String?

    public init(envelope: CloudSyncEnvelope, expectedLocalDigest: String?) {
        self.envelope = envelope
        self.expectedLocalDigest = expectedLocalDigest
    }
}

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
    case stale(recordID: String)
    case deferred(recordID: String)
}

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
