/// Policy for displacing an in-flight comic decode, after cache hits and existing flights
/// have been resolved. Queueing more speculative work is never a reason to preempt.
public enum ComicDecodePreemption {
    public static func victim<Flight>(
        visibleDecodeQueued: Bool, freeSlots: Int, hasVisibleFlight: Bool,
        orphan: @autoclosure () -> Flight?, prefetch: @autoclosure () -> Flight?
    ) -> Flight? {
        guard visibleDecodeQueued, freeSlots <= 0 else { return nil }
        if let flight = orphan() { return flight }
        // Displace a wanted prefetch only if otherwise no visible decode could make progress.
        return hasVisibleFlight ? nil : prefetch()
    }
}
