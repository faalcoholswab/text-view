import Foundation

/// The two App Store products that unlock Pro. Raw values are the App Store Connect product IDs.
public enum ProProductID: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case lifetime = "com.local.textview.pro.lifetime"
    case annual = "com.local.textview.pro.annual"

    public var id: String { rawValue }

    public var kind: ProProductKind {
        switch self {
        case .lifetime: return .nonConsumable
        case .annual: return .autoRenewable
        }
    }

    public init?(productID: String) {
        self.init(rawValue: productID)
    }
}

public enum ProProductKind: String, Sendable, Hashable, Codable {
    case nonConsumable
    case autoRenewable
}

/// A price in one currency. `amount` is in major units (₩9,900 → 9900, $6.99 → 6.99).
public struct ReferencePrice: Sendable, Hashable, Codable {
    public var amount: Decimal
    public var currencyCode: String

    public init(amount: Decimal, currencyCode: String) {
        self.amount = amount
        self.currencyCode = currencyCode.uppercased()
    }

    public static func krw(_ amount: Int) -> ReferencePrice {
        ReferencePrice(amount: Decimal(amount), currencyCode: "KRW")
    }

    /// `cents` avoids binary floating point: 699 → 6.99.
    public static func usd(cents: Int) -> ReferencePrice {
        ReferencePrice(amount: Decimal(cents) / 100, currencyCode: "USD")
    }
}

/// Prices for every reference currency; the App Store price of the user's storefront wins at runtime.
public struct ReferencePriceList: Sendable, Hashable, Codable {
    public var prices: [ReferencePrice]

    public init(_ prices: [ReferencePrice]) {
        self.prices = prices
    }

    public func price(currencyCode: String) -> ReferencePrice? {
        let code = currencyCode.uppercased()
        return prices.first { $0.currencyCode == code }
    }

    /// The list price shown before StoreKit answers: KRW for Korea, USD everywhere else.
    public func fallback(regionCode: String?) -> ReferencePrice? {
        let preferred = regionCode?.uppercased() == "KR" ? "KRW" : "USD"
        return price(currencyCode: preferred) ?? prices.first
    }
}

/// A launch price below the regular lifetime price (an App Store Connect price schedule, not an
/// introductory offer: non-consumables cannot have one).
public struct EarlyBirdOffer: Sendable, Hashable, Codable {
    public var prices: ReferencePriceList

    public init(prices: ReferencePriceList) {
        self.prices = prices
    }
}

/// An auto-renewable subscription's introductory free trial.
public struct FreeTrialOffer: Sendable, Hashable, Codable {
    public var days: Int

    public init(days: Int) {
        self.days = days
    }
}

public struct ProProduct: Sendable, Hashable, Codable, Identifiable {
    public var id: ProProductID
    public var regularPrices: ReferencePriceList
    public var isRecommended: Bool
    public var isFamilyShareable: Bool
    public var earlyBird: EarlyBirdOffer?
    public var freeTrial: FreeTrialOffer?

    public var kind: ProProductKind { id.kind }

    public init(
        id: ProProductID, regularPrices: ReferencePriceList, isRecommended: Bool, isFamilyShareable: Bool,
        earlyBird: EarlyBirdOffer? = nil, freeTrial: FreeTrialOffer? = nil
    ) {
        self.id = id
        self.regularPrices = regularPrices
        self.isRecommended = isRecommended
        self.isFamilyShareable = isFamilyShareable
        self.earlyBird = earlyBird
        self.freeTrial = freeTrial
    }
}

/// The product line-up from the product plan (section 1.3): lifetime first and recommended.
public struct ProCatalog: Sendable, Hashable, Codable {
    public var products: [ProProduct]

    public init(products: [ProProduct]) {
        self.products = products
    }

    public func product(_ id: ProProductID) -> ProProduct? {
        products.first { $0.id == id }
    }

    public var productIDs: [String] { products.map(\.id.rawValue) }

    public static let subscriptionGroupName = "Text View Pro"

    public static let standard = ProCatalog(products: [
        ProProduct(
            id: .lifetime,
            regularPrices: ReferencePriceList([.krw(24_900), .usd(cents: 1_999)]),
            isRecommended: true,
            isFamilyShareable: true,
            earlyBird: EarlyBirdOffer(prices: ReferencePriceList([.krw(16_900), .usd(cents: 1_299)]))
        ),
        ProProduct(
            id: .annual,
            regularPrices: ReferencePriceList([.krw(9_900), .usd(cents: 699)]),
            isRecommended: false,
            isFamilyShareable: true,
            freeTrial: FreeTrialOffer(days: 14)
        ),
    ])
}
