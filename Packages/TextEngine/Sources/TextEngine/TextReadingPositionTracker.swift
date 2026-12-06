// Save only bytes confirmed by a landed window, never a pending turn's target.
public struct TextReadingPositionTracker: Sendable, Equatable {
    public private(set) var awaitingLanding: Int?
    public private(set) var cursor: UInt64?

    public init() {}

    public mutating func pin(_ cursor: UInt64?) {
        self.cursor = cursor
    }

    public mutating func request(opensAt target: UInt64?) {
        if target == nil || target != cursor { cursor = nil }
    }

    public mutating func publish(displayID: Int, awaitsLanding: Bool) {
        awaitingLanding = awaitsLanding ? displayID : nil
    }

    // A pinned final-page cursor wins over saving the end of the book.
    public mutating func position(
        reportedAt offset: UInt64, displayID: Int, userMoved: Bool, finishesBook: Bool, saved: UInt64,
        fileSize: UInt64
    ) -> UInt64? {
        let lands = awaitingLanding == displayID
        if lands { awaitingLanding = nil }
        if let cursor {
            if !userMoved, offset <= cursor { return cursor }
            self.cursor = nil
            return finishesBook ? fileSize : offset
        }
        if finishesBook { return fileSize }
        return lands || userMoved || saved != fileSize ? offset : nil
    }

    public func confirmedCursor(shownStart: UInt64?, in window: ClosedRange<UInt64>) -> UInt64? {
        guard awaitingLanding == nil, let cursor, window.contains(cursor) else { return nil }
        if let shownStart, shownStart > cursor { return nil }
        return cursor
    }
}
