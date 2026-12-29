import Foundation

public struct ReaderSearchHistory: Codable, Sendable, Equatable {
    public static let defaultLimit = 20
    public static let maxQueryLength = 200

    public private(set) var entries: [String]
    public let limit: Int

    public init(entries: [String] = [], limit: Int = ReaderSearchHistory.defaultLimit) {
        self.entries = []
        self.limit = max(1, limit)
        for rawQuery in entries {
            guard self.entries.count < self.limit else { break }
            guard let query = Self.normalized(rawQuery),
                  !self.entries.contains(where: { Self.matches($0, query) }) else { continue }
            self.entries.append(query)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        let limit = (try? container?.decode(Int.self, forKey: .limit)) ?? Self.defaultLimit
        var entries: [String] = []
        if var array = try? container?.nestedUnkeyedContainer(forKey: .entries) {
            while !array.isAtEnd, let element = try? array.superDecoder() {
                if let entry = try? String(from: element) {
                    entries.append(entry)
                }
            }
        }
        self.init(entries: entries, limit: limit)
    }

    public mutating func record(_ rawQuery: String) {
        guard let query = Self.normalized(rawQuery) else { return }
        entries.removeAll { Self.matches($0, query) }
        entries.insert(query, at: 0)
        if entries.count > limit {
            entries.removeLast()
        }
    }

    public mutating func remove(_ query: String) {
        guard let query = Self.normalized(query) else { return }
        entries.removeAll { Self.matches($0, query) }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    private static func normalized(_ rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxQueryLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matches(_ entry: String, _ query: String) -> Bool {
        entry.localizedCaseInsensitiveCompare(query) == .orderedSame
    }
}

public struct ReaderInlineSearchState: Sendable, Equatable {
    public var query: String
    public var totalMatches: Int {
        didSet {
            totalMatches = max(0, totalMatches)
            currentIndex = Self.clampedIndex(currentIndex, totalMatches: totalMatches)
        }
    }
    public var currentIndex: Int {
        didSet {
            currentIndex = Self.clampedIndex(currentIndex, totalMatches: totalMatches)
        }
    }
    public var isPresented: Bool
    public private(set) var barAtTop = false
    private var hasManualPlacement = false

    public init(query: String = "", totalMatches: Int = 0, currentIndex: Int = 0, isPresented: Bool = false) {
        self.query = query
        self.totalMatches = max(0, totalMatches)
        self.currentIndex = Self.clampedIndex(currentIndex, totalMatches: self.totalMatches)
        self.isPresented = isPresented
    }

    public var hasMatches: Bool { totalMatches > 0 }
    public var isActive: Bool {
        isPresented && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    public var displayCounter: String {
        hasMatches ? "\(currentIndex + 1) / \(totalMatches)" : "0 / 0"
    }

    public mutating func activate(query: String, totalMatches: Int, selectedIndex: Int) {
        if !isPresented || self.query != query {
            hasManualPlacement = false
            barAtTop = false
        }
        self.query = query
        updateMatchCount(totalMatches, preservingIndex: selectedIndex)
        isPresented = true
    }

    public mutating func updateMatchCount(_ totalMatches: Int, preservingIndex preferred: Int? = nil) {
        let index = preferred ?? currentIndex
        self.totalMatches = totalMatches
        currentIndex = index
    }

    @discardableResult
    public mutating func stepNext() -> Int? {
        guard hasMatches else { return nil }
        currentIndex = (currentIndex + 1) % totalMatches
        return currentIndex
    }

    @discardableResult
    public mutating func stepPrevious() -> Int? {
        guard hasMatches else { return nil }
        currentIndex = currentIndex == 0 ? totalMatches - 1 : currentIndex - 1
        return currentIndex
    }

    /// Move only when a hit is near the controls. Hits in the middle leave the
    /// buttons in place, and a reader's explicit drag wins for this search.
    public mutating func avoidMatch(at fraction: Double) {
        guard isActive, !hasManualPlacement, (0...1).contains(fraction) else { return }
        if fraction >= 2.0 / 3 { barAtTop = true }
        if fraction <= 1.0 / 3 { barAtTop = false }
    }

    public mutating func placeBar(atTop: Bool) {
        barAtTop = atTop
        hasManualPlacement = true
    }

    public mutating func dismiss(clearQuery: Bool = false) {
        isPresented = false
        hasManualPlacement = false
        barAtTop = false
        if clearQuery {
            query = ""
            totalMatches = 0
        }
    }

    private static func clampedIndex(_ index: Int, totalMatches: Int) -> Int {
        min(max(0, index), max(0, totalMatches - 1))
    }
}
