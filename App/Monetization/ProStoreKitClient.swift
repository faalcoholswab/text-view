import Foundation
import MonetizationKit
import StoreKit

// Do not call StoreKit from sideloaded or hosted processes.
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
        case pending
        case cancelled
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

    // A failed status lookup is not “no subscription”; keep grace and billing-retry grants.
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

    static func complete(_ result: Product.PurchaseResult) -> PurchaseOutcome {
        switch result {
        case let .success(verification):
            switch verification {
            case let .verified(transaction):
                return .purchased(delivery(transaction))
            case .unverified:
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

    // StoreKit renewal changes do not always arrive as transactions.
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
