import Foundation

public struct TranslationGlossaryEntry: Hashable, Codable, Sendable, Identifiable {
    public static let maxFieldLength = 80

    public let source: String
    public let target: String
    public let note: String?

    public init(source: String, target: String, note: String? = nil) {
        self.source = Self.cleaned(source)
        self.target = Self.cleaned(target)
        let note = note.map(Self.cleaned) ?? ""
        self.note = note.isEmpty ? nil : note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            source: try container.decode(String.self, forKey: .source),
            target: try container.decode(String.self, forKey: .target),
            note: try container.decodeIfPresent(String.self, forKey: .note)
        )
    }

    public var id: String { Self.normalizedKey(source) }

    public static func normalizedKey(_ term: String) -> String {
        cleaned(term).precomposedStringWithCanonicalMapping.lowercased()
    }

    static func cleaned(_ text: String) -> String {
        String(TranslationBatcher.singleLine(text).prefix(maxFieldLength))
    }
}

public struct TranslationGlossary: Hashable, Codable, Sendable {
    public static let maxEntries = 80

    public private(set) var entries: [TranslationGlossaryEntry]

    public enum UpsertResult: Equatable, Sendable {
        case added, updated, limitReached, invalid
    }

    public init(entries: [TranslationGlossaryEntry] = []) {
        var result: [TranslationGlossaryEntry] = []
        for entry in entries where !entry.source.isEmpty && !entry.target.isEmpty {
            if let index = result.firstIndex(where: { $0.id == entry.id }) {
                result[index] = entry
            } else if result.count < Self.maxEntries {
                result.append(entry)
            }
        }
        self.entries = result
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(entries: try container.decode([TranslationGlossaryEntry].self, forKey: .entries))
    }

    public var isFull: Bool { entries.count >= Self.maxEntries }

    @discardableResult
    public mutating func upsert(_ entry: TranslationGlossaryEntry) -> UpsertResult {
        guard !entry.source.isEmpty, !entry.target.isEmpty else { return .invalid }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
            return .updated
        }
        guard !isFull else { return .limitReached }
        entries.append(entry)
        return .added
    }

    public mutating func remove(source: String) {
        let key = TranslationGlossaryEntry.normalizedKey(source)
        entries.removeAll { $0.id == key }
    }

    public func relevantEntries(in text: String) -> [TranslationGlossaryEntry] {
        let haystack = text.precomposedStringWithCanonicalMapping.lowercased()
        return entries.filter { haystack.contains($0.id) }
    }

    public func promptBlock(for text: String? = nil) -> String {
        let listed = text.map(relevantEntries(in:)) ?? entries
        guard !listed.isEmpty else { return "" }
        let lines = listed.map { entry -> String in
            let note = entry.note.map { " (\($0))" } ?? ""
            return "- \(entry.source) => \(entry.target)\(note)"
        }
        return "Glossary (always translate these terms exactly as given):\n" + lines.joined(separator: "\n")
    }

    public var fingerprint: String {
        guard !entries.isEmpty else { return "" }
        let sorted = entries.sorted { $0.id < $1.id }
        return AIHash.key(sorted.flatMap { [$0.id, $0.target, $0.note ?? ""] })
    }
}

public enum TranslationPrompt {
    // The model prompt expects an English language name, not a locale identifier.
    public static func instructions(targetLanguage: String, glossaryBlock: String) -> String {
        var text = """
        You are a literary translator. Translate every numbered line the user sends into \(targetLanguage).
        Rules:
        - Answer with exactly one line per input line, each starting with the same marker, like [1], [2], in the same order.
        - Never merge, split, skip, add or renumber lines.
        - Keep names consistent and keep the tone of the original.
        - Output only the translated lines, with no notes or explanations.
        """
        if !glossaryBlock.isEmpty { text += "\n\n---\n\n" + glossaryBlock }
        return text
    }

    public static func prompt(for batch: TranslationBatch) -> String {
        batch.markedText
    }
}
