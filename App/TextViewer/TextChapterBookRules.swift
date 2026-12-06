import Foundation
import Observation
import ReaderCore

@MainActor
@Observable
final class TextChapterBookRules {
    static let shared = TextChapterBookRules()

    private static let storageKey = "text.chapterRulesByBook"
    @ObservationIgnored private let defaults: UserDefaults
    private var rulesByBook: [String: String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rulesByBook = defaults.dictionary(forKey: Self.storageKey) as? [String: String] ?? [:]
    }

    func rules(for bookID: UUID) -> String? {
        rulesByBook[bookID.uuidString]
    }

    func effectiveRules(for bookID: UUID, default defaultRules: String) -> String {
        rules(for: bookID) ?? defaultRules
    }

    func setRules(_ rules: String?, for bookID: UUID, default defaultRules: String? = nil) {
        let key = bookID.uuidString
        var normalized = rules.map(ViewerSettings.Text.normalizedChapterKeywords)
        if normalized == defaultRules { normalized = nil }
        guard rulesByBook[key] != normalized else { return }
        rulesByBook[key] = normalized
        save()
    }

    func forgetBooks(_ ids: Set<UUID>) {
        let keys = ids.map(\.uuidString).filter { rulesByBook[$0] != nil }
        guard !keys.isEmpty else { return }
        for key in keys { rulesByBook[key] = nil }
        save()
    }

    private func save() {
        if rulesByBook.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else {
            defaults.set(rulesByBook, forKey: Self.storageKey)
        }
    }
}
