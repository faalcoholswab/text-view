import Foundation
import MonetizationKit
import XCTest

final class EntitlementPropertyTests: XCTestCase {
    func testRevocationMasksOnlyTheMatchingVerifiedTransaction() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for product in [ProProductID.lifetime, .annual] {
            for currentID in UInt64(1)...3 {
                for revokedID in UInt64(1)...3 {
                    for currentVerified in [false, true] {
                        for revocationVerified in [false, true] {
                            let expiration = product == .annual ? now.addingTimeInterval(60) : nil
                            let current = TransactionRecord(
                                productID: product.rawValue, transactionID: currentID, originalTransactionID: 1,
                                purchaseDate: now.addingTimeInterval(-10), expirationDate: expiration,
                                verification: currentVerified ? .verified : .unverified
                            )
                            let revoked = TransactionRecord(
                                productID: product.rawValue, transactionID: revokedID, originalTransactionID: 1,
                                purchaseDate: now.addingTimeInterval(-20), expirationDate: expiration,
                                revocationDate: now.addingTimeInterval(-15),
                                verification: revocationVerified ? .verified : .unverified
                            )
                            let inputs = EntitlementInputs(currentEntitlements: [current], revokedTransactions: [revoked])
                            let expected = currentVerified && !(revocationVerified && revokedID == currentID)
                            let actual = EntitlementResolver.resolve(inputs, now: now)
                            let label = "\(product) current=\(currentID)/\(currentVerified) revoked=\(revokedID)/\(revocationVerified)"
                            if case .pro(let grant) = actual {
                                XCTAssertTrue(expected, label)
                                XCTAssertEqual(grant.product, product, label)
                            } else {
                                XCTAssertFalse(expected, label)
                            }
                        }
                    }
                }
            }
        }
    }
}
