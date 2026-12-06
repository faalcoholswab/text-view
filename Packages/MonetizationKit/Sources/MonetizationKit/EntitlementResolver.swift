import Foundation

public struct ProGrant: Sendable, Hashable, Codable {
    public enum Source: String, Sendable, Hashable, Codable {
        case lifetime
        case annual
        case trial
    }

    public enum Billing: Sendable, Hashable, Codable {
        case active
        case gracePeriod(until: Date?)
        case billingRetry
    }

    public var product: ProProductID
    public var source: Source
    public var ownership: TransactionRecord.Ownership
    public var billing: Billing
    public var expirationDate: Date?
    public var willAutoRenew: Bool?

    public init(
        product: ProProductID, source: Source, ownership: TransactionRecord.Ownership, billing: Billing = .active,
        expirationDate: Date? = nil, willAutoRenew: Bool? = nil
    ) {
        self.product = product
        self.source = source
        self.ownership = ownership
        self.billing = billing
        self.expirationDate = expirationDate
        self.willAutoRenew = willAutoRenew
    }

    public var isFamilyShared: Bool { ownership == .familyShared }

    var annualCacheDeadline: Date? {
        guard product == .annual else { return nil }
        let deadline: Date?
        switch billing {
        case .active:
            deadline = expirationDate
        case let .gracePeriod(until?):
            deadline = until
        case .gracePeriod(nil), .billingRetry:
            // StoreKit allows up to 60 days of billing retry after the signed expiration date.
            deadline = expirationDate?.addingTimeInterval(60 * 24 * 60 * 60)
        }
        guard let deadline, deadline.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return deadline
    }
}

public enum FreeReason: Sendable, Hashable, Codable {
    case neverPurchased
    case expired(Date?)
    // StoreKit can revoke Family Sharing access without refunding this user.
    case revoked(Date)
    case refunded(Date)
}

public enum EntitlementStatus: Sendable, Hashable {
    case unknown
    case loading
    case pro(ProGrant)
    case free(FreeReason)
    case sideload(previewingFree: Bool)
}

public enum EntitlementResolver {
    public static func resolve(_ inputs: EntitlementInputs, now: Date) -> EntitlementStatus {
        resolve(inputs, now: now, subscriptionStatusesAreStale: false)
    }

    static func resolve(
        _ inputs: EntitlementInputs, now: Date, subscriptionStatusesAreStale: Bool
    ) -> EntitlementStatus {
        if let grant = lifetimeGrant(inputs) { return .pro(grant) }
        let subscription = subscriptionResolution(inputs, now: now, statusesAreStale: subscriptionStatusesAreStale)
        if case let .granted(grant) = subscription { return .pro(grant) }
        return .free(freeReason(inputs, subscription: subscription, now: now))
    }

    public static func nextReevaluationDate(_ inputs: EntitlementInputs, now: Date) -> Date? {
        var dates: [Date] = []
        for status in inputs.subscriptionStatuses where status.transaction.isVerified {
            if let expiration = status.transaction.expirationDate { dates.append(expiration) }
            if status.renewalInfoVerified, let grace = status.gracePeriodExpirationDate { dates.append(grace) }
        }
        for record in inputs.currentEntitlements where record.isVerified && record.product == .annual {
            if let expiration = record.expirationDate { dates.append(expiration) }
        }
        return dates.filter { $0.timeIntervalSinceReferenceDate.isFinite && $0 > now }.min()
    }

    private static func lifetimeGrant(_ inputs: EntitlementInputs) -> ProGrant? {
        let owned = inputs.currentEntitlements.filter {
            $0.isVerified && $0.product == .lifetime && $0.revocationDate == nil && !isRevokedLater($0, in: inputs)
        }
        guard let best = owned.min(by: { rank($0.ownership) < rank($1.ownership) }) else { return nil }
        return ProGrant(product: .lifetime, source: .lifetime, ownership: best.ownership)
    }

    // A verified StoreKit `.revoked` status may arrive without a revocation date.
    public static func revocationEvidence(in inputs: EntitlementInputs) -> [TransactionRecord] {
        verifiedRevocations(inputs)
    }

    private static func verifiedRevocations(_ inputs: EntitlementInputs) -> [TransactionRecord] {
        let revokedStatuses = inputs.subscriptionStatuses.compactMap { status -> TransactionRecord? in
            guard status.state == .revoked, status.transaction.isVerified else { return nil }
            var record = status.transaction
            if record.revocationDate == nil { record.revocationDate = record.purchaseDate }
            return record
        }
        return (inputs.revokedTransactions + inputs.currentEntitlements + inputs.subscriptionStatuses.map(\.transaction))
            .filter { $0.isVerified && $0.revocationDate != nil } + revokedStatuses
    }

    private static func isRevokedLater(_ record: TransactionRecord, in inputs: EntitlementInputs) -> Bool {
        verifiedRevocations(inputs).contains {
            $0.transactionID == record.transactionID && $0.productID == record.productID
        }
    }

    public static func revokedProducts(_ inputs: EntitlementInputs) -> Set<ProProductID> {
        Set(reconciledRevocations(verifiedRevocations(inputs), with: inputs).compactMap(\.product))
    }

    public static func reconciledRevocations(_ revoked: [TransactionRecord], with inputs: EntitlementInputs) -> [TransactionRecord] {
        let live = inputs.currentEntitlements + inputs.subscriptionStatuses.map(\.transaction)
        var kept: [TransactionRecord] = []
        for record in revoked where record.isVerified && record.revocationDate != nil {
            let superseded = live.contains {
                $0.isVerified && $0.revocationDate == nil && $0.productID == record.productID
                    && $0.transactionID != record.transactionID && $0.purchaseDate >= record.purchaseDate
                    && !isRevokedLater($0, in: inputs)
            }
            if !superseded, !kept.contains(where: { $0.transactionID == record.transactionID }) { kept.append(record) }
        }
        return kept
    }

    public static func hasManageableSubscription(_ inputs: EntitlementInputs, now: Date) -> Bool {
        let renewing = inputs.subscriptionStatuses.contains { status in
            let transaction = status.transaction
            guard transaction.isVerified, transaction.product == .annual, transaction.ownership == .purchased,
                  transaction.revocationDate == nil, !isRevokedLater(transaction, in: inputs) else { return false }
            switch status.state {
            case .subscribed, .inGracePeriod, .inBillingRetryPeriod: return true
            case .expired, .revoked: return false
            }
        }
        if renewing { return true }
        return inputs.currentEntitlements.contains {
            $0.isVerified && $0.product == .annual && $0.ownership == .purchased && !$0.isUpgraded
                && $0.revocationDate == nil && !isRevokedLater($0, in: inputs)
                && ($0.expirationDate.map { $0 > now } ?? false)
        }
    }

    private static func rank(_ ownership: TransactionRecord.Ownership) -> Int {
        ownership == .purchased ? 0 : 1
    }

    private enum SubscriptionResolution {
        case granted(ProGrant)
        case expired(Date?)
        case revoked(TransactionRecord)
        case none
    }

    static func currentAnnualEntitlements(in inputs: EntitlementInputs, now: Date) -> [TransactionRecord] {
        inputs.currentEntitlements.filter {
            $0.isVerified && $0.product == .annual && !$0.isUpgraded && $0.revocationDate == nil
                && !isRevokedLater($0, in: inputs)
                && ($0.expirationDate.map { $0.timeIntervalSinceReferenceDate.isFinite && $0 > now } ?? false)
        }
    }

    static func isNewerRenewal(_ renewal: TransactionRecord, than status: SubscriptionStatusRecord) -> Bool {
        let previous = status.transaction
        return previous.isVerified && !previous.isUpgraded && previous.productID == renewal.productID
            && previous.originalTransactionID == renewal.originalTransactionID
            && previous.transactionID != renewal.transactionID && previous.purchaseDate < renewal.purchaseDate
    }

    private static func subscriptionResolution(
        _ inputs: EntitlementInputs, now: Date, statusesAreStale: Bool
    ) -> SubscriptionResolution {
        let current = currentAnnualEntitlements(in: inputs, now: now)
        var replacingStatus: [TransactionRecord] = []
        var best: (priority: Int, grant: ProGrant)?
        var sawExpired = false
        var expiredAt: Date?
        func expire(_ date: Date?) {
            sawExpired = true
            expiredAt = later(expiredAt, date)
        }
        var revoked: TransactionRecord?
        func offer(_ priority: Int, _ grant: ProGrant) {
            if best == nil || priority < best!.priority
                || (priority == best!.priority && rank(grant.ownership) < rank(best!.grant.ownership)) {
                best = (priority, grant)
            }
        }
        func offerRetry(_ priority: Int, _ grant: ProGrant) {
            if statusesAreStale, !(grant.annualCacheDeadline.map { $0 > now } ?? false) {
                expire(grant.annualCacheDeadline ?? grant.expirationDate)
            } else {
                offer(priority, grant)
            }
        }
        for status in inputs.subscriptionStatuses {
            let transaction = status.transaction
            guard transaction.isVerified, transaction.product == .annual, !transaction.isUpgraded else { continue }
            if let renewal = current.filter({ isNewerRenewal($0, than: status) }).max(by: { $0.purchaseDate < $1.purchaseDate }) {
                replacingStatus.append(renewal)
                continue
            }
            if transaction.revocationDate != nil || isRevokedLater(transaction, in: inputs) {
                revoked = transaction
                continue
            }
            let renews: Bool? = status.renewalInfoVerified ? status.willAutoRenew : nil
            switch status.state {
            case .subscribed:
                if let expiration = transaction.expirationDate, expiration <= now {
                    expire(expiration)
                } else {
                    offer(0, annualGrant(transaction, willAutoRenew: renews))
                }
            case .inGracePeriod:
                let verifiedDate = status.renewalInfoVerified ? status.gracePeriodExpirationDate : nil
                let until: Date? = verifiedDate.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil }
                if let until, until <= now {
                    expire(until)
                } else {
                    offerRetry(1, annualGrant(transaction, billing: .gracePeriod(until: until), willAutoRenew: renews))
                }
            case .inBillingRetryPeriod:
                offerRetry(2, annualGrant(transaction, billing: .billingRetry, willAutoRenew: renews))
            case .expired:
                expire(transaction.expirationDate)
            case .revoked:
                revoked = transaction
            }
        }
        for renewal in replacingStatus { offer(0, annualGrant(renewal)) }
        if let best { return .granted(best.grant) }
        if let fallback = current.min(by: {
            let lhs = rank($0.ownership), rhs = rank($1.ownership)
            return lhs == rhs ? $0.purchaseDate > $1.purchaseDate : lhs < rhs
        }) {
            return .granted(annualGrant(fallback))
        }
        if let revoked { return .revoked(revoked) }
        if sawExpired { return .expired(expiredAt) }
        return .none
    }

    private static func annualGrant(
        _ transaction: TransactionRecord, billing: ProGrant.Billing = .active, willAutoRenew: Bool? = nil
    ) -> ProGrant {
        ProGrant(
            product: .annual, source: transaction.isIntroductoryOffer ? .trial : .annual,
            ownership: transaction.ownership, billing: billing,
            expirationDate: transaction.expirationDate, willAutoRenew: willAutoRenew
        )
    }

    private static func later(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): return max(lhs, rhs)
        case let (lhs?, nil): return lhs
        case let (nil, rhs): return rhs
        }
    }

    private static func freeReason(
        _ inputs: EntitlementInputs, subscription: SubscriptionResolution, now: Date
    ) -> FreeReason {
        let revokedLifetime = (inputs.revokedTransactions + inputs.currentEntitlements)
            .filter { $0.isVerified && $0.product == .lifetime && $0.revocationDate != nil }
            .max { $0.revocationDate! < $1.revocationDate! }
        if let revokedLifetime { return revocationReason(revokedLifetime) }
        switch subscription {
        case let .revoked(record): return revocationReason(record)
        case let .expired(date): return .expired(date)
        case .granted, .none: break
        }
        let revokedAnnual = inputs.revokedTransactions
            .filter { $0.isVerified && $0.product == .annual && $0.revocationDate != nil }
            .max { $0.revocationDate! < $1.revocationDate! }
        if let revokedAnnual { return revocationReason(revokedAnnual) }
        let lapsed = inputs.currentEntitlements
            .filter { $0.isVerified && $0.product == .annual }
            .compactMap(\.expirationDate).filter { $0 <= now }.max()
        if let lapsed { return .expired(lapsed) }
        return .neverPurchased
    }

    private static func revocationReason(_ record: TransactionRecord) -> FreeReason {
        let date = record.revocationDate ?? record.purchaseDate
        return record.ownership == .familyShared ? .revoked(date) : .refunded(date)
    }
}
