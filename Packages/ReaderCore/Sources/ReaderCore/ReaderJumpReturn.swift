import Foundation

/// Which way the return button points: back to the reading place before a jump, or (after going
/// back) forward again to the place the jump landed on.
public enum ReaderJumpDirection: Sendable, Equatable {
    case back
    case forward
}

/// One stored reading place to return to after a jump (contents, search, bookmark, slider, link).
///
/// Jumps close together (browsing several search results or contents entries) keep the place the
/// reader left first, so one tap goes back to where they were reading; a jump after the reader has
/// stayed a while stores the new place instead. Going back swaps the two places, so the next tap
/// goes forward again.
public struct ReaderJumpReturn<Location: Equatable & Sendable>: Equatable, Sendable {
    /// Jumps within this many seconds of the previous one keep the first origin.
    public static var browsingInterval: TimeInterval { 120 }

    public private(set) var location: Location?
    public private(set) var direction: ReaderJumpDirection = .back
    private var lastJump: TimeInterval?

    public init() {}

    public var isAvailable: Bool { location != nil }

    /// Call just before a jump starts. `origin` is the reading place on screen now and `time` a
    /// monotonic clock (`ProcessInfo.systemUptime`).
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

    /// The place to move to for a tap on the return button; `current` is kept for the way back.
    /// Nil (and the button goes away) when the stored place is where the reader already is.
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

/// Remembers which library book was open when the app last went away without closing it, so the
/// next launch can open it again. Secret-vault books are never stored.
///
/// A reader is recorded only after it has stayed open for `recordDelay`, and a launch takes (and
/// removes) the stored book before opening it, so a book that crashes the app on opening is not
/// reopened again and again.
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

    /// The book to open at launch, once: the stored book is removed whether or not it is returned.
    public func takeBookToRestore() -> UUID? {
        let stored = defaults.string(forKey: Self.bookKey).flatMap(UUID.init(uuidString:))
        defaults.removeObject(forKey: Self.bookKey)
        return isEnabled ? stored : nil
    }
}
