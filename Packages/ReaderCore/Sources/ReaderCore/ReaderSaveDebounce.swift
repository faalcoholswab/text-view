import Foundation

public struct ReaderSaveDebounce: Sendable {
    public enum Decision: Equatable, Sendable {
        case flush(background: Bool)
        case wait(until: ContinuousClock.Instant)
    }

    private var firstChange: ContinuousClock.Instant?

    public init() {}

    public mutating func changed(
        at now: ContinuousClock.Instant, isForeground: Bool, immediately: Bool = false
    ) -> Decision {
        guard isForeground, !immediately else {
            reset()
            return .flush(background: true)
        }
        let first = firstChange ?? now
        firstChange = first
        let deadline = min(now.advanced(by: .seconds(3)), first.advanced(by: .seconds(15)))
        guard deadline > now else {
            reset()
            return .flush(background: false)
        }
        return .wait(until: deadline)
    }

    public mutating func reset() {
        firstChange = nil
    }
}
