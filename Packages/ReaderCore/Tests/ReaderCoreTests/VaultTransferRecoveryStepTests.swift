import ReaderCore
import XCTest

final class VaultTransferRecoveryStepTests: XCTestCase {
    func testAVaultBookWithAPublicCopyIsNotRetiredWhileThatCopyCouldHoldOtherContent() {
        func step(publicCopyMatches: Bool) -> VaultTransferRecoveryStep {
            VaultTransferRecoveryStep(
                inVault: true, fileExists: true, alternateExists: true, alternateDuplicatesFile: { publicCopyMatches }
            )
        }

        XCTAssertEqual(step(publicCopyMatches: false), .keepPending)
        XCTAssertEqual(step(publicCopyMatches: true), .removeExposedCopy)
    }
}
