import Foundation

public enum ImportCommitPolicy {
    public static func commit(
        replacing: Bool, duplicate: () async throws -> Book?,
        checkCancellation: () throws -> Void, persistJournal: () async throws -> Void,
        install: () async throws -> Book
    ) async throws -> (book: Book, reused: Bool) {
        if !replacing, let existing = try await duplicate() { return (existing, true) }
        try checkCancellation()
        try await persistJournal()
        return (try await install(), false)
    }
}
