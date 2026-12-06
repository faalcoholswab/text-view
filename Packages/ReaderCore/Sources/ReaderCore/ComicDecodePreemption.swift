// Resolve cache hits and existing flights before applying decode preemption.
public enum ComicDecodePreemption {
    public static func victim<Flight>(
        visibleDecodeQueued: Bool, freeSlots: Int, hasVisibleFlight: Bool,
        orphan: @autoclosure () -> Flight?, prefetch: @autoclosure () -> Flight?
    ) -> Flight? {
        guard visibleDecodeQueued, freeSlots <= 0 else { return nil }
        if let flight = orphan() { return flight }
        return hasVisibleFlight ? nil : prefetch()
    }
}
