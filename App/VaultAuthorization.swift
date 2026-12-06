import Foundation

final class VaultAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false

    func revoke() {
        lock.withLock { revoked = true }
    }

    func check() throws {
        let isRevoked = lock.withLock { revoked }
        guard !isRevoked else { throw LibraryOrganizationError.vaultLocked }
    }

    // Relock denies new commits but never waits for disk I/O from admitted ones.
    func withAuthorization(_ commit: () throws -> Void) throws {
        try check()
        try commit()
    }
}
