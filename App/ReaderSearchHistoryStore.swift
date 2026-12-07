import Combine
import Foundation
import ReaderCore

@MainActor
final class ReaderSearchHistoryStore: ObservableObject {
    static let shared = ReaderSearchHistoryStore()

    @Published private(set) var entries: [String]

    private let defaults: UserDefaults
    private let storageKey: String
    private var history: ReaderSearchHistory

    convenience init(defaults: UserDefaults = .standard, storageKey: String = "reader.search.history.v1") {
        self.init(bookID: nil, defaults: defaults, storageKey: storageKey)
    }

    init(bookID: UUID?, defaults: UserDefaults = .standard, storageKey: String = "reader.search.history.v1") {
        self.defaults = defaults
        let key = bookID.map { "\(storageKey).\($0.uuidString)" } ?? storageKey
        self.storageKey = key
        let saved = defaults.data(forKey: key).flatMap {
            try? JSONDecoder().decode(ReaderSearchHistory.self, from: $0)
        }
        let history = ReaderSearchHistory(entries: saved?.entries ?? [])
        self.history = history
        self.entries = history.entries
    }

    func record(_ query: String) {
        history.record(query)
        persistChanges()
    }

    func remove(_ query: String) {
        history.remove(query)
        persistChanges()
    }

    func clear() {
        history.removeAll()
        persistChanges()
    }

    private func persistChanges() {
        guard entries != history.entries else { return }
        if let data = try? JSONEncoder().encode(history) {
            defaults.set(data, forKey: storageKey)
        }
        entries = history.entries
    }
}
