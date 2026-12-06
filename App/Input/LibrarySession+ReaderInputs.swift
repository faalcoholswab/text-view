import Foundation

extension LibrarySession {
    // Fail closed in remote status: books absent from the public catalog may be in the vault or in transit.
    @MainActor
    func treatsAsSecretVault(bookID: UUID) -> Bool {
        !catalog.contains { $0.id == bookID }
    }
}
