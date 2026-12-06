import Foundation

public struct TransactionRecord: Sendable, Hashable, Codable {
    public enum Verification: String, Sendable, Hashable, Codable {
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
    public var isIntroductoryOffer: Bool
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

public struct SubscriptionStatusRecord: Sendable, Hashable, Codable {
    public enum RenewalState: String, Sendable, Hashable, Codable {
        case subscribed
        case expired
        case inBillingRetryPeriod
        case inGracePeriod
        case revoked
    }

    public var state: RenewalState
    public var transaction: TransactionRecord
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

public struct EntitlementInputs: Sendable, Hashable, Codable {
    public var currentEntitlements: [TransactionRecord]
    public var subscriptionStatuses: [SubscriptionStatusRecord]
    public var subscriptionStatusLookupFailed: Bool
    // StoreKit's `currentEntitlements` omits revocations delivered by `Transaction.updates`.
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
