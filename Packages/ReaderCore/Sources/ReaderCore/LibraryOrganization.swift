import Foundation

public enum BookStorageMode: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case copied, linked

    public var id: String { rawValue }
}

public struct BookFolder: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var parentID: UUID?
    public var sortOrder: Int
    public let createdAt: Date
    public var updatedAt: Date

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

public struct BookCollection: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var bookIDs: [UUID]
    public let createdAt: Date
    public var updatedAt: Date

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

public struct SeriesInfo: Codable, Sendable, Hashable {
    public var seriesTitle: String
    public var volumeNumber: Double
    public var volumeLabel: String
    public var volumeRangeEnd: Double?

    public init(seriesTitle: String, volumeNumber: Double, volumeLabel: String, volumeRangeEnd: Double? = nil) {
        self.seriesTitle = seriesTitle
        self.volumeNumber = volumeNumber
        self.volumeLabel = volumeLabel
        self.volumeRangeEnd = volumeRangeEnd
    }
}
