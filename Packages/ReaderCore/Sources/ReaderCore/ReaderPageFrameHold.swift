import Foundation

public final class ReaderPageFrameHold<Frame> {
    public private(set) var isHolding = false
    private var held: Frame?
    private var latest: Frame?

    public init() {}

    @discardableResult
    public func setHolding(_ holding: Bool) -> Bool {
        guard holding != isHolding else { return false }
        isHolding = holding
        held = holding ? latest : nil
        return true
    }

    public func recapture() {
        held = nil
    }

    public func resolve(_ current: Frame) -> Frame {
        let frame = held ?? current
        if isHolding { held = frame }
        latest = frame
        return frame
    }
}
