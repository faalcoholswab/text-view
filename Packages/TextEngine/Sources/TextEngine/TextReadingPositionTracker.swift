/// Decides which source byte a text reader saves as its reading position while windows load,
/// land and are read.
///
/// A newly published window has not been shown yet: until its view reports where it landed, the
/// last confirmed position stays saved, so closing or leaving the app in between never saves a
/// stand-in byte (a window's last byte, a provisional seek's first). A cursor (where a fast-reading
/// session stopped, or the position a book reopened at) is saved instead of the shown page or
/// line start while the reader stays on it: a page holding it reports a start at or before it.
public struct TextReadingPositionTracker: Sendable, Equatable {
    /// The shown window whose landing report is still due.
    public private(set) var awaitingLanding: Int?
    public private(set) var cursor: UInt64?

    public init() {}

    public mutating func pin(_ cursor: UInt64?) {
        self.cursor = cursor
    }

    /// A window is requested that opens at `target` (nil: no particular byte). A cursor survives
    /// only a request that reopens on it, such as a relayout or the indexed page replacing a
    /// provisional one.
    public mutating func request(opensAt target: UInt64?) {
        if target == nil || target != cursor { cursor = nil }
    }

    /// A new window is shown as `displayID`. With `awaitsLanding`, its first report is saved
    /// whatever it is; until then nothing new is.
    public mutating func publish(displayID: Int, awaitsLanding: Bool) {
        awaitingLanding = awaitsLanding ? displayID : nil
    }

    /// The position to save for a report from the shown window `displayID` of the page or line
    /// start at `offset`, or nil to keep `saved`. `finishesBook` means the book's final line is on
    /// screen. Without a landing, a cursor or a reader movement, a saved end of the book stays.
    ///
    /// A cursor outranks a finished book: landing on the final page with a cursor mid-page (fast
    /// reading stopped there, or the book reopened there) keeps the cursor. Only reading past it
    /// (a reader's move, or a page start after it) saves the end of the book; a cursor at the end
    /// of the book (fast reading that read to the end) is already that end.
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

    /// The cursor, when the reader is still on it: the shown window (`window`, its end included
    /// for a cursor at the end of its text) has landed and its shown text starts at or before the
    /// cursor (`shownStart`, nil when unknown). Reading resumes there rather than at the start of
    /// the page or line that holds it.
    public func confirmedCursor(shownStart: UInt64?, in window: ClosedRange<UInt64>) -> UInt64? {
        guard awaitingLanding == nil, let cursor, window.contains(cursor) else { return nil }
        if let shownStart, shownStart > cursor { return nil }
        return cursor
    }
}
