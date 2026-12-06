import Foundation

public struct TranslationAbort: Error, Equatable, Sendable {
    public let reason: String

    public init(_ reason: String) {
        self.reason = reason
    }
}

public struct TranslationBatchResult: Equatable, Sendable {
    public var translations: [TranslationSegment.ID: String] = [:]
    public var failed: [TranslationSegment] = []

    public init(translations: [TranslationSegment.ID: String] = [:], failed: [TranslationSegment] = []) {
        self.translations = translations
        self.failed = failed
    }
}

public struct TranslationBatchExecutor: Sendable {
    public let attemptsPerBatch: Int

    public init(attemptsPerBatch: Int = 2) {
        self.attemptsPerBatch = max(1, attemptsPerBatch)
    }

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
