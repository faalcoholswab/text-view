import Foundation
import XCTest
@testable import MonetizationKit

final class ProAccessStateTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86_400

    private var lifetimeInputs: EntitlementInputs {
        EntitlementInputs(currentEntitlements: [TransactionRecord(
            productID: ProProductID.lifetime.rawValue, transactionID: 1, purchaseDate: now - day, verification: .verified
        )])
    }

    private func annualInputs(expires: Date) -> EntitlementInputs {
        let transaction = TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: 2, purchaseDate: now - day, expirationDate: expires,
            verification: .verified
        )
        return EntitlementInputs(
            currentEntitlements: [transaction],
            subscriptionStatuses: [SubscriptionStatusRecord(state: .subscribed, transaction: transaction, renewalInfoVerified: true)]
        )
    }

    private func run(_ events: [ProAccessEvent], from state: ProAccessState = ProAccessState()) -> ProAccessState {
        events.reduce(state, ProAccessState.reduce)
    }

    func testUndeterminedRuntimeWithNoCacheIsUnknownButUnlocked() {
        let state = ProAccessState()
        XCTAssertEqual(state.status, .unknown)
        XCTAssertTrue(state.isProActive)
        XCTAssertFalse(state.isResolved)
    }

    func testSideloadUnlocksEverythingUnlessPreviewingFree() {
        var state = run([.runtimeResolved(.sideload(.hostedContainer))])
        XCTAssertEqual(state.status, .sideload(previewingFree: false))
        XCTAssertTrue(state.isProActive)
        XCTAssertTrue(ProFeature.allCases.allSatisfy(state.allows))
        XCTAssertTrue(state.isResolved)

        state.apply(.freePreviewChanged(true))
        XCTAssertTrue(state.isPreviewingFree)
        XCTAssertEqual(state.status, .sideload(previewingFree: true))
        XCTAssertFalse(state.isProActive)
        XCTAssertFalse(ProFeature.allCases.contains(where: state.allows))

        state.apply(.freePreviewChanged(false))
        XCTAssertTrue(state.isProActive)
    }

    func testSideloadIgnoresStoreKitAndNeverCaches() {
        let state = run([
            .runtimeResolved(.sideload(.unsigned)), .loadingStarted,
            .entitlementsLoaded(EntitlementInputs(), at: now),
        ])
        XCTAssertNil(state.inputs)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(state.isProActive)
        XCTAssertNil(state.cacheToPersist)
        XCTAssertNil(state.nextReevaluationDate)
    }

    func testFreePreviewNeverActsOnEnforcedBuilds() {
        let state = run([
            .freePreviewChanged(true), .runtimeResolved(.enforced), .entitlementsLoaded(lifetimeInputs, at: now),
        ])
        XCTAssertFalse(state.isPreviewingFree)
        XCTAssertTrue(state.isProActive)
    }

    func testEnforcedLoadingUsesCacheThenStoreKitAnswer() {
        var state = run([.runtimeResolved(.enforced), .cacheRestored(CachedAccess(isPro: true, validUntil: nil)), .loadingStarted])
        XCTAssertEqual(state.status, .loading)
        XCTAssertTrue(state.isProActive, "a cached lifetime keeps Pro while StoreKit loads")

        state.apply(.entitlementsLoaded(EntitlementInputs(), at: now))
        XCTAssertEqual(state.status, .free(.neverPurchased))
        XCTAssertFalse(state.isProActive, "StoreKit's answer overrides the cache")
        XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: false, validUntil: nil))
    }

    func testEnforcedWithoutCacheIsFreeWhileLoading() {
        let state = run([.runtimeResolved(.enforced), .loadingStarted])
        XCTAssertEqual(state.status, .loading)
        XCTAssertFalse(state.isProActive)
    }

    func testExpiredCacheDoesNotGrant() {
        let state = run([
            .clockAdvanced(now), .runtimeResolved(.enforced),
            .cacheRestored(CachedAccess(isPro: true, validUntil: now - day)), .loadingStarted,
        ])
        XCTAssertFalse(state.isProActive)
    }

    func testFailedFirstLoadIsUnknownAndFailedRefreshKeepsPro() {
        var state = run([.runtimeResolved(.enforced), .loadingStarted, .loadFailed(at: now)])
        XCTAssertEqual(state.phase, .failed)
        XCTAssertEqual(state.status, .unknown)
        XCTAssertFalse(state.isProActive)

        state.apply(.entitlementsLoaded(lifetimeInputs, at: now))
        state.apply(.loadingStarted)
        state.apply(.loadFailed(at: now + 1))
        XCTAssertEqual(state.phase, .loaded)
        XCTAssertTrue(state.isProActive)
    }

    func testClockAdvancingPastExpiryEndsSubscription() {
        let expiry = now + day
        var state = run([.runtimeResolved(.enforced), .entitlementsLoaded(annualInputs(expires: expiry), at: now)])
        XCTAssertTrue(state.isProActive)
        XCTAssertEqual(state.nextReevaluationDate, expiry)
        XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: true, validUntil: expiry, product: .annual))

        state.apply(.clockAdvanced(expiry + 1))
        XCTAssertEqual(state.status, .free(.expired(expiry)))
        XCTAssertFalse(state.isProActive)
        XCTAssertNil(state.nextReevaluationDate)
    }

    func testClockNeverRunsBackwards() {
        let state = run([.clockAdvanced(now), .clockAdvanced(now - day)])
        XCTAssertEqual(state.now, now)
    }

    func testLifetimeCacheHasNoExpiry() {
        let state = run([.runtimeResolved(.enforced), .entitlementsLoaded(lifetimeInputs, at: now)])
        XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: true, validUntil: nil, product: .lifetime))
    }

    func testUndeterminedRuntimeHonorsACachedFreeResult() {
        let state = run([.cacheRestored(CachedAccess(isPro: false, validUntil: nil)), .clockAdvanced(now)])
        XCTAssertEqual(state.runtime, .undetermined)
        XCTAssertFalse(state.isProActive)
        XCTAssertFalse(ProFeature.allCases.contains(where: state.allows))
        XCTAssertNil(state.cacheToPersist)

        let enforced = ProAccessState.reduce(state, .runtimeResolved(.enforced))
        XCTAssertFalse(enforced.isProActive)
        let sideload = ProAccessState.reduce(state, .runtimeResolved(.sideload(.provisioningProfilePresent)))
        XCTAssertTrue(sideload.isProActive)
    }

    private func billingRetryInputs() -> EntitlementInputs {
        let lapsed = TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: 7, purchaseDate: now - 400 * day,
            expirationDate: now - day, verification: .verified
        )
        return EntitlementInputs(subscriptionStatuses: [
            SubscriptionStatusRecord(state: .inBillingRetryPeriod, transaction: lapsed, renewalInfoVerified: true)
        ])
    }

    func testFailedStatusLookupKeepsBillingRetryOnlyThroughItsVerifiedDeadline() throws {
        var state = run([.runtimeResolved(.enforced), .entitlementsLoaded(billingRetryInputs(), at: now)])
        XCTAssertTrue(state.isProActive)
        let deadline = now + 59 * day
        let cache = try XCTUnwrap(state.cacheToPersist)
        XCTAssertEqual(cache, CachedAccess(isPro: true, validUntil: deadline, product: .annual))
        state.apply(.cacheRestored(cache))

        state.apply(.entitlementsLoaded(EntitlementInputs(subscriptionStatusLookupFailed: true), at: now + 60))
        XCTAssertTrue(state.isProActive, "a failed status request is not an empty answer")
        XCTAssertEqual(state.inputs?.subscriptionStatuses, billingRetryInputs().subscriptionStatuses)
        XCTAssertEqual(state.cacheToPersist, cache)
        XCTAssertEqual(state.nextReevaluationDate, deadline)

        let empty = ProAccessState.reduce(state, .entitlementsLoaded(EntitlementInputs(), at: now + 120))
        XCTAssertFalse(empty.isProActive)

        state.apply(.clockAdvanced(deadline))
        XCTAssertFalse(state.isProActive)
        let failed = EntitlementInputs(subscriptionStatusLookupFailed: true)
        state.apply(.entitlementsLoaded(failed, at: deadline + day))
        XCTAssertFalse(state.isProActive)
        let relaunched = run([.entitlementsLoaded(failed, at: deadline)], from: ProAccessState(
            runtime: .enforced, cachedAccess: cache, now: deadline
        ))
        XCTAssertFalse(relaunched.isProActive)
        XCTAssertFalse(CachedAccess(isPro: true, validUntil: nil, product: .annual).grantsPro(at: now))

        state.apply(.entitlementsLoaded(billingRetryInputs(), at: deadline + day))
        XCTAssertTrue(state.isProActive, "a fresh verified status still grants while StoreKit reports billing retry")
        XCTAssertEqual(state.cacheToPersist, cache, "a fresh read does not move the deadline either")
        state.apply(.clockAdvanced(deadline + day + 1))
        XCTAssertEqual(state.status, .free(.expired(deadline)))
        state.apply(.loadFailed(at: deadline + 2 * day))
        XCTAssertFalse(state.isProActive)
    }

    func testRefreshAfterTheBillingRetryDeadlineExpiresOnceClockAdvancesWithoutFreshConfirmation() throws {
        let deadline = now + 59 * day
        var state = run([.enforcementEstablished(billingRetryInputs(), at: now)])
        let fire = try XCTUnwrap(state.nextReevaluationDate)
        XCTAssertEqual(fire, deadline)

        state.apply(.clockAdvanced(fire + 1))
        XCTAssertEqual(state.status, .free(.expired(deadline)))
        state.apply(.loadingStarted)
        state.apply(.entitlementsLoaded(billingRetryInputs(), at: fire + 1))
        XCTAssertTrue(state.isProActive)
        XCTAssertNil(state.nextReevaluationDate)
        state.apply(.clockAdvanced(fire + 2))
        XCTAssertEqual(state.status, .free(.expired(deadline)))
        XCTAssertFalse(state.isProActive)
    }

    func testBillingRetryReceivedOnceExpiresAtItsDeadlineWithoutAFailedLookup() {
        let deadline = now + 59 * day
        var state = run([.runtimeResolved(.enforced), .entitlementsLoaded(billingRetryInputs(), at: now)])
        XCTAssertTrue(state.isProActive)
        XCTAssertEqual(state.nextReevaluationDate, deadline)

        state.apply(.clockAdvanced(deadline - 1))
        XCTAssertTrue(state.isProActive)
        XCTAssertEqual(state.nextReevaluationDate, deadline)

        state.apply(.clockAdvanced(deadline))
        XCTAssertEqual(state.status, .free(.expired(deadline)))
        XCTAssertFalse(state.isProActive)
        XCTAssertNil(state.nextReevaluationDate)
        XCTAssertFalse(ProAccessState.reduce(state, .clockAdvanced(deadline + day)).isProActive)
    }

    func testRetainedAndRelaunchedStatesWithoutFreshEvidenceAgreeAfterTheBillingRetryDeadline() {
        let deadline = now + 59 * day
        let hour: TimeInterval = 3_600
        let retry = billingRetryInputs()
        var revoked = retry.subscriptionStatuses[0].transaction
        revoked.revocationDate = now
        let failed = EntitlementInputs(subscriptionStatusLookupFailed: true)
        let retryCache = CachedAccess(isPro: true, validUntil: deadline, product: .annual)
        let steps: [(name: String, event: (Date) -> ProAccessEvent)] = [
            ("fresh", { .entitlementsLoaded(retry, at: $0) }),
            ("failedLookup", { .entitlementsLoaded(failed, at: $0) }),
            ("loadFailed", { .loadFailed(at: $0) }),
            ("clock", { .clockAdvanced($0) }),
            ("cacheRestore", { _ in .cacheRestored(retryCache) }),
            ("revoke", { _ in .transactionRevoked(revoked) }),
        ]
        func persisting(_ state: ProAccessState, _ event: ProAccessEvent) -> ProAccessState {
            var next = ProAccessState.reduce(state, event)
            if let cache = next.cacheToPersist, cache != next.cachedAccess { next.apply(.cacheRestored(cache)) }
            return next
        }
        var sequences: [[Int]] = []
        var frontier: [[Int]] = [[]]
        for _ in 1...4 {
            frontier = frontier.flatMap { prefix in steps.indices.map { prefix + [$0] } }
            sequences += frontier
        }
        for start in [now, deadline - 4 * hour, deadline + day] {
            for sequence in sequences {
                var retained = ProAccessState(runtime: .enforced, now: start)
                var last = start
                for (offset, index) in sequence.enumerated() {
                    last = start + Double(offset) * hour
                    retained = persisting(retained, steps[index].event(last))
                }
                for final in [deadline, deadline + 2 * day] where final > last {
                    let label = "\(sequence.map { steps[$0].name }) from \(start) checked at \(final)"
                    let advanced = persisting(retained, .clockAdvanced(final))
                    let relaunched = ProAccessState(runtime: .enforced, cachedAccess: advanced.cachedAccess, now: final)
                    XCTAssertFalse(advanced.isProActive, label)
                    XCTAssertEqual(advanced.isProActive, relaunched.isProActive, label)
                    let trailingEvents: [ProAccessEvent] = [
                        .loadFailed(at: final), .entitlementsLoaded(failed, at: final),
                    ]
                    for trailing in trailingEvents {
                        XCTAssertFalse(persisting(advanced, trailing).isProActive, label)
                        XCTAssertFalse(persisting(relaunched, trailing).isProActive, label)
                    }
                }
            }
        }
    }

    func testVerifiedRenewalReplacesBillingRetryCacheEvenWhenStatusRefreshFails() throws {
        let retry = billingRetryInputs()
        let old = retry.subscriptionStatuses[0].transaction
        let oldDeadline = now + 59 * day
        let expiry = now + 365 * day
        let renewal = TransactionRecord(
            productID: old.productID, transactionID: 8, originalTransactionID: old.originalTransactionID,
            purchaseDate: now, expirationDate: expiry, verification: .verified
        )
        var state = run([.enforcementEstablished(retry, at: now)])
        XCTAssertEqual(state.cacheToPersist?.validUntil, oldDeadline)
        state.apply(.cacheRestored(state.cacheToPersist))
        state.apply(.transactionDelivered(renewal, at: now))
        let renewedCache = try XCTUnwrap(state.cacheToPersist)
        XCTAssertEqual(renewedCache, CachedAccess(isPro: true, validUntil: expiry, product: .annual))
        state.apply(.cacheRestored(renewedCache))

        let failed = EntitlementInputs(subscriptionStatusLookupFailed: true)
        state.apply(.entitlementsLoaded(failed, at: now + 60))
        XCTAssertEqual(state.cacheToPersist, renewedCache)

        var unverified = renewal
        unverified.verification = .unverified
        let partial = EntitlementInputs(currentEntitlements: [unverified], subscriptionStatusLookupFailed: true)
        state.apply(.entitlementsLoaded(partial, at: now + 120))
        guard case let .pro(grant) = state.status else { return XCTFail("expected the paid renewal") }
        XCTAssertEqual(grant.billing, .active)
        XCTAssertEqual(state.cacheToPersist, renewedCache)

        var revoked = renewal
        revoked.revocationDate = oldDeadline
        let revocation = EntitlementInputs(currentEntitlements: [revoked], subscriptionStatusLookupFailed: true)
        let afterRevocation = ProAccessState.reduce(state, .entitlementsLoaded(revocation, at: oldDeadline))
        XCTAssertFalse(afterRevocation.isProActive)
        XCTAssertEqual(afterRevocation.cacheToPersist, CachedAccess(isPro: false, validUntil: nil))

        let relaunched = run([.entitlementsLoaded(failed, at: oldDeadline)], from: ProAccessState(
            runtime: .enforced, cachedAccess: renewedCache, now: oldDeadline
        ))
        XCTAssertTrue(relaunched.isProActive)
        XCTAssertFalse(ProAccessState.reduce(relaunched, .clockAdvanced(expiry)).isProActive)
    }

    func testFailedFirstStatusLookupFallsBackToTheCacheAndNeverStoresFree() {
        let failed = EntitlementInputs(subscriptionStatusLookupFailed: true)
        let cachedPro = run([
            .clockAdvanced(now), .runtimeResolved(.enforced), .cacheRestored(CachedAccess(isPro: true, validUntil: nil)),
            .entitlementsLoaded(failed, at: now),
        ])
        XCTAssertEqual(cachedPro.status, .unknown)
        XCTAssertTrue(cachedPro.isProActive)
        XCTAssertNil(cachedPro.cacheToPersist, "a non-answer must not overwrite the cached Pro")

        let annual = annualInputs(expires: now + day)
        let entitled = run([.runtimeResolved(.enforced), .entitlementsLoaded(
            EntitlementInputs(currentEntitlements: annual.currentEntitlements, subscriptionStatusLookupFailed: true), at: now
        )])
        XCTAssertTrue(entitled.isProActive)
    }

    func testVerifiedRefundVoidsTheCachedGrantDespiteAFailedLookupOfAnotherProduct() {
        let refundDate = now - day
        let refunded = TransactionRecord(
            productID: ProProductID.lifetime.rawValue, transactionID: 1, purchaseDate: now - 30 * day,
            revocationDate: refundDate, verification: .verified
        )
        let read = EntitlementInputs(subscriptionStatusLookupFailed: true, revokedTransactions: [refunded])
        for cache in [CachedAccess(isPro: true, validUntil: nil, product: .lifetime), CachedAccess(isPro: true, validUntil: nil)] {
            let state = run([
                .clockAdvanced(now), .runtimeResolved(.enforced), .cacheRestored(cache), .entitlementsLoaded(read, at: now),
            ])
            XCTAssertEqual(state.status, .free(.refunded(refundDate)))
            XCTAssertFalse(state.isProActive, "the annual-status failure must not resurrect the refunded lifetime")
            XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: false, validUntil: nil))
        }
        let other = run([
            .clockAdvanced(now), .runtimeResolved(.enforced), .cacheRestored(CachedAccess(isPro: true, validUntil: now + day, product: .annual)),
            .entitlementsLoaded(read, at: now),
        ])
        XCTAssertTrue(other.isProActive)
        XCTAssertNil(other.cacheToPersist)
    }

    func testSnapshotOfARevokedTransactionNeverGrants() {
        let stale = TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: 10, purchaseDate: now - 30 * day,
            expirationDate: now + 300 * day, verification: .verified
        )
        var revoked = stale
        revoked.revocationDate = now - day
        let inputs = EntitlementInputs(
            currentEntitlements: [stale],
            subscriptionStatuses: [SubscriptionStatusRecord(state: .revoked, transaction: revoked, renewalInfoVerified: true)]
        )
        let state = run([.runtimeResolved(.enforced), .entitlementsLoaded(inputs, at: now)])
        XCTAssertEqual(state.status, .free(.refunded(now - day)))
        XCTAssertFalse(state.isProActive)

        let newer = TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: 11, purchaseDate: now - day,
            expirationDate: now + 364 * day, verification: .verified
        )
        var repurchased = inputs
        repurchased.currentEntitlements.append(newer)
        XCTAssertTrue(run([.runtimeResolved(.enforced), .entitlementsLoaded(repurchased, at: now)]).isProActive)

        let dateless = EntitlementInputs(
            currentEntitlements: [stale],
            subscriptionStatuses: [SubscriptionStatusRecord(state: .revoked, transaction: stale, renewalInfoVerified: true)]
        )
        let undated = run([
            .runtimeResolved(.enforced), .cacheRestored(CachedAccess(isPro: true, validUntil: now + day, product: .annual)),
            .entitlementsLoaded(dateless, at: now),
        ])
        XCTAssertEqual(undated.status, .free(.refunded(stale.purchaseDate)))
        XCTAssertFalse(undated.isProActive)
        XCTAssertEqual(undated.cacheToPersist, CachedAccess(isPro: false, validUntil: nil))
        var undatedRepurchase = dateless
        undatedRepurchase.currentEntitlements.append(newer)
        XCTAssertTrue(run([.runtimeResolved(.enforced), .entitlementsLoaded(undatedRepurchase, at: now)]).isProActive)
    }

    func testFailedLookupDisplaysUnknownWhateverTheCache() {
        let failed = EntitlementInputs(subscriptionStatusLookupFailed: true)
        let noCache = run([.runtimeResolved(.enforced), .entitlementsLoaded(failed, at: now)])
        XCTAssertEqual(noCache.status, .unknown, "not \"never purchased\"")
        XCTAssertFalse(noCache.isProActive)
        XCTAssertNil(noCache.cacheToPersist)

        let cachedFree = run([
            .runtimeResolved(.enforced), .cacheRestored(CachedAccess(isPro: false, validUntil: nil)), .entitlementsLoaded(failed, at: now),
        ])
        XCTAssertEqual(cachedFree.status, .unknown)
        XCTAssertFalse(cachedFree.isProActive)

        let definitive = run([.runtimeResolved(.enforced), .entitlementsLoaded(EntitlementInputs(), at: now)])
        XCTAssertEqual(definitive.status, .free(.neverPurchased))
        let sideload = run([
            .runtimeResolved(.sideload(.unsigned)), .freePreviewChanged(true), .cacheRestored(CachedAccess(isPro: true, validUntil: nil)),
        ])
        XCTAssertFalse(sideload.isProActive)
    }

    func testManageSubscriptionIsIndependentOfTheWinningGrant() {
        let annual = annualInputs(expires: now + 300 * day)
        var both = annual
        both.currentEntitlements += lifetimeInputs.currentEntitlements
        let state = run([.runtimeResolved(.enforced), .entitlementsLoaded(both, at: now)])
        guard case let .pro(grant) = state.status else { return XCTFail("expected Pro") }
        XCTAssertEqual(grant.product, .lifetime)
        XCTAssertTrue(state.hasManageableSubscription, "the annual pass still renews alongside lifetime")

        XCTAssertFalse(run([.runtimeResolved(.enforced), .entitlementsLoaded(lifetimeInputs, at: now)]).hasManageableSubscription)
        XCTAssertTrue(run([.runtimeResolved(.enforced), .entitlementsLoaded(billingRetryInputs(), at: now)]).hasManageableSubscription)
        XCTAssertFalse(run([.runtimeResolved(.sideload(.unsigned))]).hasManageableSubscription)

        var shared = annual
        shared.currentEntitlements[0].ownership = .familyShared
        shared.subscriptionStatuses[0].transaction.ownership = .familyShared
        XCTAssertFalse(run([.runtimeResolved(.enforced), .entitlementsLoaded(shared, at: now)]).hasManageableSubscription)
    }

    func testEnforcementIsPublishedTogetherWithItsFirstDecision() {
        let unconfirmed = run([.clockAdvanced(now), .runtimeResolved(.sideload(.appTransactionUnavailable))])
        XCTAssertFalse(unconfirmed.isProActive)

        let paying = ProAccessState.reduce(unconfirmed, .enforcementEstablished(lifetimeInputs, at: now))
        XCTAssertEqual(paying.runtime, .enforced)
        XCTAssertEqual(paying.phase, .loaded)
        XCTAssertEqual(paying.status, .pro(ProGrant(product: .lifetime, source: .lifetime, ownership: .purchased)))
        XCTAssertTrue(paying.isProActive)
        XCTAssertEqual(paying.cacheToPersist, CachedAccess(isPro: true, validUntil: nil, product: .lifetime))

        let free = ProAccessState.reduce(unconfirmed, .enforcementEstablished(EntitlementInputs(), at: now))
        XCTAssertEqual(free.status, .free(.neverPurchased))
        XCTAssertFalse(free.isProActive)

        let stepwise = run([.runtimeResolved(.enforced), .entitlementsLoaded(lifetimeInputs, at: now)], from: unconfirmed)
        XCTAssertEqual(stepwise, paying)
    }

    func testUnconfirmedStoreOnlyHonorsAValidUnvoidedCache() throws {
        let legacyMode = Data(#"{"sideload":{"_0":"appTransactionUnavailable"}}"#.utf8)
        let unconfirmed = try JSONDecoder().decode(RuntimeMode.self, from: legacyMode)
        let resolve = ProAccessEvent.runtimeResolved(unconfirmed)
        let deadline = now + day
        let annual = CachedAccess(isPro: true, validUntil: deadline, product: .annual)
        var state = ProAccessState(cachedAccess: annual, now: now)
        XCTAssertTrue(state.isProActive, "the valid cache applies even before the probe answers")
        state.apply(resolve)
        XCTAssertTrue(state.allows(.extendedFormats))
        XCTAssertFalse(state.isPreviewingFree)
        XCTAssertEqual(state.status, .unknown)
        XCTAssertEqual(state.nextReevaluationDate, deadline)
        state.apply(.clockAdvanced(deadline))
        XCTAssertFalse(state.allows(.extendedFormats))

        state.apply(.cacheRestored(CachedAccess(isPro: false, validUntil: nil)))
        XCTAssertFalse(state.isProActive)
        state.apply(.cacheRestored(nil))
        XCTAssertFalse(state.isProActive)
        state.apply(.cacheRestored(CachedAccess(isPro: true, validUntil: nil, product: .lifetime)))
        XCTAssertTrue(state.isProActive)
        var refund = lifetimeInputs.currentEntitlements[0]
        refund.revocationDate = now
        state.apply(.transactionRevoked(refund))
        XCTAssertFalse(state.isProActive)
        XCTAssertNil(state.cacheToPersist)
    }

    func testVerifiedDeliveryProducesCacheWithoutWaitingForAnEntitlementRead() {
        var state = run([.enforcementEstablished(EntitlementInputs(), at: now)])
        let transaction = lifetimeInputs.currentEntitlements[0]
        var unverified = transaction
        unverified.verification = .unverified
        state.apply(.transactionDelivered(unverified, at: now))
        XCTAssertFalse(state.isProActive)

        state.apply(.transactionDelivered(transaction, at: now))
        XCTAssertTrue(state.isProActive)
        XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: true, validUntil: nil, product: .lifetime))
        state.apply(.cacheRestored(state.cacheToPersist))

        var refund = transaction
        refund.revocationDate = now
        state.apply(.transactionDelivered(refund, at: now))
        XCTAssertFalse(state.isProActive)
        XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: false, validUntil: nil))
    }

    func testRefundReceivedDuringAReadSurvivesTheOlderReadResult() {
        let refund = TransactionRecord(
            productID: ProProductID.lifetime.rawValue, transactionID: 1, purchaseDate: now - day,
            revocationDate: now, verification: .verified
        )
        let olderRead = lifetimeInputs

        let establishing = run([
            .runtimeResolved(.sideload(.appTransactionUnavailable)), .transactionRevoked(refund),
            .enforcementEstablished(olderRead, at: now),
        ])
        XCTAssertEqual(establishing.status, .free(.refunded(now)))
        XCTAssertFalse(establishing.isProActive)
        XCTAssertEqual(establishing.revocations, [refund])

        var enforced = run([.runtimeResolved(.enforced), .entitlementsLoaded(lifetimeInputs, at: now)])
        XCTAssertTrue(enforced.isProActive)
        enforced.apply(.transactionRevoked(refund))
        XCTAssertFalse(enforced.isProActive, "a live refund applies at once")
        enforced.apply(.entitlementsLoaded(olderRead, at: now + 1))
        XCTAssertFalse(enforced.isProActive, "an older read never drops newer evidence")
        XCTAssertEqual(enforced.inputs?.revokedTransactions, [refund])
        XCTAssertEqual(enforced.cacheToPersist, CachedAccess(isPro: false, validUntil: nil))

        let repurchase = TransactionRecord(
            productID: ProProductID.lifetime.rawValue, transactionID: 2, purchaseDate: now + 2, verification: .verified
        )
        enforced.apply(.entitlementsLoaded(EntitlementInputs(currentEntitlements: [repurchase]), at: now + 3))
        XCTAssertTrue(enforced.isProActive)
        XCTAssertEqual(enforced.revocations, [])

        let ignored = run([
            .transactionRevoked(TransactionRecord(
                productID: ProProductID.lifetime.rawValue, transactionID: 3, purchaseDate: now, verification: .verified
            )),
            .transactionRevoked(TransactionRecord(
                productID: ProProductID.lifetime.rawValue, transactionID: 4, purchaseDate: now, revocationDate: now, verification: .unverified
            )),
        ])
        XCTAssertEqual(ignored.revocations, [])
    }

    func testRevocationEvidenceFromAnyReadSourceOutlivesALaterStaleSnapshot() {
        let annualStale = TransactionRecord(
            productID: ProProductID.annual.rawValue, transactionID: 20, purchaseDate: now - 30 * day,
            expirationDate: now + 300 * day, verification: .verified
        )
        var lifetimeRevoked = TransactionRecord(
            productID: ProProductID.lifetime.rawValue, transactionID: 21, purchaseDate: now - 30 * day, verification: .verified
        )
        let lifetimeStale = lifetimeRevoked
        lifetimeRevoked.revocationDate = now - day

        let cases: [(name: String, evidence: EntitlementInputs, stale: EntitlementInputs, product: ProProductID)] = [
            ("undated .revoked status",
             EntitlementInputs(subscriptionStatuses: [
                SubscriptionStatusRecord(state: .revoked, transaction: annualStale, renewalInfoVerified: true)
             ]),
             EntitlementInputs(currentEntitlements: [annualStale]), .annual),
            ("entitlement record with revocationDate",
             EntitlementInputs(currentEntitlements: [lifetimeRevoked]),
             EntitlementInputs(currentEntitlements: [lifetimeStale]), .lifetime),
        ]
        for testCase in cases {
            var state = run([
                .clockAdvanced(now), .runtimeResolved(.enforced),
                .cacheRestored(CachedAccess(
                    isPro: true, validUntil: testCase.stale.currentEntitlements[0].expirationDate, product: testCase.product
                )),
                .entitlementsLoaded(testCase.evidence, at: now),
            ])
            XCTAssertFalse(state.isProActive, testCase.name)
            XCTAssertEqual(state.revocations.map(\.transactionID), [testCase.stale.currentEntitlements[0].transactionID], testCase.name)

            state.apply(.cacheRestored(state.cacheToPersist))
            state.apply(.entitlementsLoaded(testCase.stale, at: now + 60))
            XCTAssertFalse(state.isProActive, "\(testCase.name): the stale snapshot must not regrant")
            guard case .free = state.status else { return XCTFail("\(testCase.name): expected Free, got \(state.status)") }
            XCTAssertEqual(state.cacheToPersist, CachedAccess(isPro: false, validUntil: nil), testCase.name)

            var repurchase = testCase.stale.currentEntitlements[0]
            repurchase.transactionID = 99
            repurchase.purchaseDate = now
            var newer = testCase.stale
            newer.currentEntitlements.append(repurchase)
            state.apply(.entitlementsLoaded(newer, at: now + 120))
            XCTAssertTrue(state.isProActive, "\(testCase.name): a newer purchase grants")
            XCTAssertEqual(state.revocations, [], testCase.name)
        }
    }

    func testReaderSessionFeaturesExcludeNewActions() {
        let newActions: [ProFeature] = [
            .extendedFormats, .openInPlace, .pdfOCRReflow, .encodingConversion, .annotations, .unlimitedOrganization,
            .autoSeries, .secretVault, .iCloudSync, .unlimitedRemoteServers, .remoteZipStreaming, .wifiDownload,
            .ecosystem, .onDeviceAI,
        ]
        XCTAssertTrue(ProFeature.readerSessionFeatures.isDisjoint(with: newActions))
        XCTAssertEqual(Set(ProFeature.allCases), ProFeature.readerSessionFeatures.union(newActions))
    }

    func testSwitchingToSideloadDropsInputs() {
        let state = run([
            .runtimeResolved(.enforced), .entitlementsLoaded(EntitlementInputs(), at: now),
            .runtimeResolved(.sideload(.provisioningProfilePresent)),
        ])
        XCTAssertNil(state.inputs)
        XCTAssertTrue(state.isProActive)
    }
}

final class RuntimeModeResolverTests: XCTestCase {
    private static let bundle = "com.local.textview"

    private func signed(
        _ applicationID: String? = "ABCDE12345.com.local.textview", team: String? = "ABCDE12345", debuggable: Bool = false
    ) -> RuntimeSignatureFacts.Signature {
        .distribution(.init(applicationIdentifier: applicationID, teamIdentifier: team, getTaskAllow: debuggable))
    }

    private func facts(
        simulator: Bool = false, hosted: Bool = false, signature: RuntimeSignatureFacts.Signature? = nil,
        bundleID: String? = RuntimeModeResolverTests.bundle, profile: Bool = false,
        appTransaction: AppTransactionEvidence = .verified(environment: .production, bundleID: RuntimeModeResolverTests.bundle)
    ) -> RuntimeSignatureFacts {
        RuntimeSignatureFacts(
            isSimulator: simulator, isHostedProcess: hosted, signature: signature ?? signed(), bundleIdentifier: bundleID,
            hasEmbeddedProvisioningProfile: profile, appTransaction: appTransaction
        )
    }

    func testOnlyAppStoreAndTestFlightBuildsAreEnforced() {
        XCTAssertNil(RuntimeModeResolver.signatureVerdict(facts(appTransaction: .notChecked)))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts()), .enforced)
        XCTAssertEqual(
            RuntimeModeResolver.resolve(facts(appTransaction: .verified(environment: .sandbox, bundleID: Self.bundle))),
            .enforced, "TestFlight"
        )
    }

    func testSignatureLevelSideloadsRemainSideloads() {
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(simulator: true)), .sideload(.simulator))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(hosted: true)), .sideload(.hostedContainer))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: .unsigned)), .sideload(.unsigned))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: .adHocOrLinker)), .sideload(.adHocSigned))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: .foreignSlice)), .sideload(.hostedContainer))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: .unreadable)), .sideload(.unreadableSignature))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(profile: true)), .sideload(.provisioningProfilePresent))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: signed(debuggable: true))), .sideload(.debuggable))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(bundleID: "com.other.app")), .sideload(.applicationIdentifierMismatch))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(bundleID: nil)), .sideload(.applicationIdentifierMismatch))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: signed(nil))), .sideload(.applicationIdentifierMismatch))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(signature: signed(team: nil))), .sideload(.applicationIdentifierMismatch))
        XCTAssertEqual(
            RuntimeModeResolver.resolve(facts(signature: signed("ABCDE12345.com.local.*"))), .sideload(.applicationIdentifierMismatch),
            "a wildcard identifier is not distribution evidence"
        )
        XCTAssertEqual(
            RuntimeModeResolver.resolve(facts(signature: signed("ZZZZZ99999.com.local.textview"))), .sideload(.applicationIdentifierMismatch),
            "the prefix must be the signing team"
        )
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(hosted: true, profile: false)), .sideload(.hostedContainer))
        XCTAssertTrue(RuntimeMode.sideload(.unsigned).isSideload)
        XCTAssertFalse(RuntimeMode.undetermined.isSideload)
        XCTAssertFalse(RuntimeMode.undetermined.isEnforced)
    }

    func testAppTransactionMustPositivelyConfirmTheBuild() {
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(appTransaction: .notChecked)), .sideload(.appTransactionUnavailable))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(appTransaction: .unavailable)), .sideload(.appTransactionUnavailable))
        XCTAssertEqual(RuntimeModeResolver.resolve(facts(appTransaction: .unverified)), .sideload(.appTransactionUnverified))
        XCTAssertEqual(
            RuntimeModeResolver.resolve(facts(appTransaction: .verified(environment: .production, bundleID: "com.other.app"))),
            .sideload(.appTransactionMismatch)
        )
        XCTAssertEqual(
            RuntimeModeResolver.resolve(facts(appTransaction: .verified(environment: .xcode, bundleID: Self.bundle))),
            .sideload(.appTransactionMismatch)
        )

        var retry = facts(appTransaction: .unverified)
        XCTAssertTrue(RuntimeModeResolver.resolve(retry).isStoreUnconfirmed)
        retry.appTransaction = .verified(environment: .production, bundleID: Self.bundle)
        XCTAssertEqual(RuntimeModeResolver.resolve(retry), .enforced)
        retry.hasEmbeddedProvisioningProfile = true
        XCTAssertEqual(RuntimeModeResolver.resolve(retry), .sideload(.provisioningProfilePresent))
    }

    func testApplicationIdentifierMatchingIsExact() {
        func matches(_ id: String, team: String = "TEAM", bundle: String = "com.local.textview") -> Bool {
            RuntimeModeResolver.applicationIdentifierMatches(id, teamIdentifier: team, bundleID: bundle)
        }
        XCTAssertTrue(matches("TEAM.com.local.textview"))
        XCTAssertFalse(matches("TEAM.com.local.textview.share"))
        XCTAssertFalse(matches("com.local.textview"))
        XCTAssertFalse(matches("TEAM.com.local.*"))
        XCTAssertFalse(matches("TEAM.*"))
        XCTAssertFalse(matches("OTHER.com.local.textview"))
        XCTAssertFalse(matches("TEAM."))
        XCTAssertFalse(matches("TEAM.com.local.textview", bundle: ""))
        XCTAssertFalse(matches(".com.local.textview", team: ""))
    }
}

final class PaywallPresenterTests: XCTestCase {
    func testFallbackCardsAreLifetimeFirstWithoutPromotions() {
        let cards = PaywallPresenter.cards(live: [:], regionCode: "KR")
        XCTAssertEqual(cards.map(\.id), [.lifetime, .annual])
        let lifetime = cards[0]
        XCTAssertEqual(lifetime.billing, .oneTime)
        XCTAssertEqual(lifetime.price, .reference(.krw(24_900)))
        XCTAssertNil(lifetime.regularPrice)
        XCTAssertEqual(lifetime.badges, [.recommended])
        XCTAssertTrue(lifetime.isFamilyShareable)
        XCTAssertFalse(lifetime.isPurchasable)
        XCTAssertNil(lifetime.freeTrialDays)

        let annual = cards[1]
        XCTAssertEqual(annual.billing, .yearly)
        XCTAssertEqual(annual.price, .reference(.krw(9_900)))
        XCTAssertNil(annual.regularPrice)
        XCTAssertNil(annual.freeTrialDays)
        XCTAssertEqual(annual.badges, [])

        XCTAssertEqual(PaywallPresenter.cards(live: [:], regionCode: "US")[1].price, .reference(.usd(cents: 699)))
    }

    func testNoPlanCardWithoutALiveOrPositiveReferencePrice() {
        let catalog = ProCatalog(products: [
            ProProduct(id: .lifetime, regularPrices: ReferencePriceList([]), isRecommended: true, isFamilyShareable: true),
            ProProduct(id: .annual, regularPrices: ReferencePriceList([.krw(0)]), isRecommended: false, isFamilyShareable: true),
        ])
        let zero = LiveProductInfo(product: .annual, displayPrice: "₩0", price: 0, currencyCode: "KRW", isFamilyShareable: true)
        let paid = LiveProductInfo(product: .lifetime, displayPrice: "₩16,900", price: 16_900, currencyCode: "KRW", isFamilyShareable: true)
        XCTAssertTrue(PaywallPresenter.cards(catalog: catalog, live: [:], regionCode: "KR").isEmpty)
        let cards = PaywallPresenter.cards(catalog: catalog, live: [.lifetime: paid, .annual: zero], regionCode: "KR")
        XCTAssertEqual(cards.map(\.price), [.live("₩16,900")])
    }

    func testLivePricesWinAndEarlyBirdFollowsTheStorePrice() {
        let early = LiveProductInfo(product: .lifetime, displayPrice: "₩16,900", price: 16_900, currencyCode: "KRW", isFamilyShareable: true)
        var cards = PaywallPresenter.cards(live: [.lifetime: early], regionCode: "US")
        XCTAssertEqual(cards[0].price, .live("₩16,900"))
        XCTAssertEqual(cards[0].regularPrice, .reference(.krw(24_900)))
        XCTAssertEqual(cards[0].badges, [.recommended, .earlyBird])
        XCTAssertTrue(cards[0].isPurchasable)

        let regular = LiveProductInfo(product: .lifetime, displayPrice: "$19.99", price: Decimal(string: "19.99")!, currencyCode: "USD", isFamilyShareable: false)
        cards = PaywallPresenter.cards(live: [.lifetime: regular], regionCode: "US")
        XCTAssertEqual(cards[0].price, .live("$19.99"))
        XCTAssertNil(cards[0].regularPrice)
        XCTAssertEqual(cards[0].badges, [.recommended])
        XCTAssertFalse(cards[0].isFamilyShareable)

        let euro = LiveProductInfo(product: .lifetime, displayPrice: "€9,99", price: Decimal(string: "9.99")!, currencyCode: "EUR", isFamilyShareable: true)
        cards = PaywallPresenter.cards(live: [.lifetime: euro], regionCode: "DE")
        XCTAssertEqual(cards[0].badges, [.recommended])
        XCTAssertNil(cards[0].regularPrice)
    }

    func testTrialShownOnlyWhenEligible() {
        func trialDays(_ eligible: Bool?) -> Int? {
            let info = LiveProductInfo(product: .annual, displayPrice: "₩9,900", price: 9_900, currencyCode: "KRW",
                                       isFamilyShareable: true, freeTrialDays: 14, isEligibleForIntroOffer: eligible)
            return PaywallPresenter.cards(live: [.annual: info], regionCode: "KR")[1].freeTrialDays
        }
        XCTAssertEqual(trialDays(true), 14)
        XCTAssertNil(trialDays(nil))
        XCTAssertNil(trialDays(false))
    }

    func testPeriodDays() {
        XCTAssertEqual(PaywallPresenter.days(periodValue: 14, unit: .day), 14)
        XCTAssertEqual(PaywallPresenter.days(periodValue: 2, unit: .week), 14)
        XCTAssertEqual(PaywallPresenter.days(periodValue: 1, unit: .month), 30)
        XCTAssertEqual(PaywallPresenter.days(periodValue: 1, unit: .year), 365)
    }
}
