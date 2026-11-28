import Foundation
import ReaderCore

extension LibrarySession {
    static let annotationsDidChange = Notification.Name("TextView.libraryAnnotationsDidChange")

    func annotations(bookID: UUID? = nil, scope: LibraryOrganizer.Scope = .library) async throws -> [BookAnnotation] {
        let authorization = try requireAnnotationAuthorization(scope)
        let actor = try await store()
        let entries = try await actor.fetchAnnotations(bookID: bookID, scope: scope, authorization: authorization)
        try authorization?.check()
        try requireAnnotationScope(scope)
        return entries
    }

    func createAnnotation(_ annotation: BookAnnotation, scope: LibraryOrganizer.Scope = .library) async throws {
        let authorization = try requireAnnotationAuthorization(scope)
        let actor = try await store()
        try authorization?.check()
        try await actor.createAnnotation(annotation, scope: scope, authorization: authorization)
        notifyAnnotationChange()
    }

    func editAnnotation(
        _ annotation: BookAnnotation, note: String?, color: HighlightColor, scope: LibraryOrganizer.Scope = .library
    ) async throws {
        let authorization = try requireAnnotationAuthorization(scope)
        let actor = try await store()
        try authorization?.check()
        let text = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await actor.updateAnnotation(
            id: annotation.id, bookID: annotation.bookID, note: text?.isEmpty == false ? text : nil,
            color: color, scope: scope, authorization: authorization
        )
        notifyAnnotationChange()
    }

    func deleteAnnotation(_ annotation: BookAnnotation, scope: LibraryOrganizer.Scope = .library) async throws {
        let authorization = try requireAnnotationAuthorization(scope)
        let actor = try await store()
        try authorization?.check()
        try await actor.deleteAnnotation(
            id: annotation.id, bookID: annotation.bookID, scope: scope, authorization: authorization
        )
        notifyAnnotationChange()
    }

    func notifyAnnotationChange() {
        NotificationCenter.default.post(name: Self.annotationsDidChange, object: self)
    }

    private func requireAnnotationAuthorization(_ scope: LibraryOrganizer.Scope) throws -> VaultAuthorization? {
        guard scope == .vaultUnlocked else { return nil }
        guard let authorization = currentVaultAuthorization else { throw LibraryStoreError.bookNotFound }
        try authorization.check()
        return authorization
    }

    private func requireAnnotationScope(_ scope: LibraryOrganizer.Scope) throws {
        if scope == .vaultUnlocked && !isVaultUnlocked { throw LibraryStoreError.bookNotFound }
    }
}
