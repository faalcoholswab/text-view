import Foundation

/// A saved pair of reader colors, independent of typography and the active theme.
public struct CustomThemePreset: Codable, Sendable, Hashable, Identifiable {
    public static let maxNameLength = 30
    public static let maxPresets = 12

    public let id: UUID
    public private(set) var name: String
    public private(set) var colors: CustomThemeColors
    public let createdAt: Date
    public private(set) var updatedAt: Date

    /// `updatedAt` defaults to `createdAt`.
    public init(
        id: UUID = UUID(), name: String, colors: CustomThemeColors,
        createdAt: Date = Date(), updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = Self.normalizedName(name)
        self.colors = colors
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// Strip control/format characters, trim, cap to 30 characters, and use `"내 설정"` if empty.
    public static func normalizedName(_ name: String) -> String {
        ReadingPreset.normalizedName(name, limit: maxNameLength)
    }

    public enum EditError: Error, Equatable, Sendable {
        case duplicateID(UUID)
        case limitReached
        case notFound(UUID)
    }

    /// Returns a new list with the preset appended, or fails if its ID already exists or the list is full.
    public static func adding(_ preset: Self, to presets: [Self]) throws -> [Self] {
        guard !presets.contains(where: { $0.id == preset.id }) else { throw EditError.duplicateID(preset.id) }
        let result = normalized(presets)
        guard result.count < maxPresets else { throw EditError.limitReached }
        return result + [preset]
    }

    /// Renames the matching preset in place in the returned list, stamping the supplied edit date.
    public static func renaming(_ id: UUID, to name: String, in presets: [Self], at date: Date = Date()) throws -> [Self] {
        try editing(id, in: presets) {
            $0.name = normalizedName(name)
            $0.updatedAt = date
        }
    }

    /// Replaces the colors and edit date, leaving the preset's name and position unchanged.
    public static func updatingColors(
        _ id: UUID, to colors: CustomThemeColors, in presets: [Self], at date: Date = Date()
    ) throws -> [Self] {
        try editing(id, in: presets) {
            $0.colors = colors
            $0.updatedAt = date
        }
    }

    /// Removes the matching preset from the returned list; a missing ID is an error.
    public static func deleting(_ id: UUID, from presets: [Self]) throws -> [Self] {
        var result = normalized(presets)
        guard let index = result.firstIndex(where: { $0.id == id }) else { throw EditError.notFound(id) }
        result.remove(at: index)
        return result
    }

    /// Keep the first record per ID, in list order, up to the settings limit.
    static func normalized(_ presets: [Self]) -> [Self] {
        var ids = Set<UUID>()
        var result: [Self] = []
        for preset in presets where ids.insert(preset.id).inserted {
            result.append(preset)
            if result.count == maxPresets { break }
        }
        return result
    }

    private static func editing(_ id: UUID, in presets: [Self], edit: (inout Self) -> Void) throws -> [Self] {
        var result = normalized(presets)
        guard let index = result.firstIndex(where: { $0.id == id }) else { throw EditError.notFound(id) }
        edit(&result[index])
        return result
    }

    private enum CodingKeys: String, CodingKey { case id, name, colors, createdAt, updatedAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            name: try values.decode(String.self, forKey: .name),
            colors: try values.decode(CustomThemeColors.self, forKey: .colors),
            createdAt: try values.decode(Date.self, forKey: .createdAt),
            updatedAt: try values.decodeIfPresent(Date.self, forKey: .updatedAt)
        )
    }
}
