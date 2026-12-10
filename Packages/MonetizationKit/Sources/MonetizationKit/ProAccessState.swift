import Foundation

public struct CachedAccess: Sendable, Hashable, Codable {
    public var isPro: Bool
    public var validUntil: Date?
    // Older caches lack a product ID, so any verified revocation invalidates their grants.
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
    case freePreviewChanged(Bool)
    case cacheRestored(CachedAccess?)
    case loadingStarted
    case entitlementsLoaded(EntitlementInputs, at: Date)
    case loadFailed(at: Date)
    case clockAdvanced(Date)
    case enforcementEstablished(EntitlementInputs, at: Date)
    case transactionRevoked(TransactionRecord)
    case transactionDelivered(TransactionRecord, at: Date)
}

public struct ProAccessState: Sendable, Hashable {
    public enum LoadPhase: Sendable, Hashable {
        case idle, loading, loaded, failed
    }

    public private(set) var runtime: RuntimeMode
    public private(set) var phase: LoadPhase
    public private(set) var inputs: EntitlementInputs?
    public private(set) var revocations: [TransactionRecord] = []
    public private(set) var freePreviewRequested: Bool
    public private(set) var cachedAccess: CachedAccess?
    public private(set) var now: Date
    private var subscriptionStatusesAreStale = false
    private var subscriptionStatusesVerifiedAt: Date?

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
                phase = .idle
                inputs = nil
                subscriptionStatusesAreStale = false
                subscriptionStatusesVerifiedAt = nil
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
            subscriptionStatusesVerifiedAt = newInputs.subscriptionStatusLookupFailed ? nil : max(now, date)
            var merged = newInputs
            if newInputs.subscriptionStatusLookupFailed, let previous = inputs {
                merged.subscriptionStatuses = previous.subscriptionStatuses
                merged.subscriptionStatusLookupFailed = previous.subscriptionStatusLookupFailed
                let renewals = EntitlementResolver.currentAnnualEntitlements(in: previous, now: max(now, date)).filter { renewal in
                    previous.subscriptionStatuses.contains { EntitlementResolver.isNewerRenewal(renewal, than: $0) }
                }
                merged.currentEntitlements = Self.union(merged.currentEntitlements, renewals)
            }
            merged.revokedTransactions = Self.union(revocations, EntitlementResolver.revocationEvidence(in: merged))
            updateInputs(merged, reconciling: merged.revokedTransactions)
            phase = .loaded
            now = max(now, date)
        case let .transactionDelivered(record, date):
            guard runtime.isEnforced, record.isVerified, record.product != nil else { return }
            now = max(now, date)
            if record.revocationDate != nil { apply(.transactionRevoked(record)) }
            var current = inputs ?? EntitlementInputs(subscriptionStatusLookupFailed: true)
            current.currentEntitlements.removeAll { $0.transactionID == record.transactionID }
            if record.revocationDate == nil { current.currentEntitlements.append(record) }
            updateInputs(current, reconciling: revocations)
        case let .transactionRevoked(record):
            guard record.isVerified, record.revocationDate != nil else { return }
            revocations = Self.union(revocations, [record])
            if let inputs { updateInputs(inputs, reconciling: revocations) }
        case let .loadFailed(date):
            guard runtime.isEnforced else { return }
            subscriptionStatusesAreStale = true
            subscriptionStatusesVerifiedAt = nil
            phase = inputs == nil ? .failed : .loaded
            now = max(now, date)
        case let .clockAdvanced(date):
            now = max(now, date)
        }
    }

    private mutating func updateInputs(_ newInputs: EntitlementInputs, reconciling evidence: [TransactionRecord]) {
        var reconciled = newInputs
        reconciled.revokedTransactions = EntitlementResolver.reconciledRevocations(evidence, with: newInputs)
        revocations = reconciled.revokedTransactions
        inputs = reconciled
    }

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
                return resolved
            case .free:
                return isDefinitive(inputs) ? resolved : .unknown
            case .unknown, .loading, .sideload:
                return resolved
            }
        }
    }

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
        let stale = subscriptionStatusesAreStale || (subscriptionStatusesVerifiedAt.map { now > $0 } ?? false)
        return EntitlementResolver.resolve(inputs, now: now, subscriptionStatusesAreStale: stale)
    }

    private func isDefinitive(_ inputs: EntitlementInputs) -> Bool {
        !inputs.subscriptionStatusLookupFailed
    }

    private var hasTemporaryAccess: Bool {
        guard let cachedAccess, cachedAccess.grantsPro(at: now) else { return false }
        return !isVoided(cachedAccess)
    }

    private func isVoided(_ cache: CachedAccess) -> Bool {
        let revoked = EntitlementResolver.revokedProducts(inputs ?? EntitlementInputs(revokedTransactions: revocations))
        guard let product = cache.product else { return !revoked.isEmpty }
        return revoked.contains(product)
    }

    public var hasManageableSubscription: Bool {
        guard runtime.isEnforced, let inputs else { return false }
        return EntitlementResolver.hasManageableSubscription(inputs, now: now)
    }

    public func allows(_ feature: ProFeature) -> Bool {
        isProActive
    }

    public var isResolved: Bool {
        switch status {
        case .pro, .free, .sideload: return true
        case .unknown, .loading: return false
        }
    }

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
            if let date = cacheToPersist?.validUntil, date > now { dates.append(date) }
        }
        return dates.min()
    }
}
