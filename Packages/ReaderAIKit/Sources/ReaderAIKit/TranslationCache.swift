import Foundation

public enum TranslationEngineID: String, Codable, Sendable, CaseIterable {
    case foundationModels, appleTranslation
}

public enum TranslationCacheKey {
    // Only the language-model engine consumes the glossary; other callers pass an empty fingerprint.
    public static func make(
        text: String, targetLanguage: String, engine: TranslationEngineID, glossaryFingerprint: String
    ) -> String {
        AIHash.key(["translation.v1", engine.rawValue, targetLanguage, glossaryFingerprint, text])
    }

    // Keep book identifiers out of visible cache filenames.
    public static func bookFileName(bookID: String) -> String {
        AIHash.key(["translation.book.v1", bookID]) + ".json"
    }
}

public struct TranslationCacheLookup: Equatable, Sendable {
    public let indicesByKey: [String: [Int]]

    public init(keysByIndex: [Int: String]) {
        var grouped: [String: [Int]] = [:]
        for (index, key) in keysByIndex { grouped[key, default: []].append(index) }
        indicesByKey = grouped.mapValues { $0.sorted() }
    }

    public var keys: [String] { indicesByKey.keys.sorted() }

    public func translations(from found: [String: String]) -> [Int: String] {
        var result: [Int: String] = [:]
        for (key, text) in found {
            for index in indicesByKey[key] ?? [] { result[index] = text }
        }
        return result
    }
}

public struct TranslationCacheRecord: Codable, Equatable, Sendable {
    public var translation: String
    public var storedAt: Date

    public init(translation: String, storedAt: Date) {
        self.translation = translation
        self.storedAt = storedAt
    }
}

public struct TranslationCacheFile: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let defaultMaxEntries = 20_000

    public private(set) var version: Int
    public private(set) var entries: [String: TranslationCacheRecord]

    public init() {
        version = Self.currentVersion
        entries = [:]
    }

    public func translation(for key: String) -> String? {
        guard let value = entries[key]?.translation,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    public mutating func store(_ translation: String, for key: String, at date: Date) {
        guard !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entries[key] = TranslationCacheRecord(translation: translation, storedAt: date)
    }

    public mutating func prune(maxEntries: Int = TranslationCacheFile.defaultMaxEntries) {
        guard entries.count > maxEntries else { return }
        let keep = entries.sorted {
            if $0.value.storedAt != $1.value.storedAt { return $0.value.storedAt > $1.value.storedAt }
            return $0.key < $1.key
        }.prefix(max(0, maxEntries))
        entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) -> TranslationCacheFile {
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let header = try? decoder.decode(Header.self, from: data), header.version == currentVersion,
              let file = try? decoder.decode(TranslationCacheFile.self, from: data) else { return TranslationCacheFile() }
        return file
    }
}
