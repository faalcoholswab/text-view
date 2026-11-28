import Foundation

/// Plain values mirroring StoreKit 2's `Transaction`, so entitlement decisions are testable without
/// StoreKit. The app adapter fills one per `VerificationResult`.
public struct TransactionRecord: Sendable, Hashable, Codable {
    public enum Verification: String, Sendable, Hashable, Codable {
        /// `VerificationResult.verified`: the only state that may grant anything.
        case verified
        case unverified
    }

    public enum Ownership: String, Sendable, Hashable, Codable {
        case purchased
        case familyShared
    }

    public var productID: String
    public var transactionID: UInt64
    public var originalTransactionID: UInt64
    public var purchaseDate: Date
    public var expirationDate: Date?
    public var revocationDate: Date?
    public var ownership: Ownership
    /// The transaction used the subscription's introductory offer (the 14-day free trial).
    public var isIntroductoryOffer: Bool
    /// Superseded by an upgrade within the subscription group.
    public var isUpgraded: Bool
    public var verification: Verification

    public init(
        productID: String, transactionID: UInt64, originalTransactionID: UInt64? = nil, purchaseDate: Date,
        expirationDate: Date? = nil, revocationDate: Date? = nil, ownership: Ownership = .purchased,
        isIntroductoryOffer: Bool = false, isUpgraded: Bool = false, verification: Verification
    ) {
        self.productID = productID
        self.transactionID = transactionID
        self.originalTransactionID = originalTransactionID ?? transactionID
        self.purchaseDate = purchaseDate
        self.expirationDate = expirationDate
        self.revocationDate = revocationDate
        self.ownership = ownership
        self.isIntroductoryOffer = isIntroductoryOffer
        self.isUpgraded = isUpgraded
        self.verification = verification
    }

    public var isVerified: Bool { verification == .verified }
    public var product: ProProductID? { ProProductID(productID: productID) }
}

/// Plain values mirroring `Product.SubscriptionInfo.Status`.
public struct SubscriptionStatusRecord: Sendable, Hashable, Codable {
    /// `Product.SubscriptionInfo.RenewalState`.
    public enum RenewalState: String, Sendable, Hashable, Codable {
        case subscribed
        case expired
        case inBillingRetryPeriod
        case inGracePeriod
        case revoked
    }

    public var state: RenewalState
    /// The status's latest transaction; an unverified one makes the whole status ignored.
    public var transaction: TransactionRecord
    /// Whether the renewal info was `.verified`; unverified renewal info is not trusted for dates.
    public var renewalInfoVerified: Bool
    public var gracePeriodExpirationDate: Date?
    public var willAutoRenew: Bool

    public init(
        state: RenewalState, transaction: TransactionRecord, renewalInfoVerified: Bool,
        gracePeriodExpirationDate: Date? = nil, willAutoRenew: Bool = true
    ) {
        self.state = state
        self.transaction = transaction
        self.renewalInfoVerified = renewalInfoVerified
        self.gracePeriodExpirationDate = gracePeriodExpirationDate
        self.willAutoRenew = willAutoRenew
    }
}

/// One complete read of the App Store state.
public struct EntitlementInputs: Sendable, Hashable, Codable {
    /// `Transaction.currentEntitlements`.
    public var currentEntitlements: [TransactionRecord]
    /// `Product.SubscriptionInfo.status` for the annual subscription's group.
    public var subscriptionStatuses: [SubscriptionStatusRecord]
    /// The status request failed (or the product was unavailable), so `subscriptionStatuses` is not
    /// the App Store's answer. `ProAccessState` then keeps the last statuses it was given, so a
    /// subscriber in a grace period or billing retry is not dropped to Free by a failed request.
    public var subscriptionStatusLookupFailed: Bool
    /// Revoked transactions seen on `Transaction.updates` (current entitlements omit them), kept so
    /// the reason (refund, ended Family Sharing) can be shown. Each one affects only its own
    /// transaction; `EntitlementResolver.reconciledRevocations` drops those superseded later.
    public var revokedTransactions: [TransactionRecord]

    public init(
        currentEntitlements: [TransactionRecord] = [], subscriptionStatuses: [SubscriptionStatusRecord] = [],
        subscriptionStatusLookupFailed: Bool = false, revokedTransactions: [TransactionRecord] = []
    ) {
        self.currentEntitlements = currentEntitlements
        self.subscriptionStatuses = subscriptionStatuses
        self.subscriptionStatusLookupFailed = subscriptionStatusLookupFailed
        self.revokedTransactions = revokedTransactions
    }
}
