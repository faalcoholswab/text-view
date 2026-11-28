import Foundation
import MonetizationKit
import StoreKit

/// The StoreKit 2 boundary: StoreKit values in, MonetizationKit plain values out. Called only in
/// enforced mode (`ProAccessStore` never touches StoreKit for a sideloaded or hosted process).
enum ProStoreKitClient {
    struct LoadedProducts: Sendable {
        var products: [ProProductID: Product] = [:]
        var live: [ProProductID: LiveProductInfo] = [:]
    }

    struct Delivery: Sendable {
        let record: TransactionRecord
        private let transaction: Transaction

        fileprivate init(record: TransactionRecord, transaction: Transaction) {
            self.record = record
            self.transaction = transaction
        }

        func finish() async { await transaction.finish() }
    }

    enum PurchaseOutcome: Sendable {
        case purchased(Delivery)
        /// Ask to Buy or Strong Customer Authentication: it arrives later on `Transaction.updates`.
        case pending
        case cancelled
        /// StoreKit returned a transaction that failed verification; nothing is granted.
        case unverified
    }

    static func loadProducts() async throws -> LoadedProducts {
        let products = try await Product.products(for: ProCatalog.standard.productIDs)
        var loaded = LoadedProducts()
        for product in products {
            guard let id = ProProductID(productID: product.id) else { continue }
            loaded.products[id] = product
            var trialDays: Int?
            var eligible: Bool?
            if let subscription = product.subscription {
                if let intro = subscription.introductoryOffer, intro.paymentMode == .freeTrial {
                    trialDays = PaywallPresenter.days(periodValue: intro.period.value, unit: unit(intro.period.unit))
                }
                eligible = await subscription.isEligibleForIntroOffer
            }
            loaded.live[id] = LiveProductInfo(
                product: id, displayPrice: product.displayPrice, price: product.price,
                currencyCode: product.priceFormatStyle.currencyCode, isFamilyShareable: product.isFamilyShareable,
                freeTrialDays: trialDays, isEligibleForIntroOffer: eligible
            )
        }
        return loaded
    }

    /// `Transaction.currentEntitlements` plus the annual subscription's statuses. A status request
    /// that fails, or an annual product that could not be loaded, is reported as
    /// `subscriptionStatusLookupFailed` (never as "no subscription"), so `ProAccessState` keeps
    /// the last statuses and a subscriber in grace or billing retry stays Pro.
    static func readEntitlements(annual: Product?) async -> EntitlementInputs {
        var current: [TransactionRecord] = []
        for await result in Transaction.currentEntitlements {
            let record = record(result)
            if record.product != nil { current.append(record) }
        }
        var statuses: [SubscriptionStatusRecord] = []
        var lookupFailed = true
        if let subscription = annual?.subscription {
            do {
                statuses = try await subscription.status.compactMap(statusRecord)
                lookupFailed = false
            } catch {
                lookupFailed = true
            }
        }
        return EntitlementInputs(
            currentEntitlements: current, subscriptionStatuses: statuses, subscriptionStatusLookupFailed: lookupFailed
        )
    }

    /// `product.purchase()` result handling; only the recipient can acknowledge delivery.
    static func complete(_ result: Product.PurchaseResult) -> PurchaseOutcome {
        switch result {
        case let .success(verification):
            switch verification {
            case let .verified(transaction):
                return .purchased(delivery(transaction))
            case .unverified:
                // Left unfinished: StoreKit redelivers it, and it never grants anything.
                return .unverified
            }
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    /// Redelivers transactions left over from an earlier launch without acknowledging them.
    static func replayUnfinished(_ handle: @Sendable (Delivery) async -> Void) async -> Bool {
        var replayed = false
        for await result in Transaction.unfinished {
            guard !Task.isCancelled else { break }
            guard case let .verified(transaction) = result else { continue }
            let item = delivery(transaction)
            guard item.record.product != nil else { continue }
            await handle(item)
            replayed = true
        }
        return replayed
    }

    /// Starts the single app-lifetime `Transaction.updates` listener. The caller owns the task.
    static func observeUpdates(_ handle: @escaping @Sendable (Delivery) async -> Void) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            for await result in Transaction.updates {
                guard !Task.isCancelled else { return }
                guard case let .verified(transaction) = result else { continue }
                let item = delivery(transaction)
                if item.record.product != nil { await handle(item) }
            }
        }
    }

    /// Starts the single app-lifetime `Product.SubscriptionInfo.Status.updates` listener: renewal
    /// state changes (entering or leaving grace / billing retry, auto-renew turned off, expiry)
    /// that do not always arrive as a new transaction. The caller owns the task.
    static func observeSubscriptionStatus(_ handle: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            for await _ in Product.SubscriptionInfo.Status.updates {
                guard !Task.isCancelled else { return }
                await handle()
            }
        }
    }

    static func restore() async throws {
        try await AppStore.sync()
    }

    // MARK: Mapping

    private static func delivery(_ transaction: Transaction) -> Delivery {
        Delivery(record: record(transaction, verification: .verified), transaction: transaction)
    }

    private static func record(_ result: VerificationResult<Transaction>) -> TransactionRecord {
        switch result {
        case let .verified(transaction): return record(transaction, verification: .verified)
        case let .unverified(transaction, _): return record(transaction, verification: .unverified)
        }
    }

    private static func record(_ transaction: Transaction, verification: TransactionRecord.Verification) -> TransactionRecord {
        TransactionRecord(
            productID: transaction.productID, transactionID: transaction.id,
            originalTransactionID: transaction.originalID, purchaseDate: transaction.purchaseDate,
            expirationDate: transaction.expirationDate, revocationDate: transaction.revocationDate,
            ownership: transaction.ownershipType == .familyShared ? .familyShared : .purchased,
            isIntroductoryOffer: isIntroductoryOffer(transaction), isUpgraded: transaction.isUpgraded,
            verification: verification
        )
    }

    private static func isIntroductoryOffer(_ transaction: Transaction) -> Bool {
        if #available(iOS 17.2, *) {
            return transaction.offer?.type == .introductory
        }
        return transaction.offerType == .introductory
    }

    private static func statusRecord(_ status: Product.SubscriptionInfo.Status) -> SubscriptionStatusRecord? {
        let transaction = record(status.transaction)
        guard transaction.product == .annual else { return nil }
        let state: SubscriptionStatusRecord.RenewalState
        switch status.state {
        case .subscribed: state = .subscribed
        case .expired: state = .expired
        case .inBillingRetryPeriod: state = .inBillingRetryPeriod
        case .inGracePeriod: state = .inGracePeriod
        case .revoked: state = .revoked
        default: state = .expired
        }
        switch status.renewalInfo {
        case let .verified(info):
            return SubscriptionStatusRecord(
                state: state, transaction: transaction, renewalInfoVerified: true,
                gracePeriodExpirationDate: info.gracePeriodExpirationDate, willAutoRenew: info.willAutoRenew
            )
        case .unverified:
            return SubscriptionStatusRecord(state: state, transaction: transaction, renewalInfoVerified: false, willAutoRenew: false)
        }
    }

    private static func unit(_ unit: Product.SubscriptionPeriod.Unit) -> SubscriptionPeriodUnit {
        if unit == .week { return .week }
        if unit == .month { return .month }
        if unit == .year { return .year }
        return .day
    }
}
