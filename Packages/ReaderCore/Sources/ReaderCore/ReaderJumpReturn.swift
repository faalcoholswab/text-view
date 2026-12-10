import Foundation

public enum ReaderJumpDirection: Sendable, Equatable {
    case back
    case forward
}

public struct ReaderJumpReturn<Location: Equatable & Sendable>: Equatable, Sendable {
    public static var browsingInterval: TimeInterval { 120 }
    public static var pageTurnLimit: Int { 3 }
    public static var maxHistory: Int { 5 }

    public private(set) var location: Location?
    public private(set) var direction: ReaderJumpDirection = .back
    public private(set) var history: [Location] = []
    private var lastJump: TimeInterval?
    private var pageTurns = 0

    public init() {}

    public var isAvailable: Bool { location != nil }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.location == rhs.location && lhs.direction == rhs.direction
            && lhs.lastJump == rhs.lastJump && lhs.pageTurns == rhs.pageTurns
    }

    // Pass monotonic time, e.g. `ProcessInfo.systemUptime`.
    public mutating func willJump(from origin: Location, at time: TimeInterval) {
        recordHistory(origin)
        let browsing = direction == .back && location != nil && lastJump.map {
            time >= $0 && time - $0 < Self.browsingInterval
        } == true
        if !browsing {
            location = origin
            direction = .back
        }
        lastJump = time
        pageTurns = 0
    }

    public mutating func didTurnPage(_ count: Int = 1) {
        guard location != nil, count > 0 else { return }
        if count >= Self.pageTurnLimit - pageTurns {
            resetReturn()
        } else {
            pageTurns += count
        }
    }

    public mutating func take(current: Location) -> Location? {
        guard let target = location else { return nil }
        guard target != current else {
            resetReturn()
            return nil
        }
        resetReturn(to: current, direction: direction == .back ? .forward : .back)
        return target
    }

    public mutating func takeHistory(at index: Int, current: Location) -> Location? {
        guard history.indices.contains(index) else { return nil }
        let target = history[index]
        guard target != current else { return nil }
        recordHistory(current)
        resetReturn(to: current, direction: .forward)
        return target
    }

    public mutating func clearHistory() {
        history.removeAll()
    }

    public mutating func clear() {
        resetReturn()
        clearHistory()
    }

    private mutating func recordHistory(_ origin: Location) {
        history.removeAll { $0 == origin }
        history.insert(origin, at: 0)
        if history.count > Self.maxHistory {
            history.removeLast()
        }
    }

    private mutating func resetReturn(to location: Location? = nil, direction: ReaderJumpDirection = .back) {
        self.location = location
        self.direction = direction
        lastJump = nil
        pageTurns = 0
    }
}

public struct ReaderLaunchRestore {
    public static let enabledKey = "reader.restoresLastBookOnLaunch"
    public static let bookKey = "reader.openBookAtExit"
    public static let enabledByDefault = true
    public static let recordDelay: Duration = .seconds(5)

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isEnabled: Bool {
        defaults.object(forKey: Self.enabledKey) as? Bool ?? Self.enabledByDefault
    }

    public func readerDidOpen(_ bookID: UUID, isPrivate: Bool) {
        if isPrivate {
            readerDidClose()
        } else {
            defaults.set(bookID.uuidString, forKey: Self.bookKey)
        }
    }

    public func readerDidClose() {
        defaults.removeObject(forKey: Self.bookKey)
    }

    public func takeBookToRestore() -> UUID? {
        let stored = defaults.string(forKey: Self.bookKey).flatMap(UUID.init(uuidString:))
        defaults.removeObject(forKey: Self.bookKey)
        return isEnabled ? stored : nil
    }
}
