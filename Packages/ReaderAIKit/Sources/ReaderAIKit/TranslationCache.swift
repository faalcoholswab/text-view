import Foundation

/// The engine that produced a translation; cached results of one engine are not served for another.
public enum TranslationEngineID: String, Codable, Sendable, CaseIterable {
    case foundationModels, appleTranslation
}

public enum TranslationCacheKey {
    /// A stable key for one paragraph's translation. The glossary only shapes language-model
    /// output, so pass its fingerprint for that engine and "" otherwise.
    public static func make(
        text: String, targetLanguage: String, engine: TranslationEngineID, glossaryFingerprint: String
    ) -> String {
        AIHash.key(["translation.v1", engine.rawValue, targetLanguage, glossaryFingerprint, text])
    }

    /// The cache file name for a book, so file names never reveal book identifiers.
    public static func bookFileName(bookID: String) -> String {
        AIHash.key(["translation.book.v1", bookID]) + ".json"
    }
}

/// The cache keys of a set of paragraphs. Identical paragraphs (repeated dialogue such as
/// "Yes.") share one key, so one cached translation answers every one of them.
public struct TranslationCacheLookup: Equatable, Sendable {
    public let indicesByKey: [String: [Int]]

    public init(keysByIndex: [Int: String]) {
        var grouped: [String: [Int]] = [:]
        for (index, key) in keysByIndex { grouped[key, default: []].append(index) }
        indicesByKey = grouped.mapValues { $0.sorted() }
    }

    /// Each distinct key once, in a stable order.
    public var keys: [String] { indicesByKey.keys.sorted() }

    /// Every paragraph index whose key has a cached translation.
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

/// One book's cached translations as stored on disk, versioned so a format change discards old
/// files instead of misreading them.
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
        entries[key]?.translation
    }

    public mutating func store(_ translation: String, for key: String, at date: Date) {
        entries[key] = TranslationCacheRecord(translation: translation, storedAt: date)
    }

    /// Keeps the newest `maxEntries` records.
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

    /// The stored file, or an empty cache when the data is damaged or from another format version.
    public static func decode(_ data: Data) -> TranslationCacheFile {
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let header = try? decoder.decode(Header.self, from: data), header.version == currentVersion,
              let file = try? decoder.decode(TranslationCacheFile.self, from: data) else { return TranslationCacheFile() }
        return file
    }
}
