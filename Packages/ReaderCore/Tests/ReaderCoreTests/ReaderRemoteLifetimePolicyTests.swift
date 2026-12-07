import Foundation
import ReaderCore
import XCTest

final class ReaderRemoteLifetimePolicyTests: XCTestCase {
    func testStatusPollsKeepAnAuthenticatedSessionAwakePastTheLocalIdleLimit() {
        let policy = ReaderRemoteLifetimePolicy(scene: .active, hostingAllowed: true, isLocked: false)
        let weeks: TimeInterval = 21 * 24 * 60 * 60

        XCTAssertTrue(policy.keepsHostAlive)
        XCTAssertGreaterThan(
            policy.wakeRemaining(localKeepAwake: false, lastInteraction: 0, lastRemoteStatus: weeks - 5, now: weeks),
            0
        )
        XCTAssertEqual(
            policy.wakeRemaining(localKeepAwake: false, lastInteraction: 0, lastRemoteStatus: weeks - 30, now: weeks),
            0
        )
        XCTAssertEqual(
            policy.wakeRemaining(localKeepAwake: false, lastInteraction: 0, lastRemoteStatus: nil, now: weeks),
            0
        )
    }

    func testLocalWakeExpiresAfterTenMinutesWithoutARemote() {
        let policy = ReaderRemoteLifetimePolicy(scene: .active, hostingAllowed: true, isLocked: false)

        XCTAssertEqual(policy.wakeRemaining(localKeepAwake: true, lastInteraction: 10, lastRemoteStatus: nil, now: 609), 1)
        XCTAssertEqual(policy.wakeRemaining(localKeepAwake: true, lastInteraction: 10, lastRemoteStatus: nil, now: 610), 0)
        XCTAssertEqual(policy.wakeRemaining(localKeepAwake: false, lastInteraction: 10, lastRemoteStatus: nil, now: 10), 0)
    }

    func testInactivityKeepsTheHostAvailableButReleasesTheScreen() {
        let policy = ReaderRemoteLifetimePolicy(scene: .inactive, hostingAllowed: true, isLocked: false)

        XCTAssertTrue(policy.keepsHostAlive)
        XCTAssertEqual(policy.wakeRemaining(localKeepAwake: true, lastInteraction: 10, lastRemoteStatus: 10, now: 11), 0)
    }

    func testBackgroundAndPrivacyLockStopHostingAndReleaseTheScreen() {
        for policy in [
            ReaderRemoteLifetimePolicy(scene: .background, hostingAllowed: true, isLocked: false),
            ReaderRemoteLifetimePolicy(scene: .active, hostingAllowed: true, isLocked: true),
        ] {
            XCTAssertFalse(policy.keepsHostAlive)
            XCTAssertEqual(policy.wakeRemaining(localKeepAwake: true, lastInteraction: 10, lastRemoteStatus: 10, now: 11), 0)
        }
    }

    func testDisablingHostingEndsRemoteWakeWithoutAffectingLocalWake() {
        let policy = ReaderRemoteLifetimePolicy(scene: .active, hostingAllowed: false, isLocked: false)

        XCTAssertFalse(policy.keepsHostAlive)
        XCTAssertEqual(policy.wakeRemaining(localKeepAwake: false, lastInteraction: 10, lastRemoteStatus: 10, now: 11), 0)
        XCTAssertEqual(policy.wakeRemaining(localKeepAwake: true, lastInteraction: 10, lastRemoteStatus: 10, now: 609), 1)
    }

    func testReconnectWaitsForSavedHostWhenAnotherDeviceTakesItsBonjourName() {
        struct Service: Equatable {
            let hostID: String
            let bonjourName: String
        }
        let saved = Service(hostID: "paired-device", bonjourName: "Reader")
        let replacement = Service(hostID: "other-device", bonjourName: "Reader")
        let returned = Service(hostID: "paired-device", bonjourName: "Reader (2)")

        func reconnectTarget(in services: [Service]) -> Service? {
            ReaderRemoteLifetimePolicy.rediscoveredPeer(
                matching: saved, in: services, hostID: \.hostID, endpoint: \.bonjourName
            )
        }

        XCTAssertNil(reconnectTarget(in: [replacement]))
        XCTAssertEqual(reconnectTarget(in: [replacement, returned]), returned)
    }

    func testReconnectRestartsFailedDiscoveryAndWaitsForHost() {
        typealias Step = ReaderRemoteLifetimePolicy.ReconnectStep<String>

        XCTAssertEqual(Step(isBrowsing: false, rediscovered: nil), .startBrowsing)
        XCTAssertEqual(Step(isBrowsing: true, rediscovered: nil), .waitForHost)
        XCTAssertEqual(Step(isBrowsing: true, rediscovered: "saved host"), .connect("saved host"))
    }

    func testReconnectBackoffIncreasesUntilCappedAndCanStartFresh() {
        var backoff = ReaderRemoteLifetimePolicy.ReconnectBackoff()

        for seconds in [1, 2, 4, 8, 16, 30, 30] {
            XCTAssertEqual(backoff.nextDelay(), .seconds(seconds))
        }
        backoff = .init()
        XCTAssertEqual(backoff.nextDelay(), .seconds(1))
    }

    func testPairedDisconnectRetriesOnlyWithoutAFinalHostReason() {
        typealias Action = ReaderRemoteLifetimePolicy.PairedDisconnectAction

        XCTAssertEqual(Action(hostError: nil), .retry)
        XCTAssertEqual(Action(hostError: .pairingUnavailable), .waitForUser)
        XCTAssertEqual(Action(hostError: .pairingRejected), .waitForUser)
    }
}
