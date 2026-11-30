import Foundation
import Observation
import ReaderCore

/// TXT chapter rules one book keeps for itself, apart from the default rules in viewer settings.
///
/// The book's contents sheet edits these, so tuning the headings of one novel never changes how
/// other books (or the other books of its folder or series) find their chapters. A book without
/// rules of its own follows the default rules from 보기 설정. Kept on this device only.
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

    /// The book's own rules, or nil when it follows the default rules.
    func rules(for bookID: UUID) -> String? {
        rulesByBook[bookID.uuidString]
    }

    /// The rules the book's contents are found with.
    func effectiveRules(for bookID: UUID, default defaultRules: String) -> String {
        rules(for: bookID) ?? defaultRules
    }

    /// Gives the book rules of its own, or with nil makes it follow the default rules again. Rules
    /// equal to `defaultRules` also follow the default, so later edits of the default reach the book.
    func setRules(_ rules: String?, for bookID: UUID, default defaultRules: String? = nil) {
        let key = bookID.uuidString
        var normalized = rules.map(ViewerSettings.Text.normalizedChapterKeywords)
        if normalized == defaultRules { normalized = nil }
        guard rulesByBook[key] != normalized else { return }
        rulesByBook[key] = normalized
        save()
    }

    /// Deleted books lose their rules.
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
