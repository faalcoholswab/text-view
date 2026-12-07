@MainActor
public final class EPUBPositionRequest<Sample: Sendable> {
    private let deadline: ContinuousClock.Instant
    private let stream: AsyncStream<Sample>
    private let response: AsyncStream<Sample>.Continuation

    public init(startedAt: ContinuousClock.Instant = .now) {
        deadline = startedAt.advanced(by: .seconds(2))
        (stream, response) = AsyncStream.makeStream(of: Sample.self)
    }

    public func receive(_ sample: Sample?, at instant: ContinuousClock.Instant = .now) {
        if instant < deadline, let sample { response.yield(sample) }
        response.finish()
    }

    public func value() async -> Sample? {
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            response.finish()
        }
        defer { expiry.cancel() }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}
