import Foundation
import ReaderCore
import SwiftData

enum LibrarySchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(1, 0, 0) }
    static var models: [any PersistentModel.Type] { [BookRecord.self, BookmarkRecord.self] }

    @Model
    final class BookRecord {
        @Attribute(.unique) var bookID: UUID
        var title: String
        var formatRaw: String
        var relativePath: String
        var fileSizeBytes: Int64
        var preferredEncodingID: String?
        var addedAt: Date
        var lastOpenedAt: Date?
        var progressByteOffset: Int64 = 0
        var progressFraction: Double = 0
        var progressUpdatedAt: Date?
        @Relationship(deleteRule: .cascade, inverse: \BookmarkRecord.book)
        var bookmarks: [BookmarkRecord] = []

        init(_ book: Book) {
            bookID = book.id
            title = book.title
            formatRaw = book.format.rawValue
            relativePath = book.relativePath
            fileSizeBytes = Int64(clamping: book.fileSizeBytes)
            preferredEncodingID = book.preferredEncodingID
            addedAt = book.addedAt
            lastOpenedAt = book.lastOpenedAt
        }

        var format: BookFormat { BookFormat(rawValue: formatRaw) ?? .plainText }

        var snapshot: Book {
            Book(
                id: bookID, title: title, format: format,
                relativePath: relativePath, fileSizeBytes: UInt64(clamping: fileSizeBytes),
                preferredEncodingID: preferredEncodingID, addedAt: addedAt, lastOpenedAt: lastOpenedAt
            )
        }

        var progress: ReadingProgress? {
            guard let progressUpdatedAt else { return nil }
            return ReadingProgress(
                bookID: bookID, byteOffset: UInt64(clamping: progressByteOffset),
                fraction: progressFraction, updatedAt: progressUpdatedAt
            ).validated(format: format, fileSize: UInt64(clamping: fileSizeBytes))
        }
    }

    @Model
    final class BookmarkRecord {
        var bookmarkID: UUID
        var byteOffset: Int64
        var previewText: String
        var createdAt: Date
        var book: BookRecord?

        init(_ bookmark: Bookmark) {
            bookmarkID = bookmark.id
            byteOffset = Int64(clamping: bookmark.byteOffset)
            previewText = bookmark.previewText
            createdAt = bookmark.createdAt
        }

        func snapshot(bookID: UUID) -> Bookmark {
            Bookmark(
                id: bookmarkID, bookID: bookID, byteOffset: UInt64(clamping: byteOffset),
                previewText: previewText, createdAt: createdAt
            )
        }
    }
}

/// V1 plus library organization. Every V1 attribute keeps its name, type and default; everything new is
/// optional or defaulted and the new entities start empty, so V1 stores migrate lightweight.
enum LibrarySchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(2, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [BookRecord.self, BookmarkRecord.self, FolderRecord.self, TagRecord.self, AnnotationRecord.self]
    }

    @Model
    final class BookRecord {
        @Attribute(.unique) var bookID: UUID
        var title: String
        var formatRaw: String
        var relativePath: String
        var fileSizeBytes: Int64
        var preferredEncodingID: String?
        var addedAt: Date
        var lastOpenedAt: Date?
        var progressByteOffset: Int64 = 0
        var progressFraction: Double = 0
        var progressUpdatedAt: Date?
        @Relationship(deleteRule: .cascade, inverse: \BookmarkRecord.book)
        var bookmarks: [BookmarkRecord] = []
        var contentSHA256: String?
        var folderID: UUID?
        /// JSON-encoded `[UUID]`; nil reads as no tags.
        var tagIDsData: Data?
        var seriesTitle: String?
        var seriesIndex: Double?
        var author: String?
        var isSecretVault: Bool = false
        /// `BookStorageMode` raw value.
        var storageModeRaw: String = "copied"
        var customVoiceID: String?
        @Relationship(deleteRule: .cascade, inverse: \AnnotationRecord.book)
        var annotations: [AnnotationRecord] = []
        /// The last TXT file replacement (UTF-8 conversion or restore) recorded for this book: saved
        /// with the new encoding, size and remapped positions, so a journal replay knows whether
        /// that save happened. Optional, so stores without it migrate lightweight.
        var lastTextReplacementID: UUID?

        init(_ book: Book) {
            bookID = book.id
            title = book.title
            formatRaw = book.format.rawValue
            relativePath = book.relativePath
            fileSizeBytes = Int64(clamping: book.fileSizeBytes)
            preferredEncodingID = book.preferredEncodingID
            addedAt = book.addedAt
            lastOpenedAt = book.lastOpenedAt
            contentSHA256 = book.contentSHA256
            folderID = book.folderID
            tagIDsData = Self.encodedTagIDs(book.tagIDs)
            seriesTitle = book.seriesTitle
            seriesIndex = book.seriesIndex
            author = book.author
            isSecretVault = book.isSecretVault
            storageModeRaw = book.storageMode.rawValue
            customVoiceID = book.customVoiceID
        }

        var format: BookFormat { BookFormat(rawValue: formatRaw) ?? .plainText }

        var storageMode: BookStorageMode { BookStorageMode(rawValue: storageModeRaw) ?? .copied }

        var tagIDs: [UUID] {
            get { tagIDsData.flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? [] }
            set { tagIDsData = Self.encodedTagIDs(newValue) }
        }

        private static func encodedTagIDs(_ ids: [UUID]) -> Data? {
            ids.isEmpty ? nil : try? JSONEncoder().encode(ids)
        }

        var snapshot: Book {
            Book(
                id: bookID, title: title, format: format,
                relativePath: relativePath, fileSizeBytes: UInt64(clamping: fileSizeBytes),
                preferredEncodingID: preferredEncodingID, addedAt: addedAt, lastOpenedAt: lastOpenedAt,
                contentSHA256: contentSHA256, folderID: folderID, tagIDs: tagIDs,
                seriesTitle: seriesTitle, seriesIndex: seriesIndex, author: author,
                isSecretVault: isSecretVault, storageMode: storageMode, customVoiceID: customVoiceID
            )
        }

        var progress: ReadingProgress? {
            guard let progressUpdatedAt else { return nil }
            return ReadingProgress(
                bookID: bookID, byteOffset: UInt64(clamping: progressByteOffset),
                fraction: progressFraction, updatedAt: progressUpdatedAt
            ).validated(format: format, fileSize: UInt64(clamping: fileSizeBytes))
        }
    }

    @Model
    final class BookmarkRecord {
        var bookmarkID: UUID
        var byteOffset: Int64
        var previewText: String
        var createdAt: Date
        var book: BookRecord?

        init(_ bookmark: Bookmark) {
            bookmarkID = bookmark.id
            byteOffset = Int64(clamping: bookmark.byteOffset)
            previewText = bookmark.previewText
            createdAt = bookmark.createdAt
        }

        func snapshot(bookID: UUID) -> Bookmark {
            Bookmark(
                id: bookmarkID, bookID: bookID, byteOffset: UInt64(clamping: byteOffset),
                previewText: previewText, createdAt: createdAt
            )
        }
    }

    @Model
    final class FolderRecord {
        @Attribute(.unique) var folderID: UUID
        var name: String
        var parentID: UUID?
        var sortOrder: Int = 0
        var createdAt: Date
        var updatedAt: Date

        init(_ folder: BookFolder) {
            folderID = folder.id
            name = folder.name
            parentID = folder.parentID
            sortOrder = folder.sortOrder
            createdAt = folder.createdAt
            updatedAt = folder.updatedAt
        }

        func update(from folder: BookFolder) {
            name = folder.name
            parentID = folder.parentID
            sortOrder = folder.sortOrder
            updatedAt = folder.updatedAt
        }

        var snapshot: BookFolder {
            BookFolder(
                id: folderID, name: name, parentID: parentID, sortOrder: sortOrder,
                createdAt: createdAt, updatedAt: updatedAt
            )
        }
    }

    @Model
    final class TagRecord {
        @Attribute(.unique) var tagID: UUID
        var name: String
        var colorHex: String?
        var createdAt: Date

        init(_ tag: BookTag) {
            tagID = tag.id
            name = tag.name
            colorHex = tag.colorHex
            createdAt = tag.createdAt
        }

        var snapshot: BookTag { BookTag(id: tagID, name: name, colorHex: colorHex, createdAt: createdAt) }
    }

    @Model
    final class AnnotationRecord {
        @Attribute(.unique) var annotationID: UUID
        /// `BookAnnotation.Kind` raw value.
        var kindRaw: String
        /// JSON-encoded `AnnotationAnchor`.
        var anchorData: Data
        var selectedText: String
        var noteText: String?
        /// `HighlightColor` raw value.
        var colorRaw: String
        var createdAt: Date
        var updatedAt: Date
        var book: BookRecord?

        init(_ annotation: BookAnnotation) {
            annotationID = annotation.id
            kindRaw = annotation.kind.rawValue
            anchorData = Self.encodedAnchor(annotation.anchor)
            selectedText = annotation.selectedText
            noteText = annotation.noteText
            colorRaw = annotation.color.rawValue
            createdAt = annotation.createdAt
            updatedAt = annotation.updatedAt
        }

        func update(from annotation: BookAnnotation) {
            kindRaw = annotation.kind.rawValue
            anchorData = Self.encodedAnchor(annotation.anchor)
            selectedText = annotation.selectedText
            noteText = annotation.noteText
            colorRaw = annotation.color.rawValue
            updatedAt = annotation.updatedAt
        }

        // An anchor holds only integers and strings, so encoding cannot fail; empty data would read back as unreadable.
        private static func encodedAnchor(_ anchor: AnnotationAnchor) -> Data {
            (try? JSONEncoder().encode(anchor)) ?? Data()
        }

        /// Nil when the stored anchor or kind is unreadable (written by a newer app version).
        func snapshot(bookID: UUID) -> BookAnnotation? {
            guard let kind = BookAnnotation.Kind(rawValue: kindRaw),
                  let anchor = try? JSONDecoder().decode(AnnotationAnchor.self, from: anchorData) else { return nil }
            return BookAnnotation(
                id: annotationID, bookID: bookID, kind: kind, anchor: anchor, selectedText: selectedText,
                noteText: noteText, color: HighlightColor(rawValue: colorRaw) ?? .yellow,
                createdAt: createdAt, updatedAt: updatedAt
            )
        }
    }
}

enum LibrarySchemaV3: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [BookRecord.self, BookmarkRecord.self, FolderRecord.self, TagRecord.self,
         AnnotationRecord.self, CollectionRecord.self, PendingPreferencesRecord.self]
    }

    @Model
    final class BookRecord {
        @Attribute(.unique) var bookID: UUID
        var title: String
        var formatRaw: String
        var relativePath: String
        var fileSizeBytes: Int64
        var preferredEncodingID: String?
        var addedAt: Date
        var lastOpenedAt: Date?
        var progressByteOffset: Int64 = 0
        var progressFraction: Double = 0
        var progressUpdatedAt: Date?
        @Relationship(deleteRule: .cascade, inverse: \BookmarkRecord.book)
        var bookmarks: [BookmarkRecord] = []
        var contentSHA256: String?
        var folderID: UUID?
        var tagIDsData: Data?
        var seriesTitle: String?
        var seriesIndex: Double?
        var author: String?
        var isSecretVault: Bool = false
        var storageModeRaw: String = "copied"
        var customVoiceID: String?
        @Relationship(deleteRule: .cascade, inverse: \AnnotationRecord.book)
        var annotations: [AnnotationRecord] = []
        var lastTextReplacementID: UUID?
        var linkedBookmarkData: Data?

        init(_ book: Book) {
            bookID = book.id
            title = book.title
            formatRaw = book.format.rawValue
            relativePath = book.relativePath
            fileSizeBytes = Int64(clamping: book.fileSizeBytes)
            preferredEncodingID = book.preferredEncodingID
            addedAt = book.addedAt
            lastOpenedAt = book.lastOpenedAt
            contentSHA256 = book.contentSHA256
            folderID = book.folderID
            tagIDsData = Self.encodedTagIDs(book.tagIDs)
            seriesTitle = book.seriesTitle
            seriesIndex = book.seriesIndex
            author = book.author
            isSecretVault = book.isSecretVault
            storageModeRaw = book.storageMode.rawValue
            customVoiceID = book.customVoiceID
        }

        var format: BookFormat { BookFormat(rawValue: formatRaw) ?? .plainText }
        var storageMode: BookStorageMode { BookStorageMode(rawValue: storageModeRaw) ?? .copied }

        var tagIDs: [UUID] {
            get { tagIDsData.flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? [] }
            set { tagIDsData = Self.encodedTagIDs(newValue) }
        }

        private static func encodedTagIDs(_ ids: [UUID]) -> Data? {
            ids.isEmpty ? nil : try? JSONEncoder().encode(ids)
        }

        var snapshot: Book {
            Book(
                id: bookID, title: title, format: format,
                relativePath: relativePath, fileSizeBytes: UInt64(clamping: fileSizeBytes),
                preferredEncodingID: preferredEncodingID, addedAt: addedAt, lastOpenedAt: lastOpenedAt,
                contentSHA256: contentSHA256, folderID: folderID, tagIDs: tagIDs,
                seriesTitle: seriesTitle, seriesIndex: seriesIndex, author: author,
                isSecretVault: isSecretVault, storageMode: storageMode, customVoiceID: customVoiceID
            )
        }

        var progress: ReadingProgress? {
            guard let progressUpdatedAt else { return nil }
            return ReadingProgress(
                bookID: bookID, byteOffset: UInt64(clamping: progressByteOffset),
                fraction: progressFraction, updatedAt: progressUpdatedAt
            ).validated(format: format, fileSize: UInt64(clamping: fileSizeBytes))
        }
    }

    @Model
    final class BookmarkRecord {
        var bookmarkID: UUID
        var byteOffset: Int64
        var previewText: String
        var createdAt: Date
        var book: BookRecord?

        init(_ bookmark: Bookmark) {
            bookmarkID = bookmark.id
            byteOffset = Int64(clamping: bookmark.byteOffset)
            previewText = bookmark.previewText
            createdAt = bookmark.createdAt
        }

        func snapshot(bookID: UUID) -> Bookmark {
            Bookmark(
                id: bookmarkID, bookID: bookID, byteOffset: UInt64(clamping: byteOffset),
                previewText: previewText, createdAt: createdAt
            )
        }
    }

    @Model
    final class FolderRecord {
        @Attribute(.unique) var folderID: UUID
        var name: String
        var parentID: UUID?
        var sortOrder: Int = 0
        var createdAt: Date
        var updatedAt: Date

        init(_ folder: BookFolder) {
            folderID = folder.id
            name = folder.name
            parentID = folder.parentID
            sortOrder = folder.sortOrder
            createdAt = folder.createdAt
            updatedAt = folder.updatedAt
        }

        func update(from folder: BookFolder) {
            name = folder.name
            parentID = folder.parentID
            sortOrder = folder.sortOrder
            updatedAt = folder.updatedAt
        }

        var snapshot: BookFolder {
            BookFolder(
                id: folderID, name: name, parentID: parentID, sortOrder: sortOrder,
                createdAt: createdAt, updatedAt: updatedAt
            )
        }
    }

    @Model
    final class TagRecord {
        @Attribute(.unique) var tagID: UUID
        var name: String
        var colorHex: String?
        var createdAt: Date

        init(_ tag: BookTag) {
            tagID = tag.id
            name = tag.name
            colorHex = tag.colorHex
            createdAt = tag.createdAt
        }

        var snapshot: BookTag { BookTag(id: tagID, name: name, colorHex: colorHex, createdAt: createdAt) }
    }

    @Model
    final class AnnotationRecord {
        @Attribute(.unique) var annotationID: UUID
        var kindRaw: String
        var anchorData: Data
        var selectedText: String
        var noteText: String?
        var colorRaw: String
        var createdAt: Date
        var updatedAt: Date
        var book: BookRecord?

        init(_ annotation: BookAnnotation) {
            annotationID = annotation.id
            kindRaw = annotation.kind.rawValue
            anchorData = Self.encodedAnchor(annotation.anchor)
            selectedText = annotation.selectedText
            noteText = annotation.noteText
            colorRaw = annotation.color.rawValue
            createdAt = annotation.createdAt
            updatedAt = annotation.updatedAt
        }

        func update(from annotation: BookAnnotation) {
            kindRaw = annotation.kind.rawValue
            anchorData = Self.encodedAnchor(annotation.anchor)
            selectedText = annotation.selectedText
            noteText = annotation.noteText
            colorRaw = annotation.color.rawValue
            updatedAt = annotation.updatedAt
        }

        private static func encodedAnchor(_ anchor: AnnotationAnchor) -> Data {
            (try? JSONEncoder().encode(anchor)) ?? Data()
        }

        func snapshot(bookID: UUID) -> BookAnnotation? {
            guard let kind = BookAnnotation.Kind(rawValue: kindRaw),
                  let anchor = try? JSONDecoder().decode(AnnotationAnchor.self, from: anchorData) else { return nil }
            return BookAnnotation(
                id: annotationID, bookID: bookID, kind: kind, anchor: anchor, selectedText: selectedText,
                noteText: noteText, color: HighlightColor(rawValue: colorRaw) ?? .yellow,
                createdAt: createdAt, updatedAt: updatedAt
            )
        }
    }

    @Model
    final class CollectionRecord {
        @Attribute(.unique) var collectionID: UUID
        var name: String
        /// JSON `[UUID]`; nil represents an empty collection.
        var bookIDsData: Data?
        var sortOrder: Int = 0
        var createdAt: Date
        var updatedAt: Date

        init(_ collection: BookCollection) {
            collectionID = collection.id
            name = collection.name
            bookIDsData = Self.encodedIDs(collection.bookIDs)
            createdAt = collection.createdAt
            updatedAt = collection.updatedAt
        }

        func update(from collection: BookCollection) {
            name = collection.name
            bookIDsData = Self.encodedIDs(collection.bookIDs)
            updatedAt = collection.updatedAt
        }

        var snapshot: BookCollection {
            BookCollection(
                id: collectionID, name: name,
                bookIDs: bookIDsData.flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? [],
                createdAt: createdAt, updatedAt: updatedAt
            )
        }

        private static func encodedIDs(_ ids: [UUID]) -> Data? {
            ids.isEmpty ? nil : try? JSONEncoder().encode(ids)
        }
    }

    /// Commit marker for `BackupPreferencesJournal`: saved in the same transaction as a restore's
    /// catalog changes, so a journal without its row belongs to a rolled-back restore.
    @Model
    final class PendingPreferencesRecord {
        @Attribute(.unique) var journalID: UUID
        var createdAt: Date

        init(journalID: UUID, createdAt: Date = Date()) {
            self.journalID = journalID
            self.createdAt = createdAt
        }
    }
}

enum LibrarySchemaV4: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(4, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [BookRecord.self, BookmarkRecord.self, LibrarySchemaV3.FolderRecord.self,
         LibrarySchemaV3.TagRecord.self, AnnotationRecord.self, LibrarySchemaV3.CollectionRecord.self,
         LibrarySchemaV3.PendingPreferencesRecord.self]
    }

    // Book and bookmark must be versioned with annotation to keep both inverse relationships
    // within the same schema. V3 is left intact for stores already written with it.
    @Model
    final class BookRecord {
        @Attribute(.unique) var bookID: UUID
        var title: String
        var formatRaw: String
        var relativePath: String
        var fileSizeBytes: Int64
        var preferredEncodingID: String?
        var addedAt: Date
        var lastOpenedAt: Date?
        var progressByteOffset: Int64 = 0
        var progressFraction: Double = 0
        var progressUpdatedAt: Date?
        @Relationship(deleteRule: .cascade, inverse: \BookmarkRecord.book)
        var bookmarks: [BookmarkRecord] = []
        var contentSHA256: String?
        var folderID: UUID?
        var tagIDsData: Data?
        var seriesTitle: String?
        var seriesIndex: Double?
        var author: String?
        var isSecretVault: Bool = false
        var storageModeRaw: String = "copied"
        var customVoiceID: String?
        @Relationship(deleteRule: .cascade, inverse: \AnnotationRecord.book)
        var annotations: [AnnotationRecord] = []
        var lastTextReplacementID: UUID?
        var linkedBookmarkData: Data?

        init(_ book: Book) {
            bookID = book.id
            title = book.title
            formatRaw = book.format.rawValue
            relativePath = book.relativePath
            fileSizeBytes = Int64(clamping: book.fileSizeBytes)
            preferredEncodingID = book.preferredEncodingID
            addedAt = book.addedAt
            lastOpenedAt = book.lastOpenedAt
            contentSHA256 = book.contentSHA256
            folderID = book.folderID
            tagIDsData = Self.encodedTagIDs(book.tagIDs)
            seriesTitle = book.seriesTitle
            seriesIndex = book.seriesIndex
            author = book.author
            isSecretVault = book.isSecretVault
            storageModeRaw = book.storageMode.rawValue
            customVoiceID = book.customVoiceID
        }

        var format: BookFormat { BookFormat(rawValue: formatRaw) ?? .plainText }
        var storageMode: BookStorageMode { BookStorageMode(rawValue: storageModeRaw) ?? .copied }

        var tagIDs: [UUID] {
            get { tagIDsData.flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? [] }
            set { tagIDsData = Self.encodedTagIDs(newValue) }
        }

        private static func encodedTagIDs(_ ids: [UUID]) -> Data? {
            ids.isEmpty ? nil : try? JSONEncoder().encode(ids)
        }

        var snapshot: Book {
            Book(
                id: bookID, title: title, format: format,
                relativePath: relativePath, fileSizeBytes: UInt64(clamping: fileSizeBytes),
                preferredEncodingID: preferredEncodingID, addedAt: addedAt, lastOpenedAt: lastOpenedAt,
                contentSHA256: contentSHA256, folderID: folderID, tagIDs: tagIDs,
                seriesTitle: seriesTitle, seriesIndex: seriesIndex, author: author,
                isSecretVault: isSecretVault, storageMode: storageMode, customVoiceID: customVoiceID
            )
        }

        var progress: ReadingProgress? {
            guard let progressUpdatedAt else { return nil }
            return ReadingProgress(
                bookID: bookID, byteOffset: UInt64(clamping: progressByteOffset),
                fraction: progressFraction, updatedAt: progressUpdatedAt
            ).validated(format: format, fileSize: UInt64(clamping: fileSizeBytes))
        }
    }

    @Model
    final class BookmarkRecord {
        var bookmarkID: UUID
        var byteOffset: Int64
        var previewText: String
        var createdAt: Date
        var book: BookRecord?

        init(_ bookmark: Bookmark) {
            bookmarkID = bookmark.id
            byteOffset = Int64(clamping: bookmark.byteOffset)
            previewText = bookmark.previewText
            createdAt = bookmark.createdAt
        }

        func snapshot(bookID: UUID) -> Bookmark {
            Bookmark(
                id: bookmarkID, bookID: bookID, byteOffset: UInt64(clamping: byteOffset),
                previewText: previewText, createdAt: createdAt
            )
        }
    }

    @Model
    final class AnnotationRecord {
        @Attribute(.unique) var annotationID: UUID
        var kindRaw: String
        var anchorData: Data
        var selectedText: String
        var noteText: String?
        var colorRaw: String
        var createdAt: Date
        var updatedAt: Date
        var book: BookRecord?
        /// Local-only provenance for a backup annotation restored under a fresh UUID.
        var restoreSourceAnnotationID: UUID?

        init(_ annotation: BookAnnotation) {
            annotationID = annotation.id
            kindRaw = annotation.kind.rawValue
            anchorData = Self.encodedAnchor(annotation.anchor)
            selectedText = annotation.selectedText
            noteText = annotation.noteText
            colorRaw = annotation.color.rawValue
            createdAt = annotation.createdAt
            updatedAt = annotation.updatedAt
        }

        func update(from annotation: BookAnnotation) {
            kindRaw = annotation.kind.rawValue
            anchorData = Self.encodedAnchor(annotation.anchor)
            selectedText = annotation.selectedText
            noteText = annotation.noteText
            colorRaw = annotation.color.rawValue
            updatedAt = annotation.updatedAt
        }

        private static func encodedAnchor(_ anchor: AnnotationAnchor) -> Data {
            (try? JSONEncoder().encode(anchor)) ?? Data()
        }

        func snapshot(bookID: UUID) -> BookAnnotation? {
            guard let kind = BookAnnotation.Kind(rawValue: kindRaw),
                  let anchor = try? JSONDecoder().decode(AnnotationAnchor.self, from: anchorData) else { return nil }
            return BookAnnotation(
                id: annotationID, bookID: bookID, kind: kind, anchor: anchor, selectedText: selectedText,
                noteText: noteText, color: HighlightColor(rawValue: colorRaw) ?? .yellow,
                createdAt: createdAt, updatedAt: updatedAt
            )
        }
    }
}

enum LibrarySchemaV5: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(5, 0, 0) }
    static var models: [any PersistentModel.Type] {
        LibrarySchemaV4.models + [ViewerSettingsOverrideRecord.self]
    }

    /// One scope's `ViewerSettingsOverride`, keyed by `ViewerSettingsScope.storageKey`. Kept apart
    /// from `BookRecord` so a series or folder layer can use the same record.
    @Model
    final class ViewerSettingsOverrideRecord {
        @Attribute(.unique) var scopeKey: String
        var settingsData: Data
        var updatedAt: Date
        /// JSON `[UUID]` of the books last seen using a series or folder layer, so a series rename
        /// can carry the layer to the new title (`ViewerSettingsLayerLifecycle`).
        var memberBookIDsData: Data?

        init(scopeKey: String, settingsData: Data, updatedAt: Date = Date()) {
            self.scopeKey = scopeKey
            self.settingsData = settingsData
            self.updatedAt = updatedAt
        }

        var memberBookIDs: Set<UUID> {
            get { Set(memberBookIDsData.flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? []) }
            set { memberBookIDsData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue.sorted { $0.uuidString < $1.uuidString }) }
        }
    }
}

typealias BookRecord = LibrarySchemaV4.BookRecord
typealias BookmarkRecord = LibrarySchemaV4.BookmarkRecord
typealias FolderRecord = LibrarySchemaV3.FolderRecord
typealias TagRecord = LibrarySchemaV3.TagRecord
typealias AnnotationRecord = LibrarySchemaV4.AnnotationRecord
typealias CollectionRecord = LibrarySchemaV3.CollectionRecord
typealias PendingPreferencesRecord = LibrarySchemaV3.PendingPreferencesRecord
typealias ViewerSettingsOverrideRecord = LibrarySchemaV5.ViewerSettingsOverrideRecord
/// The schema the library store opens with.
typealias LibraryCurrentSchema = LibrarySchemaV5

enum LibraryMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [LibrarySchemaV1.self, LibrarySchemaV2.self, LibrarySchemaV3.self, LibrarySchemaV4.self, LibrarySchemaV5.self]
    }
    static var stages: [MigrationStage] {
        [
            MigrationStage.lightweight(fromVersion: LibrarySchemaV1.self, toVersion: LibrarySchemaV2.self),
            MigrationStage.lightweight(fromVersion: LibrarySchemaV2.self, toVersion: LibrarySchemaV3.self),
            MigrationStage.lightweight(fromVersion: LibrarySchemaV3.self, toVersion: LibrarySchemaV4.self),
            // Adds only the override entity; every existing record is carried over as is.
            MigrationStage.lightweight(fromVersion: LibrarySchemaV4.self, toVersion: LibrarySchemaV5.self)
        ]
    }
}

enum LibraryStorageStatus: Equatable {
    case opening, persistent, unavailable

    var label: String {
        switch self {
        case .opening: return String(localized: "서재 저장소를 여는 중")
        case .persistent: return String(localized: "기기에 저장")
        case .unavailable: return String(localized: "저장소를 열 수 없어 서재 기능이 중지됨")
        }
    }
}
