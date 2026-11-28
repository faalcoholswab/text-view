import Foundation

/// Thrown by a translate closure to stop the whole run (engine unavailable, unsupported
/// language) instead of retrying and splitting.
public struct TranslationAbort: Error, Equatable, Sendable {
    public let reason: String

    public init(_ reason: String) {
        self.reason = reason
    }
}

public struct TranslationBatchResult: Equatable, Sendable {
    public var translations: [TranslationSegment.ID: String] = [:]
    /// Segments that failed even when sent alone.
    public var failed: [TranslationSegment] = []

    public init(translations: [TranslationSegment.ID: String] = [:], failed: [TranslationSegment] = []) {
        self.translations = translations
        self.failed = failed
    }
}

/// Sends a batch through a model and enforces the `[n]` schema: a response that fails
/// validation (or a request that throws) is retried, then the batch is split in halves and
/// each half tried the same way, down to single segments.
public struct TranslationBatchExecutor: Sendable {
    public let attemptsPerBatch: Int

    public init(attemptsPerBatch: Int = 2) {
        self.attemptsPerBatch = max(1, attemptsPerBatch)
    }

    /// `translate` gets a batch and returns the raw model response for its `markedText`.
    /// Cancellation and `TranslationAbort` propagate; other errors count as failed attempts.
    public func run(
        _ batch: TranslationBatch, translate: @Sendable (TranslationBatch) async throws -> String
    ) async throws -> TranslationBatchResult {
        var result = TranslationBatchResult()
        var pending = [batch]
        while let next = pending.popLast() {
            try Task.checkCancellation()
            if let translations = try await attempt(next, translate: translate) {
                for (segment, text) in zip(next.segments, translations) { result.translations[segment.id] = text }
            } else if let (first, second) = next.halves() {
                // Popped last first: keep document order.
                pending.append(second)
                pending.append(first)
            } else {
                result.failed += next.segments
            }
        }
        return result
    }

    private func attempt(
        _ batch: TranslationBatch, translate: @Sendable (TranslationBatch) async throws -> String
    ) async throws -> [String]? {
        guard !batch.segments.isEmpty else { return [] }
        for _ in 0..<attemptsPerBatch {
            try Task.checkCancellation()
            let response: String
            do {
                response = try await translate(batch)
            } catch let error as TranslationAbort {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                continue
            }
            if case let .success(translations) = TranslationResponseParser.parse(response, expectedCount: batch.segments.count) {
                return translations
            }
        }
        return nil
    }
}
