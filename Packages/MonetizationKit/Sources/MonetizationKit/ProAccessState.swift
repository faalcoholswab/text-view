import Foundation

/// The last resolved enforced-mode access, persisted so a paying user keeps *temporary* access
/// while StoreKit has not given a definitive answer (before its first answer, or while the
/// subscription status request keeps failing), or while the runtime lacks positive confirmation.
/// It never decides the displayed status and loses to verified StoreKit evidence.
public struct CachedAccess: Sendable, Hashable, Codable {
    public var isPro: Bool
    /// When a cached Pro grant stops counting (a subscription's expiration); nil for lifetime.
    public var validUntil: Date?
    /// The product the cached grant came from; a verified revocation of it voids the grant.
    /// Nil for a cache written before this was recorded, which any verified revocation voids.
    public var product: ProProductID?

    public init(isPro: Bool, validUntil: Date?, product: ProProductID? = nil) {
        self.isPro = isPro
        self.validUntil = validUntil
        self.product = product
    }

    public func grantsPro(at now: Date) -> Bool {
        guard isPro else { return false }
        if let validUntil { return validUntil.timeIntervalSinceReferenceDate.isFinite && validUntil > now }
        return product != .annual
    }
}

public enum ProAccessEvent: Sendable, Hashable {
    case runtimeResolved(RuntimeMode)
    /// The persisted "무료 모드 미리보기" switch; only acts in sideload mode.
    case freePreviewChanged(Bool)
    case cacheRestored(CachedAccess?)
    case loadingStarted
    case entitlementsLoaded(EntitlementInputs, at: Date)
    case loadFailed(at: Date)
    /// Time passed (an expiration was reached); re-resolves the last inputs.
    case clockAdvanced(Date)
    /// The probe found an App Store / TestFlight build *and* the first App Store read finished:
    /// enforcement and its first decision become visible in one step, so access never passes
    /// through an enforced state without an answer (e.g. on a foreground re-probe).
    case enforcementEstablished(EntitlementInputs, at: Date)
    /// A verified revocation delivered live (`Transaction.updates`), possibly while a read is
    /// running. It joins `revocations` and is never dropped by an older read.
    case transactionRevoked(TransactionRecord)
    /// A verified purchase, update or unfinished transaction delivered before it is acknowledged.
    case transactionDelivered(TransactionRecord, at: Date)
}

/// Pro access as a pure reducer: every input is a plain value, so the whole machine runs in tests.
public struct ProAccessState: Sendable, Hashable {
    public enum LoadPhase: Sendable, Hashable {
        case idle, loading, loaded, failed
    }

    public private(set) var runtime: RuntimeMode
    public private(set) var phase: LoadPhase
    public private(set) var inputs: EntitlementInputs?
    /// Every verified revocation known this run: received live or found by a read. A read result
    /// is merged into it (union), never replaces it; only a newer verified purchase of the same
    /// product supersedes an entry (`EntitlementResolver.reconciledRevocations`).
    public private(set) var revocations: [TransactionRecord] = []
    /// The stored preference; `isPreviewingFree` says whether it currently acts.
    public private(set) var freePreviewRequested: Bool
    public private(set) var cachedAccess: CachedAccess?
    public private(set) var now: Date
    private var subscriptionStatusesAreStale = false

    public init(
        runtime: RuntimeMode = .undetermined, freePreviewRequested: Bool = false, cachedAccess: CachedAccess? = nil,
        now: Date = Date(timeIntervalSince1970: 0)
    ) {
        self.runtime = runtime
        phase = .idle
        inputs = nil
        self.freePreviewRequested = freePreviewRequested
        self.cachedAccess = cachedAccess
        self.now = now
    }

    /// Merge by transaction ID. Verified evidence wins, and a verified revocation
    /// cannot be displaced by an older snapshot of that transaction.
    private static func union(_ known: [TransactionRecord], _ incoming: [TransactionRecord]) -> [TransactionRecord] {
        var result: [TransactionRecord] = []
        for record in known + incoming {
            if let index = result.firstIndex(where: { $0.transactionID == record.transactionID }) {
                let existing = result[index]
                if record.isVerified &&
                    (!existing.isVerified || (record.revocationDate != nil && existing.revocationDate == nil)) {
                    result[index] = record
                }
            } else {
                result.append(record)
            }
        }
        return result
    }

    public static func reduce(_ state: ProAccessState, _ event: ProAccessEvent) -> ProAccessState {
        var next = state
        next.apply(event)
        return next
    }

    public mutating func apply(_ event: ProAccessEvent) {
        switch event {
        case let .enforcementEstablished(newInputs, date):
            apply(.runtimeResolved(.enforced))
            apply(.entitlementsLoaded(newInputs, at: date))
        case let .runtimeResolved(mode):
            runtime = mode
            if !mode.isEnforced {
                // StoreKit is never consulted outside enforced mode.
                phase = .idle
                inputs = nil
                subscriptionStatusesAreStale = false
            }
        case let .freePreviewChanged(enabled):
            freePreviewRequested = enabled
        case let .cacheRestored(cache):
            cachedAccess = cache
        case .loadingStarted:
            guard runtime.isEnforced else { return }
            phase = .loading
        case let .entitlementsLoaded(newInputs, date):
            guard runtime.isEnforced else { return }
            subscriptionStatusesAreStale = newInputs.subscriptionStatusLookupFailed
            var merged = newInputs
            if newInputs.subscriptionStatusLookupFailed, let previous = inputs {
                // A failed status request is not "no subscription": the last status answer this
                // run (if any) stands until the App Store answers again.
                merged.subscriptionStatuses = previous.subscriptionStatuses
                merged.subscriptionStatusLookupFailed = previous.subscriptionStatusLookupFailed
                // A partial read must not restore an older status over a renewal already delivered.
                let renewals = EntitlementResolver.currentAnnualEntitlements(in: previous, now: max(now, date)).filter { renewal in
                    previous.subscriptionStatuses.contains { EntitlementResolver.isNewerRenewal(renewal, than: $0) }
                }
                merged.currentEntitlements = Self.union(merged.currentEntitlements, renewals)
            }
            // Every verified revocation in the read (`revokedTransactions`, dated entitlement
            // records, verified `.revoked` statuses) joins the ledger, so a later stale snapshot
            // of the same transaction can never grant again.
            merged.revokedTransactions = Self.union(revocations, EntitlementResolver.revocationEvidence(in: merged))
            merged.revokedTransactions = EntitlementResolver.reconciledRevocations(merged.revokedTransactions, with: merged)
            revocations = merged.revokedTransactions
            inputs = merged
            phase = .loaded
            now = max(now, date)
        case let .transactionDelivered(record, date):
            guard runtime.isEnforced, record.isVerified, record.product != nil else { return }
            now = max(now, date)
            if record.revocationDate != nil { apply(.transactionRevoked(record)) }
            var current = inputs ?? EntitlementInputs(subscriptionStatusLookupFailed: true)
            current.currentEntitlements.removeAll { $0.transactionID == record.transactionID }
            if record.revocationDate == nil { current.currentEntitlements.append(record) }
            current.revokedTransactions = EntitlementResolver.reconciledRevocations(revocations, with: current)
            revocations = current.revokedTransactions
            inputs = current
        case let .transactionRevoked(record):
            guard record.isVerified, record.revocationDate != nil else { return }
            revocations = Self.union(revocations, [record])
            if var current = inputs {
                // Applies at once; the follow-up read only adds to it.
                current.revokedTransactions = EntitlementResolver.reconciledRevocations(revocations, with: current)
                revocations = current.revokedTransactions
                inputs = current
            }
        case let .loadFailed(date):
            guard runtime.isEnforced else { return }
            // Keep earlier inputs: a failed refresh must not take Pro away.
            subscriptionStatusesAreStale = true
            phase = inputs == nil ? .failed : .loaded
            now = max(now, date)
        case let .clockAdvanced(date):
            now = max(now, date)
        }
    }

    /// The free-mode preview acts only in sideload mode.
    public var isPreviewingFree: Bool { runtime.isSideload && freePreviewRequested }

    public var status: EntitlementStatus {
        if runtime.isStoreUnconfirmed { return .unknown }
        switch runtime {
        case .undetermined:
            return .unknown
        case .sideload:
            return .sideload(previewingFree: freePreviewRequested)
        case .enforced:
            guard let inputs else { return phase == .loading ? .loading : .unknown }
            let resolved = resolve(inputs)
            switch resolved {
            case .pro:
                return resolved
            case .free(.revoked), .free(.refunded):
                // A verified revocation is definitive evidence, whatever else failed to load.
                return resolved
            case .free:
                // Free from a read without a status answer is not definitive (the pass may be in
                // billing retry): unknown, whatever the cache says.
                return isDefinitive(inputs) ? resolved : .unknown
            case .unknown, .loading, .sideload:
                return resolved
            }
        }
    }

    /// Whether Pro features are usable right now. Rules, in order:
    /// 1. Undetermined runtime: honor the cache if present; otherwise unlock while probing.
    /// 2. Signature sideload: unlocked unless previewing Free. An unconfirmed store install
    ///    only honors a still-valid cached grant.
    /// 3. Enforced: a verified grant is Pro; a definitive App Store answer without one is Free.
    /// 4. Enforced without a definitive answer: temporary access from the cache, unless verified
    ///    evidence revoked the product the cache came from.
    public var isProActive: Bool {
        if runtime.isStoreUnconfirmed { return hasTemporaryAccess }
        switch runtime {
        case .undetermined:
            return cachedAccess == nil || hasTemporaryAccess
        case .sideload:
            return !freePreviewRequested
        case .enforced:
            if case .pro = status { return true }
            if let inputs, isDefinitive(inputs) { return false }
            return hasTemporaryAccess
        }
    }

    private func resolve(_ inputs: EntitlementInputs) -> EntitlementStatus {
        EntitlementResolver.resolve(inputs, now: now, subscriptionStatusesAreStale: subscriptionStatusesAreStale)
    }

    /// A complete App Store answer: the subscription statuses were read at least once this run.
    private func isDefinitive(_ inputs: EntitlementInputs) -> Bool {
        !inputs.subscriptionStatusLookupFailed
    }

    /// A temporary grant, voided by verified revocation of its product.
    private var hasTemporaryAccess: Bool {
        guard let cachedAccess, cachedAccess.grantsPro(at: now) else { return false }
        return !isVoided(cachedAccess)
    }

    private func isVoided(_ cache: CachedAccess) -> Bool {
        let revoked = EntitlementResolver.revokedProducts(inputs ?? EntitlementInputs(revokedTransactions: revocations))
        guard let product = cache.product else { return !revoked.isEmpty }
        return revoked.contains(product)
    }

    /// "구독 관리" applies: the user's own annual pass is renewing, in grace or retrying billing,
    /// independently of which grant currently wins.
    public var hasManageableSubscription: Bool {
        guard runtime.isEnforced, let inputs else { return false }
        return EntitlementResolver.hasManageableSubscription(inputs, now: now)
    }

    public func allows(_ feature: ProFeature) -> Bool {
        isProActive
    }

    /// Whether the App Store state has been read at least once in enforced mode.
    public var isResolved: Bool {
        switch status {
        case .pro, .free, .sideload: return true
        case .unknown, .loading: return false
        }
    }

    /// What to persist after an App Store read (nil when nothing should be stored): a verified
    /// grant, a definitive Free, or Free because verified evidence voided the cached grant. A
    /// read without a definitive answer otherwise leaves the cache as it is.
    public var cacheToPersist: CachedAccess? {
        guard runtime.isEnforced, let inputs else { return nil }
        switch resolve(inputs) {
        case let .pro(grant):
            if grant.product == .lifetime { return CachedAccess(isPro: true, validUntil: nil, product: .lifetime) }
            guard let deadline = grant.annualCacheDeadline else { return nil }
            return CachedAccess(isPro: true, validUntil: deadline, product: .annual)
        case .free:
            if isDefinitive(inputs) { return CachedAccess(isPro: false, validUntil: nil) }
            if let cachedAccess, cachedAccess.isPro, isVoided(cachedAccess) { return CachedAccess(isPro: false, validUntil: nil) }
            return nil
        case .sideload, .unknown, .loading:
            return nil
        }
    }

    public var nextReevaluationDate: Date? {
        if runtime.isSideload { return nil }
        var dates: [Date] = []
        if hasTemporaryAccess, let expiry = cachedAccess?.validUntil { dates.append(expiry) }
        if runtime.isEnforced, let inputs {
            if let date = EntitlementResolver.nextReevaluationDate(inputs, now: now) { dates.append(date) }
            if subscriptionStatusesAreStale, let date = cacheToPersist?.validUntil, date > now { dates.append(date) }
        }
        return dates.min()
    }
}
