import Foundation

public enum ReaderJumpDirection: Sendable, Equatable {
    case back
    case forward
}

public struct ReaderJumpReturn<Location: Equatable & Sendable>: Equatable, Sendable {
    public static var browsingInterval: TimeInterval { 120 }

    public private(set) var location: Location?
    public private(set) var direction: ReaderJumpDirection = .back
    private var lastJump: TimeInterval?

    public init() {}

    public var isAvailable: Bool { location != nil }

    // Pass monotonic time, e.g. `ProcessInfo.systemUptime`.
    public mutating func willJump(from origin: Location, at time: TimeInterval) {
        let browsing = direction == .back && location != nil && lastJump.map {
            time >= $0 && time - $0 < Self.browsingInterval
        } == true
        if !browsing {
            location = origin
            direction = .back
        }
        lastJump = time
    }

    public mutating func take(current: Location) -> Location? {
        guard let target = location else { return nil }
        guard target != current else {
            clear()
            return nil
        }
        location = current
        direction = direction == .back ? .forward : .back
        lastJump = nil
        return target
    }

    public mutating func clear() {
        location = nil
        direction = .back
        lastJump = nil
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
