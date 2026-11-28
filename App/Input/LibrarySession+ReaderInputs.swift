import Foundation

extension LibrarySession {
    /// Whether the open book must be treated as a secret vault book in remote status. A book
    /// that is not in the normal library (vault, mid-transfer, unknown) counts as one, so the
    /// status fails closed for readers that only know the book's id.
    @MainActor
    func treatsAsSecretVault(bookID: UUID) -> Bool {
        !catalog.contains { $0.id == bookID }
    }
}
