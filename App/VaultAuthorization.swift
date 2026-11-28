import Foundation

/// A single unlock session. The lock only guards the flag, so `revoke()` never waits on disk I/O.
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

    /// Admission is atomic: a relock before this point rejects the commit; a commit already
    /// admitted finishes on the caller's (off-main) executor instead of blocking the relock.
    func withAuthorization(_ commit: () throws -> Void) throws {
        try check()
        try commit()
    }
}
