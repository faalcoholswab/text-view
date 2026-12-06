import XCTest
@testable import MonetizationKit

final class EntitlementResolverTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86_400

    func lifetime(
        _ id: UInt64 = 1, ownership: TransactionRecord.Ownership = .purchased, revoked: Date? = nil,
        verification: TransactionRecord.Verification = .verified
    ) -> TransactionRecord {
        TransactionRecord(
            productID: ProProductID.lifetime.rawValue, transactionID: id, purchaseDate: now - 100 * day,
            revocationDate: revoked, ownership: ownership, verification: verification
        )
    }

    func annual(
        _ id: UInt64 = 10, expires: Date?, ownership: TransactionRecord.Ownership = .purchased, trial: Bool = false,
        revoked: Date? = nil, upgraded: Bool = false, verification: TransactionRecord.Verification = .verified
    ) -> TransactionRecord {
        TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: id, originalTransactionID: 9,
            purchaseDate: now - 10 * day, expirationDate: expires, revocationDate: revoked, ownership: ownership,
            isIntroductoryOffer: trial, isUpgraded: upgraded, verification: verification
        )
    }

    func status(
        _ state: SubscriptionStatusRecord.RenewalState, _ transaction: TransactionRecord, grace: Date? = nil,
        renews: Bool = true, renewalVerified: Bool = true
    ) -> SubscriptionStatusRecord {
        SubscriptionStatusRecord(
            state: state, transaction: transaction, renewalInfoVerified: renewalVerified,
            gracePeriodExpirationDate: grace, willAutoRenew: renews
        )
    }

    func resolve(_ inputs: EntitlementInputs) -> EntitlementStatus {
        EntitlementResolver.resolve(inputs, now: now)
    }

    func testNothingPurchasedIsFree() {
        XCTAssertEqual(resolve(EntitlementInputs()), .free(.neverPurchased))
    }

    func testVerifiedLifetimeIsPro() {
        XCTAssertEqual(
            resolve(EntitlementInputs(currentEntitlements: [lifetime()])),
            .pro(ProGrant(product: .lifetime, source: .lifetime, ownership: .purchased))
        )
    }

    func testUnverifiedTransactionsNeverGrant() {
        XCTAssertEqual(resolve(EntitlementInputs(currentEntitlements: [lifetime(verification: .unverified)])),
                       .free(.neverPurchased))
        let unverifiedAnnual = annual(expires: now + day, verification: .unverified)
        XCTAssertEqual(
            resolve(EntitlementInputs(
                currentEntitlements: [unverifiedAnnual],
                subscriptionStatuses: [SubscriptionStatusRecord(
                    state: .inGracePeriod, transaction: unverifiedAnnual, renewalInfoVerified: true,
                    gracePeriodExpirationDate: now + day
                )]
            )),
            .free(.neverPurchased)
        )
    }

    func testFamilySharedLifetimeIsProAndOwnPurchaseWins() {
        let shared = EntitlementInputs(currentEntitlements: [lifetime(ownership: .familyShared)])
        guard case let .pro(grant) = resolve(shared) else { return XCTFail("expected Pro") }
        XCTAssertTrue(grant.isFamilyShared)

        let both = EntitlementInputs(currentEntitlements: [lifetime(1, ownership: .familyShared), lifetime(2)])
        guard case let .pro(own) = resolve(both) else { return XCTFail("expected Pro") }
        XCTAssertEqual(own.ownership, .purchased)
    }

    func testRefundedAndRevokedLifetime() {
        let refundDate = now - day
        XCTAssertEqual(resolve(EntitlementInputs(revokedTransactions: [lifetime(revoked: refundDate)])),
                       .free(.refunded(refundDate)))
        XCTAssertEqual(
            resolve(EntitlementInputs(revokedTransactions: [lifetime(ownership: .familyShared, revoked: refundDate)])),
            .free(.revoked(refundDate))
        )
        XCTAssertEqual(
            resolve(EntitlementInputs(currentEntitlements: [lifetime()], revokedTransactions: [lifetime(revoked: refundDate)])),
            .free(.refunded(refundDate))
        )
    }

    func testRefundThenValidRepurchaseInTheSameChainIsPro() {
        let refundDate = now - 5 * day
        let refunded = annual(10, expires: now + 355 * day, revoked: refundDate)
        let repurchase = TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: 11, originalTransactionID: refunded.originalTransactionID,
            purchaseDate: now - day, expirationDate: now + 364 * day, verification: .verified
        )
        let inputs = EntitlementInputs(
            currentEntitlements: [repurchase], subscriptionStatuses: [status(.subscribed, repurchase)],
            revokedTransactions: [refunded]
        )
        guard case let .pro(grant) = resolve(inputs) else { return XCTFail("the repurchase must not inherit the refund") }
        XCTAssertEqual(grant.product, .annual)
        XCTAssertEqual(EntitlementResolver.reconciledRevocations(inputs.revokedTransactions, with: inputs), [])

        let lifetimeInputs = EntitlementInputs(currentEntitlements: [lifetime(2)], revokedTransactions: [lifetime(1, revoked: refundDate)])
        XCTAssertEqual(resolve(lifetimeInputs), .pro(ProGrant(product: .lifetime, source: .lifetime, ownership: .purchased)))
        XCTAssertEqual(EntitlementResolver.reconciledRevocations(lifetimeInputs.revokedTransactions, with: lifetimeInputs), [])
    }

    func testRevocationIsKeptUntilSupersededAndOnlyAffectsItsTransaction() {
        let refundDate = now - day
        let refunded = lifetime(revoked: refundDate)
        let alone = EntitlementInputs(revokedTransactions: [refunded, refunded])
        XCTAssertEqual(EntitlementResolver.reconciledRevocations(alone.revokedTransactions, with: alone), [refunded])
        let oldRenewal = annual(10, expires: now - 300 * day, revoked: refundDate)
        let current = annual(12, expires: now + 60 * day)
        XCTAssertEqual(
            resolve(EntitlementInputs(currentEntitlements: [current], revokedTransactions: [oldRenewal])),
            .pro(ProGrant(product: .annual, source: .annual, ownership: .purchased, expirationDate: now + 60 * day))
        )
        let unverified = lifetime(revoked: refundDate, verification: .unverified)
        XCTAssertEqual(EntitlementResolver.reconciledRevocations([unverified], with: EntitlementInputs()), [])
    }

    func testActiveAnnualAndTrial() {
        let renewal = now + 300 * day
        let paid = annual(expires: renewal)
        XCTAssertEqual(
            resolve(EntitlementInputs(currentEntitlements: [paid], subscriptionStatuses: [status(.subscribed, paid)])),
            .pro(ProGrant(product: .annual, source: .annual, ownership: .purchased, billing: .active,
                          expirationDate: renewal, willAutoRenew: true))
        )
        let trial = annual(expires: now + 14 * day, trial: true)
        guard case let .pro(grant) = resolve(EntitlementInputs(
            currentEntitlements: [trial], subscriptionStatuses: [status(.subscribed, trial, renews: false)]
        )) else { return XCTFail("expected Pro") }
        XCTAssertEqual(grant.source, .trial)
        XCTAssertEqual(grant.willAutoRenew, false)
    }

    func testGracePeriodAndBillingRetryStayPro() {
        let lapsed = annual(expires: now - day)
        let graceEnd = now + 6 * day
        let graceInputs = EntitlementInputs(
            currentEntitlements: [lapsed], subscriptionStatuses: [status(.inGracePeriod, lapsed, grace: graceEnd)]
        )
        var state = ProAccessState(runtime: .enforced, now: now)
        state.apply(.entitlementsLoaded(graceInputs, at: now))
        guard case let .pro(grace) = state.status else { return XCTFail("expected Pro in grace period") }
        XCTAssertEqual(grace.billing, .gracePeriod(until: graceEnd))
        XCTAssertEqual(state.cacheToPersist?.validUntil, graceEnd)

        guard case let .pro(retry) = resolve(EntitlementInputs(
            subscriptionStatuses: [status(.inBillingRetryPeriod, lapsed)]
        )) else { return XCTFail("expected Pro in billing retry") }
        XCTAssertEqual(retry.billing, .billingRetry)
    }

    func testGracePeriodThatEndedIsExpired() {
        let lapsed = annual(expires: now - 10 * day)
        let graceEnd = now - day
        XCTAssertEqual(
            resolve(EntitlementInputs(subscriptionStatuses: [status(.inGracePeriod, lapsed, grace: graceEnd)])),
            .free(.expired(graceEnd))
        )
    }

    func testUnverifiedRenewalInfoIsNotTrustedForGraceDates() {
        let lapsed = annual(expires: now - day)
        let inputs = EntitlementInputs(
            subscriptionStatuses: [status(.inGracePeriod, lapsed, grace: now - 2 * day, renewalVerified: false)]
        )
        var state = ProAccessState(runtime: .enforced, now: now)
        state.apply(.entitlementsLoaded(inputs, at: now))
        guard case let .pro(grant) = state.status else { return XCTFail("expected Pro") }
        XCTAssertEqual(grant.billing, .gracePeriod(until: nil))
        XCTAssertNil(grant.willAutoRenew)
        XCTAssertEqual(state.cacheToPersist?.validUntil, now + 59 * day)

        var undated = inputs
        undated.subscriptionStatuses[0].transaction.expirationDate = nil
        state.apply(.entitlementsLoaded(undated, at: now))
        XCTAssertTrue(state.isProActive)
        XCTAssertNil(state.cacheToPersist, "there is no verified date to cache")
    }

    func testExpiredAndRevokedAnnual() {
        let expiry = now - 3 * day
        let expired = annual(expires: expiry)
        XCTAssertEqual(resolve(EntitlementInputs(subscriptionStatuses: [status(.expired, expired)])),
                       .free(.expired(expiry)))
        XCTAssertEqual(resolve(EntitlementInputs(subscriptionStatuses: [status(.subscribed, expired)])),
                       .free(.expired(expiry)))
        let refunded = annual(expires: now + day, revoked: now - day)
        XCTAssertEqual(resolve(EntitlementInputs(subscriptionStatuses: [status(.revoked, refunded)])),
                       .free(.refunded(now - day)))
        let familyEnded = annual(expires: now + day, ownership: .familyShared, revoked: now - 2 * day)
        XCTAssertEqual(resolve(EntitlementInputs(subscriptionStatuses: [status(.subscribed, familyEnded)])),
                       .free(.revoked(now - 2 * day)))
    }

    func testUpgradedTransactionIsIgnored() {
        let upgraded = annual(expires: now + day, upgraded: true)
        XCTAssertEqual(resolve(EntitlementInputs(
            currentEntitlements: [upgraded], subscriptionStatuses: [status(.subscribed, upgraded)]
        )), .free(.neverPurchased))
    }

    func testActiveStatusWinsOverOtherStatuses() {
        let expired = annual(1, expires: now - day)
        let shared = annual(2, expires: now + 30 * day, ownership: .familyShared)
        let own = annual(3, expires: now + 30 * day)
        guard case let .pro(grant) = resolve(EntitlementInputs(subscriptionStatuses: [
            status(.expired, expired), status(.inBillingRetryPeriod, own), status(.subscribed, shared),
        ])) else { return XCTFail("expected Pro") }
        XCTAssertEqual(grant.billing, .active)
        XCTAssertEqual(grant.ownership, .familyShared)

        guard case let .pro(ownWins) = resolve(EntitlementInputs(subscriptionStatuses: [
            status(.subscribed, shared), status(.subscribed, own),
        ])) else { return XCTFail("expected Pro") }
        XCTAssertEqual(ownWins.ownership, .purchased)
    }

    func testCurrentRenewalStatusPreservesAutoRenewDecisionWhenOlderStatusAlsoArrives() {
        let previous = annual(10, expires: now - day)
        let expiration = now + 300 * day
        var renewal = annual(11, expires: expiration)
        renewal.purchaseDate = now - day
        let inputs = EntitlementInputs(currentEntitlements: [renewal], subscriptionStatuses: [
            status(.inBillingRetryPeriod, previous), status(.subscribed, renewal, renews: false),
        ])

        XCTAssertEqual(resolve(inputs), .pro(ProGrant(
            product: .annual, source: .annual, ownership: .purchased, billing: .active,
            expirationDate: expiration, willAutoRenew: false
        )))
    }

    func testEntitlementWithoutStatusStillCountsUntilExpiry() {
        let active = annual(expires: now + day)
        guard case let .pro(grant) = resolve(EntitlementInputs(currentEntitlements: [active])) else {
            return XCTFail("expected Pro")
        }
        XCTAssertEqual(grant.billing, .active)
        XCTAssertEqual(resolve(EntitlementInputs(currentEntitlements: [annual(expires: now - day)])),
                       .free(.expired(now - day)))
    }

    func testLifetimeBeatsExpiredSubscription() {
        let expired = annual(expires: now - day)
        guard case let .pro(grant) = resolve(EntitlementInputs(
            currentEntitlements: [lifetime()], subscriptionStatuses: [status(.expired, expired)]
        )) else { return XCTFail("expected Pro") }
        XCTAssertEqual(grant.source, .lifetime)
    }

    func testNextReevaluationDate() {
        let renewal = now + 5 * day
        let graceEnd = now + 2 * day
        let inputs = EntitlementInputs(
            currentEntitlements: [annual(expires: renewal)],
            subscriptionStatuses: [status(.inGracePeriod, annual(expires: now - day), grace: graceEnd)]
        )
        XCTAssertEqual(EntitlementResolver.nextReevaluationDate(inputs, now: now), graceEnd)
        XCTAssertNil(EntitlementResolver.nextReevaluationDate(EntitlementInputs(currentEntitlements: [lifetime()]), now: now))
    }
}
