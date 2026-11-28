import XCTest
import MonetizationKit

final class ProUIVisibilityTests: XCTestCase {
    func testProUIIsHiddenWhileRuntimeIsUndetermined() {
        XCTAssertFalse(RuntimeMode.undetermined.showsProUI(isFreePreviewEnabled: false))
    }

    func testProUIIsHiddenForSignatureSideloads() {
        let reasons: [SideloadReason] = [
            .simulator, .hostedContainer, .unsigned, .adHocSigned,
            .applicationIdentifierMismatch, .debuggable, .provisioningProfilePresent, .unreadableSignature,
        ]
        for reason in reasons {
            XCTAssertFalse(RuntimeMode.sideload(reason).showsProUI(isFreePreviewEnabled: false), "\(reason)")
        }
    }

    func testProUIRemainsVisibleForStoreBuildsAndAppTransactionFailures() {
        let modes: [RuntimeMode] = [
            .enforced, .sideload(.appTransactionUnverified),
            .sideload(.appTransactionMismatch), .sideload(.appTransactionUnavailable),
        ]
        for mode in modes {
            XCTAssertTrue(mode.showsProUI(isFreePreviewEnabled: false), "\(mode)")
            XCTAssertFalse(mode.isSideload, "\(mode)")
        }
    }

    func testActiveUnsignedFreePreviewKeepsProUIVisible() {
        XCTAssertTrue(RuntimeMode.sideload(.unsigned).showsProUI(isFreePreviewEnabled: true))
        XCTAssertFalse(RuntimeMode.sideload(.hostedContainer).showsProUI(isFreePreviewEnabled: true))
        XCTAssertFalse(RuntimeMode.undetermined.showsProUI(isFreePreviewEnabled: true))
    }
}
