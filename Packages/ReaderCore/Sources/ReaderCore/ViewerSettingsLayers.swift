import Foundation

public enum ViewerSettingsScope: Hashable, Sendable {
    case book(UUID)
    case series(String)
    case folder(UUID)

    private static let bookPrefix = "book:"
    private static let seriesPrefix = "series:"
    private static let folderPrefix = "folder:"

    public static func middle(seriesTitle: String?, folderID: UUID?) -> ViewerSettingsScope? {
        let series = LibraryOrganizer.normalizedSeriesTitle(seriesTitle ?? "")
        if !series.isEmpty { return .series(series) }
        return folderID.map(ViewerSettingsScope.folder)
    }

    public static func layers(bookID: UUID, seriesTitle: String?, folderID: UUID?) -> [ViewerSettingsScope] {
        (middle(seriesTitle: seriesTitle, folderID: folderID).map { [$0] } ?? []) + [.book(bookID)]
    }

    public var storageKey: String {
        switch self {
        case let .book(id): return Self.bookPrefix + id.uuidString
        case let .series(title): return Self.seriesPrefix + title
        case let .folder(id): return Self.folderPrefix + id.uuidString
        }
    }

    public init?(storageKey: String) {
        if storageKey.hasPrefix(Self.bookPrefix) {
            guard let id = UUID(uuidString: String(storageKey.dropFirst(Self.bookPrefix.count))) else { return nil }
            self = .book(id)
        } else if storageKey.hasPrefix(Self.folderPrefix) {
            guard let id = UUID(uuidString: String(storageKey.dropFirst(Self.folderPrefix.count))) else { return nil }
            self = .folder(id)
        } else if storageKey.hasPrefix(Self.seriesPrefix) {
            let title = String(storageKey.dropFirst(Self.seriesPrefix.count))
            guard !title.isEmpty else { return nil }
            self = .series(title)
        } else {
            return nil
        }
    }
}

public struct ViewerSettingsOverride: Codable, Sendable, Hashable {
    private var fields: [String: SettingsJSON]

    public init() { fields = [:] }

    public init(capturing settings: ViewerSettings, over parent: ViewerSettings) {
        fields = [:]
        guard case let .object(child)? = SettingsJSON(encoding: settings),
              case let .object(base)? = SettingsJSON(encoding: parent) else { return }
        for key in ViewerSettings.layeredKeyNames {
            if let difference = SettingsJSON.difference(child[key] ?? .null, from: base[key] ?? .null) {
                fields[key] = difference
            }
        }
    }

    public func merging(_ newer: ViewerSettingsOverride) -> ViewerSettingsOverride {
        var result = self
        for (key, value) in newer.fields {
            result.fields[key] = result.fields[key].map { $0.overlaying(value) } ?? value
        }
        return result
    }

    public var isEmpty: Bool { fields.keys.allSatisfy { !ViewerSettings.layeredKeyNames.contains($0) } }

    public func applied(to settings: ViewerSettings) -> ViewerSettings {
        let layered = fields.filter { ViewerSettings.layeredKeyNames.contains($0.key) }
        guard !layered.isEmpty, let base = SettingsJSON(encoding: settings),
              let merged = base.merging(.object(layered)).decoded(as: ViewerSettings.self) else { return settings }
        return merged
    }

    public init(from decoder: Decoder) throws {
        guard case let .object(fields) = try SettingsJSON(from: decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an object"))
        }
        self.fields = fields
    }

    public func encode(to encoder: Encoder) throws {
        try SettingsJSON.object(fields).encode(to: encoder)
    }
}

extension ViewerSettings {
    public func replacingLayeredFields(from source: ViewerSettings) -> ViewerSettings {
        ViewerSettingsOverride(capturing: source, over: self).applied(to: self)
    }
}

// Journal entries use `ViewerSettingsScope.storageKey`; a nil value is a pending deletion.
public enum ViewerSettingsLayerChanges {
    public static func merged(
        committed: [String: ViewerSettingsOverride], uncommitted: [String: ViewerSettingsOverride?]
    ) -> [String: ViewerSettingsOverride] {
        var result = committed
        for (key, layer) in uncommitted { result[key] = layer }
        return result
    }

    public static func following(
        _ plan: ViewerSettingsLayerLifecycle.Plan, liveKeys: Set<String>,
        layers: [String: ViewerSettingsOverride], pending: Set<String>
    ) -> (layers: [String: ViewerSettingsOverride], pending: Set<String>) {
        var layers = layers
        var pending = pending
        for (old, new) in plan.moves.sorted(by: { $0.key < $1.key }) {
            let moved = layers.removeValue(forKey: old)
            guard !pending.contains(new) else {
                pending.remove(old)
                continue
            }
            layers[new] = moved
            if pending.remove(old) != nil { pending.insert(new) }
        }
        for key in plan.removals {
            layers[key] = nil
            pending.remove(key)
        }
        for key in pending where ViewerSettingsScope(storageKey: key) != nil && !liveKeys.contains(key) {
            layers[key] = nil
            pending.remove(key)
        }
        return (layers, pending)
    }

    public static func uncommitted(
        journal: [String: ViewerSettingsOverride?], inMemory: [String: ViewerSettingsOverride?]
    ) -> [String: ViewerSettingsOverride?] {
        journal.merging(inMemory) { _, newer in newer }
    }
}

// Supply `layers` broadest first.
public struct ViewerSettingsResolution: Sendable, Hashable {
    public struct Layer: Sendable, Hashable {
        public var scope: ViewerSettingsScope
        public var override: ViewerSettingsOverride

        public init(scope: ViewerSettingsScope, override: ViewerSettingsOverride) {
            self.scope = scope
            self.override = override
        }
    }

    public var defaults: ViewerSettings
    public var layers: [Layer]

    public init(defaults: ViewerSettings, layers: [Layer] = []) {
        self.defaults = defaults
        self.layers = layers
    }

    public var effective: ViewerSettings { resolved(through: layers.count) }

    public var editedScope: ViewerSettingsScope? { layers.last?.scope }

    public var inherited: ViewerSettings { resolved(through: max(layers.count - 1, 0)) }

    public mutating func apply(_ edited: ViewerSettings) {
        guard let last = layers.indices.last else {
            defaults = edited
            return
        }
        let changes = ViewerSettingsOverride(capturing: edited, over: effective)
        defaults = edited.replacingLayeredFields(from: defaults)
        layers[last].override = layers[last].override.merging(changes)
    }

    public mutating func promoteEditedLayerToDefaults() {
        guard let last = layers.indices.last else { return }
        let shown = effective
        defaults = defaults.replacingLayeredFields(from: shown)
        layers[last].override = ViewerSettingsOverride(capturing: shown, over: inherited)
    }

    public mutating func removeEditedLayer(keepingChanges: Bool) {
        guard let removed = layers.popLast() else { return }
        guard keepingChanges else { return }
        if let below = layers.indices.last {
            layers[below].override = layers[below].override.merging(removed.override)
        } else {
            defaults = removed.override.applied(to: defaults)
        }
    }

    private func resolved(through count: Int) -> ViewerSettings {
        layers.prefix(count).reduce(defaults) { $1.override.applied(to: $0) }
    }
}

enum SettingsJSON: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([SettingsJSON])
    case object([String: SettingsJSON])

    init?<Value: Encodable>(encoding value: Value) {
        guard let data = try? JSONEncoder().encode(value),
              let tree = try? JSONDecoder().decode(SettingsJSON.self, from: data) else { return nil }
        self = tree
    }

    func decoded<Value: Decodable>(as type: Value.Type) -> Value? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func difference(_ child: SettingsJSON, from parent: SettingsJSON) -> SettingsJSON? {
        guard child != parent else { return nil }
        guard case let .object(childFields) = child, case let .object(parentFields) = parent else { return child }
        var result: [String: SettingsJSON] = [:]
        for (key, value) in childFields {
            if let difference = difference(value, from: parentFields[key] ?? .null) { result[key] = difference }
        }
        for key in parentFields.keys where childFields[key] == nil { result[key] = .null }
        return .object(result)
    }

    func overlaying(_ layer: SettingsJSON) -> SettingsJSON {
        guard case var .object(fields) = self, case let .object(layerFields) = layer else { return layer }
        for (key, value) in layerFields {
            fields[key] = fields[key].map { $0.overlaying(value) } ?? value
        }
        return .object(fields)
    }

    func merging(_ layer: SettingsJSON) -> SettingsJSON {
        guard case var .object(fields) = self, case let .object(layerFields) = layer else { return layer }
        for (key, value) in layerFields {
            if value == .null {
                fields[key] = nil
            } else {
                fields[key] = (fields[key] ?? .null).merging(value)
            }
        }
        return .object(fields)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SettingsJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: SettingsJSON].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}
