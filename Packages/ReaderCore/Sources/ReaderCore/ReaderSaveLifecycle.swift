import Foundation

public struct ReaderSaveSceneState: Sendable {
    public enum Event: Sendable {
        case sceneBecameActive
        case sceneBecameInactive
        case willResignActive
    }

    private var flushed = false

    public init() {}

    public mutating func shouldFlush(_ event: Event) -> Bool {
        switch event {
        case .sceneBecameActive:
            flushed = false
            return false
        case .sceneBecameInactive, .willResignActive:
            guard !flushed else { return false }
            flushed = true
            return true
        }
    }
}

public struct ReaderSaveLifecycle<Position: Equatable & Sendable>: Sendable {
    public typealias Write = ReaderProgressBuffer<Position>.Write

    public enum Event: Sendable {
        case open
        case changed(
            ReadingProgress, at: Position, now: ContinuousClock.Instant, isForeground: Bool, immediately: Bool
        )
        case timerFired
        case flush(background: Bool)
        case close
        case closeChapter(hasFinalSample: Bool)
        case discardPending
        case writeFailed(Write)
    }

    public enum Effect: Sendable {
        case enqueue(Write)
        case reserveFinal(ReadingProgress?)
        case assertBackground
        case armTimer(until: ContinuousClock.Instant)
        case cancelTimer
        case showNotice
    }

    public private(set) var isOpen: Bool
    private var buffer: ReaderProgressBuffer<Position>
    private var debounce = ReaderSaveDebounce()

    public init(shown: Position, isOpen: Bool = true) {
        self.isOpen = isOpen
        buffer = ReaderProgressBuffer(shown: shown)
    }

    public var shown: Position { buffer.shown }
    public var pending: ReadingProgress? { buffer.pending }

    public mutating func show(_ position: Position) {
        buffer.show(position)
    }

    public mutating func handle(_ event: Event, recoveryPending: Bool = false) -> [Effect] {
        switch event {
        case .open:
            isOpen = true
            return []
        case let .changed(progress, position, now, isForeground, immediately):
            guard isOpen, !recoveryPending else { return [] }
            buffer.scheduleSequenced(progress, at: position)
            switch debounce.changed(at: now, isForeground: isForeground, immediately: immediately) {
            case let .flush(background): return flush(background: background, recoveryPending: false)
            case let .wait(deadline): return [.armTimer(until: deadline)]
            }
        case .timerFired:
            return flush(background: false, recoveryPending: recoveryPending)
        case let .flush(background):
            return flush(background: background, recoveryPending: recoveryPending)
        case .close:
            guard isOpen else { return [] }
            isOpen = false
            let effects = flush(background: true, recoveryPending: recoveryPending)
            buffer.discardPending()
            return effects
        case let .closeChapter(hasFinalSample):
            guard isOpen else { return [] }
            isOpen = false
            debounce.reset()
            let known = buffer.latestSequenced
            buffer.discardPending()
            guard known != nil || hasFinalSample else { return [.cancelTimer] }
            return [.cancelTimer, .reserveFinal(known), .assertBackground]
        case .discardPending:
            debounce.reset()
            buffer.discardPending()
            return [.cancelTimer]
        case let .writeFailed(write):
            buffer.restore(write, isActive: isOpen && !recoveryPending)
            return [.showNotice]
        }
    }

    private mutating func flush(background: Bool, recoveryPending: Bool) -> [Effect] {
        debounce.reset()
        if recoveryPending { buffer.discardPending() }
        var effects: [Effect] = [.cancelTimer]
        if let write = buffer.take() { effects.append(.enqueue(write)) }
        if background { effects.append(.assertBackground) }
        return effects
    }
}
