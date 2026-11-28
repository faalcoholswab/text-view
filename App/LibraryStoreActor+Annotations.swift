import Foundation
import ReaderCore
import SwiftData

extension LibraryStoreActor {
    func fetchAnnotations(
        bookID: UUID? = nil, scope: LibraryOrganizer.Scope = .library, authorization: VaultAuthorization? = nil
    ) throws -> [BookAnnotation] {
        try checkAnnotationAuthorization(scope, authorization: authorization)
        let books: [BookRecord]
        if let bookID {
            books = [try annotationBook(bookID, scope: scope)]
        } else {
            let secret = scope == .vaultUnlocked
            books = try modelContext.fetch(FetchDescriptor<BookRecord>(
                predicate: #Predicate { $0.isSecretVault == secret }
            ))
        }
        try checkAnnotationAuthorization(scope, authorization: authorization)
        return books.flatMap { book in book.annotations.compactMap { $0.snapshot(bookID: book.bookID) } }
    }

    func createAnnotation(
        _ annotation: BookAnnotation, scope: LibraryOrganizer.Scope, authorization: VaultAuthorization? = nil
    ) throws {
        try checkAnnotationAuthorization(scope, authorization: authorization)
        let book = try annotationBook(annotation.bookID, scope: scope)
        let id = annotation.id
        var descriptor = FetchDescriptor<AnnotationRecord>(predicate: #Predicate { $0.annotationID == id })
        descriptor.fetchLimit = 1
        guard try modelContext.fetch(descriptor).isEmpty else { throw AnnotationStoreError.duplicate }
        let record = AnnotationRecord(annotation)
        modelContext.insert(record)
        record.book = book
        try saveAnnotationChanges(scope: scope, authorization: authorization)
    }

    func updateAnnotation(
        id: UUID, bookID: UUID, note: String?, color: HighlightColor, scope: LibraryOrganizer.Scope,
        authorization: VaultAuthorization? = nil
    ) throws {
        try checkAnnotationAuthorization(scope, authorization: authorization)
        let book = try annotationBook(bookID, scope: scope)
        guard let record = book.annotations.first(where: { $0.annotationID == id }),
              var annotation = record.snapshot(bookID: bookID) else { throw AnnotationStoreError.missing }
        // Edit metadata only: an open editor can outlive a TXT encoding remap.
        annotation.noteText = note
        annotation.kind = note == nil ? .highlight : .note
        annotation.color = color
        annotation.updatedAt = Date()
        record.update(from: annotation)
        try saveAnnotationChanges(scope: scope, authorization: authorization)
    }

    func deleteAnnotation(
        id: UUID, bookID: UUID, scope: LibraryOrganizer.Scope, authorization: VaultAuthorization? = nil
    ) throws {
        try checkAnnotationAuthorization(scope, authorization: authorization)
        let book = try annotationBook(bookID, scope: scope)
        guard let record = book.annotations.first(where: { $0.annotationID == id }) else {
            throw AnnotationStoreError.missing
        }
        modelContext.delete(record)
        try saveAnnotationChanges(scope: scope, authorization: authorization)
    }

    private func checkAnnotationAuthorization(
        _ scope: LibraryOrganizer.Scope, authorization: VaultAuthorization?
    ) throws {
        guard scope == .vaultUnlocked else { return }
        guard let authorization else { throw LibraryOrganizationError.vaultLocked }
        try authorization.check()
    }

    private func annotationBook(_ id: UUID, scope: LibraryOrganizer.Scope) throws -> BookRecord {
        let secret = scope == .vaultUnlocked
        var descriptor = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.bookID == id && $0.isSecretVault == secret })
        descriptor.fetchLimit = 1
        guard let book = try modelContext.fetch(descriptor).first else { throw LibraryStoreError.bookNotFound }
        return book
    }

    private func saveAnnotationChanges(scope: LibraryOrganizer.Scope, authorization: VaultAuthorization?) throws {
        do {
            if scope == .vaultUnlocked {
                guard let authorization else { throw LibraryOrganizationError.vaultLocked }
                try authorization.withAuthorization { try modelContext.save() }
            } else {
                try modelContext.save()
            }
        } catch {
            modelContext.rollback()
            throw error
        }
    }
}

private enum AnnotationStoreError: Error {
    case duplicate, missing
}
