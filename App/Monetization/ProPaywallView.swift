import DesignSystem
import MonetizationKit
import StoreKit
import SwiftUI

/// The full upgrade screen: lifetime first (recommended, early bird), then the annual pass with
/// its free trial, Family Sharing, restore and subscription management. Push it inside a
/// `NavigationStack`; it only ever appears after the user asks for it.
@MainActor
struct ProPaywallView: View {
    /// The feature that led here, highlighted in the list.
    var highlight: ProFeature?

    @Environment(ProAccessStore.self) private var injected: ProAccessStore?
    @Environment(\.purchase) private var purchase
    @Environment(\.dismiss) private var dismiss
    @State private var showsManageSubscriptions = false

    init(highlight: ProFeature? = nil) {
        self.highlight = highlight
    }

    var body: some View {
        if let store = injected ?? ProAccessStore.current {
            content(store)
        } else {
            ContentUnavailableView("Pro 정보를 불러오지 못했어요", systemImage: "exclamationmark.triangle")
        }
    }

    private func content(_ store: ProAccessStore) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ReadingSpacing.gutter) {
                header
                ProStatusBanner(store: store)
                if store.isSideload && !store.isFreePreviewEnabled {
                    Label("이 설치 방식에서는 App Store 결제를 쓰지 않아요. 모든 Pro 기능이 이미 열려 있어요.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                let cards = store.planCards
                ForEach(cards) { card in
                    PlanCardView(
                        card: card, store: store,
                        buy: { Task { await store.purchase(card.id, using: purchase) } }
                    )
                }
                if let annual = cards.first(where: { $0.billing == .yearly }) {
                    renewalDisclosure(annual)
                }
                legalLinks
                Label("가족 공유를 지원해요. 가족 구성원도 추가 결제 없이 Pro를 함께 써요.", systemImage: "person.2.fill")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                features
                freeForever
                actions(store)
                if store.canPreviewFreeMode {
                    freePreview(store)
                }
            }
            .padding(ReadingSpacing.gutter)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(Text(verbatim: "Text View Pro"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("닫기") { dismiss() }
            }
        }
        .manageSubscriptionsSheet(isPresented: $showsManageSubscriptions)
        .alert(
            Text(verbatim: "Text View Pro"),
            // A purchase or restore can finish after the app lock closed; its notice waits.
            isPresented: Binding(get: { store.presentableNotice != nil }, set: { if !$0 { store.notice = nil } }),
            presenting: store.presentableNotice
        ) { _ in
            Button("확인", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
        .task { store.refresh() }
    }

    /// The auto-renewal terms App Review requires next to a subscription's purchase button.
    private func renewalDisclosure(_ annual: PlanCard) -> some View {
        let price = PlanCardView.text(annual.price)
        return Group {
            if let days = annual.freeTrialDays {
                Text("연간 패스: \(days)일 무료 체험 후 1년에 \(price)가 Apple 계정으로 청구돼요. 체험 기간이 끝나기 최소 24시간 전까지 해지하면 요금이 청구되지 않아요. 이후 현재 기간이 끝나기 최소 24시간 전까지 해지하지 않으면 같은 가격으로 1년마다 자동 갱신돼요. 구독은 설정 앱 > Apple 계정 > 구독에서 관리하거나 해지할 수 있어요.")
            } else {
                Text("연간 패스: 1년에 \(price)가 Apple 계정으로 청구돼요. 현재 기간이 끝나기 최소 24시간 전까지 해지하지 않으면 같은 가격으로 1년마다 자동 갱신돼요. 구독은 설정 앱 > Apple 계정 > 구독에서 관리하거나 해지할 수 있어요.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Terms of Use (Apple's standard EULA) and the in-app privacy policy.
    private var legalLinks: some View {
        HStack(spacing: ReadingSpacing.gutter) {
            Link(destination: Self.termsOfUse) {
                Text("이용 약관 (EULA)")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .accessibilityHint("Apple 표준 최종 사용자 사용권 계약을 Safari에서 열어요.")
            NavigationLink {
                PrivacyPolicyView()
            } label: {
                Text("개인정보 처리방침")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
        }
        .font(.footnote.weight(.semibold))
    }

    static let termsOfUse = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!

    private func freePreview(_ store: ProAccessStore) -> some View {
        DisclosureGroup("설치 미리보기") {
            ProFreePreviewToggle(store: store)
                .padding(.top, ReadingSpacing.compact)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            Text("한 번 사면 평생, 내 서재는 끝까지 무료")
                .font(.title.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text("더 넓은 포맷, NAS 스트리밍, iCloud 동기화, 프로 독서 도구와 온디바이스 AI를 한 번에 열어요.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label("광고 0% · 트래커 0%", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.vertical, ReadingSpacing.tight)
                .background(Color.green.opacity(0.15), in: Capsule())
        }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.item) {
            Text("Pro에 들어 있는 기능")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(ProFeatureGroup.allCases) { group in
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    Text(group.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(group.features) { feature in
                        Label {
                            Text(feature.title)
                                .fontWeight(feature == highlight ? .bold : .regular)
                        } icon: {
                            Image(systemName: feature.systemImage)
                                .foregroundStyle(feature == highlight ? Color.orange : Color.accentColor)
                        }
                        .font(.subheadline)
                    }
                }
            }
        }
    }

    private var freeForever: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text("무료로 계속 쓰는 기능")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(FreeCapability.allCases.compactMap(\.paywallTitle).joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func actions(_ store: ProAccessStore) -> some View {
        if store.isStoreUnconfirmed {
            ProVerifyStoreInstallButton(store: store)
        } else if store.isEnforced {
            VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                Button {
                    Task { await store.restorePurchases() }
                } label: {
                    HStack {
                        Label("구매 복원", systemImage: "arrow.clockwise")
                        if store.activity == .restoring { ProgressView() }
                    }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
                .disabled(store.activity != .idle)
                if store.hasManageableSubscription {
                    Button {
                        showsManageSubscriptions = true
                    } label: {
                        Label("구독 관리", systemImage: "creditcard")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                }
            }
        }
    }
}

@MainActor
struct ProVerifyStoreInstallButton: View {
    let store: ProAccessStore

    var body: some View {
        Button {
            Task { await store.verifyStoreInstall() }
        } label: {
            HStack {
                Label("App Store 설치 확인", systemImage: "checkmark.shield")
                if store.isVerifyingStoreInstall { ProgressView() }
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
        }
        .disabled(store.isVerifyingStoreInstall)
    }
}

/// The current entitlement, shown above the plans when it says something useful.
private struct ProStatusBanner: View {
    let store: ProAccessStore

    var body: some View {
        let status = store.status
        switch status {
        case .free(.neverPurchased), .unknown, .loading:
            EmptyView()
        default:
            VStack(alignment: .leading, spacing: 2) {
                Text(ProStatusText.title(status))
                    .font(.subheadline.weight(.semibold))
                if let detail = ProStatusText.detail(status) {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(ReadingSpacing.item)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }
}

@MainActor
private struct PlanCardView: View {
    let card: PlanCard
    let store: ProAccessStore
    let buy: () -> Void

    private var grant: ProGrant? {
        if case let .pro(grant) = store.status { return grant }
        return nil
    }

    /// Already covered: a lifetime grant covers everything; an annual grant covers the annual card.
    private var isOwned: Bool {
        guard let grant else { return false }
        return grant.product == .lifetime || card.id == .annual
    }

    private var isBusy: Bool { store.activity == .purchasing(card.id) }

    private var canBuy: Bool {
        store.isEnforced && card.isPurchasable && !isOwned && store.activity == .idle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            HStack(spacing: ReadingSpacing.compact) {
                (card.billing == .oneTime ? Text("평생 소장") : Text("연간 패스"))
                    .font(.title3.weight(.bold))
                ForEach(card.badges, id: \.self) { badge in
                    switch badge {
                    case .recommended: badgeView("추천", tint: .orange)
                    case .earlyBird: badgeView("얼리버드", tint: .pink)
                    }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: ReadingSpacing.compact) {
                priceText
                    .font(.title.weight(.heavy).monospacedDigit())
                if let regular = card.regularPrice {
                    Text(verbatim: Self.text(regular))
                        .strikethrough()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("정가 \(Self.text(regular))"))
                }
            }
            (card.billing == .oneTime
                ? Text("한 번 결제로 모든 Pro 기능을 평생 써요. 앞으로 추가되는 Pro 기능도 포함돼요.")
                : Text("가볍게 써 보고 싶을 때. 언제든 해지할 수 있어요."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let days = card.freeTrialDays, !isOwned {
                Label("\(days)일 무료 체험", systemImage: "gift")
                    .font(.subheadline.weight(.semibold))
            }
            if card.isFamilyShareable {
                Label("가족 공유 지원", systemImage: "person.2")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button(action: buy) {
                HStack {
                    Spacer()
                    if isBusy { ProgressView().tint(.white) }
                    Text(buttonTitle)
                        .font(.headline)
                    Spacer()
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .buttonStyle(.borderedProminent)
            .tint(card.isRecommended ? Color.orange : Color.accentColor)
            .disabled(!canBuy)
        }
        .padding(ReadingSpacing.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            if card.isRecommended {
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.orange, lineWidth: 2)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var priceText: Text {
        let price = Self.text(card.price)
        return card.billing == .oneTime ? Text(verbatim: price) : Text("연 \(price)")
    }

    private var buttonTitle: LocalizedStringKey {
        if isOwned { return "사용 중" }
        if store.isEnforced && !card.isPurchasable {
            return store.productsState == .loading ? "가격 불러오는 중" : "지금은 구매할 수 없어요"
        }
        if card.billing == .oneTime { return "평생 소장 구매" }
        if let days = card.freeTrialDays { return "\(days)일 무료로 시작" }
        return "연간 패스 시작"
    }

    private func badgeView(_ title: LocalizedStringKey, tint: Color) -> some View {
        Text(title)
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint, in: Capsule())
    }

    static func text(_ label: PriceLabel) -> String {
        switch label {
        case let .live(text): return text
        case let .reference(price): return price.amount.formatted(.currency(code: price.currencyCode))
        }
    }
}
