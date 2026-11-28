import Foundation

/// Where a book's file lives: a copy inside the app library, or a reference to a file the user keeps elsewhere.
public enum BookStorageMode: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case copied, linked

    public var id: String { rawValue }
}

/// A library folder; `parentID` nil places it at the top level.
public struct BookFolder: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var parentID: UUID?
    /// Order among siblings, ascending.
    public var sortOrder: Int
    public let createdAt: Date
    public var updatedAt: Date

    /// `updatedAt` defaults to `createdAt`.
    public init(
        id: UUID = UUID(), name: String, parentID: UUID? = nil, sortOrder: Int = 0,
        createdAt: Date = Date(), updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

public struct BookTag: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    /// Uppercase `#RRGGBB`, or nil for the default tag color; invalid input reads as nil.
    public var colorHex: String? {
        didSet { colorHex = colorHex.flatMap(CustomThemeColors.normalizedHex) }
    }
    public let createdAt: Date

    public init(id: UUID = UUID(), name: String, colorHex: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.colorHex = colorHex.flatMap(CustomThemeColors.normalizedHex)
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey { case id, name, colorHex, createdAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            name: try values.decode(String.self, forKey: .name),
            colorHex: try values.decodeIfPresent(String.self, forKey: .colorHex),
            createdAt: try values.decode(Date.self, forKey: .createdAt)
        )
    }
}

/// A user-ordered list of books; a book can belong to any number of collections.
public struct BookCollection: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var bookIDs: [UUID]
    public let createdAt: Date
    public var updatedAt: Date

    /// `updatedAt` defaults to `createdAt`.
    public init(
        id: UUID = UUID(), name: String, bookIDs: [UUID] = [], createdAt: Date = Date(), updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.bookIDs = bookIDs
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

/// A book's place in a series, as read from its filename by `FilenameSeriesParser`.
public struct SeriesInfo: Codable, Sendable, Hashable {
    public var seriesTitle: String
    /// The volume or episode number; for a range (an omnibus such as `1-5권`) its first number.
    public var volumeNumber: Double
    /// The marker as written in the filename, e.g. `03권`, `Vol.02`, `第3巻`, `1-5권`.
    public var volumeLabel: String
    /// Last number of a range such as `1-5권`; nil for a single volume.
    public var volumeRangeEnd: Double?

    public init(seriesTitle: String, volumeNumber: Double, volumeLabel: String, volumeRangeEnd: Double? = nil) {
        self.seriesTitle = seriesTitle
        self.volumeNumber = volumeNumber
        self.volumeLabel = volumeLabel
        self.volumeRangeEnd = volumeRangeEnd
    }
}
