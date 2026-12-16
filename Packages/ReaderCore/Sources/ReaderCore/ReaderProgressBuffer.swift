public struct ReaderPagePosition: Equatable, Sendable {
    public let index: Int
    public let isComplete: Bool

    public init(index: Int, isComplete: Bool) {
        self.index = index
        self.isComplete = isComplete
    }

    public init(_ progress: ReadingProgress) {
        self.init(index: progress.pageIndex, isComplete: progress.fraction == 1)
    }
}

public struct ReaderProgressBuffer<Position: Equatable & Sendable>: Sendable {
    public struct Write: Sendable {
        public let progress: ReadingProgress
        let position: Position
        let sequence: Int?
    }

    public private(set) var shown: Position
    public private(set) var latestSequenced: ReadingProgress?
    private var pendingWrite: Write?
    private var sequence = 0

    public init(shown: Position) {
        self.shown = shown
    }

    public var pending: ReadingProgress? { pendingWrite?.progress }

    public mutating func show(_ position: Position) {
        shown = position
    }

    public mutating func schedule(_ progress: ReadingProgress, at position: Position) {
        pendingWrite = Write(progress: progress, position: position, sequence: nil)
    }

    public mutating func scheduleSequenced(_ progress: ReadingProgress, at position: Position) {
        sequence += 1
        latestSequenced = progress
        pendingWrite = Write(progress: progress, position: position, sequence: sequence)
    }

    public mutating func take() -> Write? {
        defer { pendingWrite = nil }
        return pendingWrite
    }

    public mutating func discardPending() {
        pendingWrite = nil
        sequence += 1
    }

    @discardableResult
    mutating func endSequence() -> ReadingProgress? {
        let final = latestSequenced
        discardPending()
        latestSequenced = nil
        return final
    }

    @discardableResult
    public mutating func restore(_ write: Write, isActive: Bool) -> Bool {
        guard isActive, pendingWrite == nil, write.position == shown,
              write.sequence.map({ $0 == sequence }) ?? true else { return false }
        pendingWrite = write
        return true
    }
}
