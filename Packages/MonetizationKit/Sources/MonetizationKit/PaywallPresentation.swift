import Foundation

/// What StoreKit reported for one product (`Product` fields), when it answered.
public struct LiveProductInfo: Sendable, Hashable {
    public var product: ProProductID
    /// `Product.displayPrice`, already formatted for the storefront.
    public var displayPrice: String
    public var price: Decimal
    public var currencyCode: String
    public var isFamilyShareable: Bool
    /// Days of the introductory free trial StoreKit reports (nil when there is none).
    public var freeTrialDays: Int?
    /// `SubscriptionInfo.isEligibleForIntroOffer`; nil when unknown.
    public var isEligibleForIntroOffer: Bool?

    public init(
        product: ProProductID, displayPrice: String, price: Decimal, currencyCode: String,
        isFamilyShareable: Bool, freeTrialDays: Int? = nil, isEligibleForIntroOffer: Bool? = nil
    ) {
        self.product = product
        self.displayPrice = displayPrice
        self.price = price
        self.currencyCode = currencyCode.uppercased()
        self.isFamilyShareable = isFamilyShareable
        self.freeTrialDays = freeTrialDays
        self.isEligibleForIntroOffer = isEligibleForIntroOffer
    }
}

/// A price to show: StoreKit's formatted string, or a reference amount the app formats.
public enum PriceLabel: Sendable, Hashable {
    case live(String)
    case reference(ReferencePrice)
}

/// One plan card on the paywall, already ordered and decorated.
public struct PlanCard: Sendable, Hashable, Identifiable {
    public enum Billing: Sendable, Hashable {
        case oneTime
        case yearly
    }

    public enum Badge: Sendable, Hashable {
        case recommended
        case earlyBird
    }

    public var id: ProProductID
    public var billing: Billing
    public var price: PriceLabel
    /// The regular price struck through next to a lower early-bird price.
    public var regularPrice: PriceLabel?
    public var badges: [Badge]
    /// Shown only when StoreKit confirms the user is eligible for the trial.
    public var freeTrialDays: Int?
    public var isFamilyShareable: Bool
    public var isRecommended: Bool
    /// StoreKit returned the product, so it can be bought now.
    public var isPurchasable: Bool
}

public enum PaywallPresenter {
    /// Lifetime first (recommended), then annual. Live StoreKit data wins over reference prices.
    public static func cards(
        catalog: ProCatalog = .standard, live: [ProProductID: LiveProductInfo], regionCode: String?
    ) -> [PlanCard] {
        catalog.products
            .sorted { lhs, rhs in
                if lhs.isRecommended != rhs.isRecommended { return lhs.isRecommended }
                return lhs.kind == .nonConsumable && rhs.kind != .nonConsumable
            }
            .compactMap { card(for: $0, live: live[$0.id], regionCode: regionCode) }
    }

    static func card(for product: ProProduct, live: LiveProductInfo?, regionCode: String?) -> PlanCard? {
        var badges: [PlanCard.Badge] = product.isRecommended ? [.recommended] : []
        let price: PriceLabel
        var regular: PriceLabel?
        let usableLive: LiveProductInfo? = live.flatMap { info in
            info.price > 0 && !info.displayPrice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? info : nil
        }
        let references = ReferencePriceList(product.regularPrices.prices.filter { $0.amount > 0 })
        if let live = usableLive {
            price = .live(live.displayPrice)
            // Early bird is whatever the App Store currently charges below the regular reference.
            if product.earlyBird != nil, let reference = references.price(currencyCode: live.currencyCode),
               live.price < reference.amount {
                badges.append(.earlyBird)
                regular = .reference(reference)
            }
        } else if let reference = references.fallback(regionCode: regionCode) {
            price = .reference(reference)
        } else {
            // The view renders a price in every card and in the annual renewal disclosure.
            return nil
        }
        return PlanCard(
            id: product.id,
            billing: product.kind == .nonConsumable ? .oneTime : .yearly,
            price: price,
            regularPrice: regular,
            badges: badges,
            freeTrialDays: usableLive?.isEligibleForIntroOffer == true ? usableLive?.freeTrialDays : nil,
            isFamilyShareable: usableLive?.isFamilyShareable ?? product.isFamilyShareable,
            isRecommended: product.isRecommended,
            isPurchasable: usableLive != nil
        )
    }

    /// Days in a StoreKit subscription period (`value` × `unit`), for a free-trial label.
    public static func days(periodValue: Int, unit: SubscriptionPeriodUnit) -> Int {
        switch unit {
        case .day: return periodValue
        case .week: return periodValue * 7
        case .month: return periodValue * 30
        case .year: return periodValue * 365
        }
    }
}

public enum SubscriptionPeriodUnit: String, Sendable, Hashable {
    case day, week, month, year
}
