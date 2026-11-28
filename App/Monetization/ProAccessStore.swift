import Foundation
import MonetizationKit
import Observation
import os
import StoreKit
import SwiftUI
import UIKit

/// The current Pro access for code that is not on the main actor (the import pipeline). It mirrors
/// `ProAccessStore.state` and starts out undetermined with no cached decision.
final class ProAccessSnapshot: Sendable {
    static let shared = ProAccessSnapshot()

    private struct Access: Sendable {
        var state = ProAccessState()
        /// `ProAccessStore.holdsProForOpenReader`.
        var held = false
    }

    private let access = OSAllocatedUnfairLock(initialState: Access())

    /// The resolved entitlement; for every new action (e.g. importing a Pro-only format).
    func allows(_ feature: ProFeature) -> Bool {
        access.withLock { $0.state.allows(feature) }
    }

    /// For the open reader's own behavior only (`ProFeature.readerSessionFeatures`), which keeps
    /// working until the reader closes when Pro is lost mid-reading.
    func allowsInOpenReader(_ feature: ProFeature) -> Bool {
        access.withLock { $0.state.allows(feature) || ($0.held && ProFeature.readerSessionFeatures.contains(feature)) }
    }

    var isProActive: Bool {
        access.withLock { $0.state.isProActive }
    }

    fileprivate func update(_ value: ProAccessState, held: Bool) {
        access.withLock { $0 = Access(state: value, held: held) }
    }
}

/// Pro entitlement for the UI. Create once (in `TextViewApp`), call `start()` at launch and inject
/// with `.environment(_:)`. StoreKit is used only when `ProRuntimeProbe` reports an App Store /
/// TestFlight build; only signature-level sideloads get an unconditional unlock.
@MainActor
@Observable
final class ProAccessStore {
    enum Activity: Equatable {
        case idle
        case purchasing(ProProductID)
        case restoring
    }

    enum ProductsState: Equatable {
        case idle, loading, loaded, failed
    }

    /// A one-time message after a purchase or restore.
    enum Notice: Identifiable, Equatable {
        case purchased
        case pending
        case restored
        case nothingToRestore
        case failed(String)

        var id: String {
            switch self {
            case .purchased: return "purchased"
            case .pending: return "pending"
            case .restored: return "restored"
            case .nothingToRestore: return "nothingToRestore"
            case let .failed(message): return "failed:\(message)"
            }
        }

        var message: String {
            switch self {
            case .purchased: return String(localized: "Pro가 활성화됐어요. 고마워요!")
            case .pending: return String(localized: "결제가 승인을 기다리고 있어요. 승인되면 Pro가 자동으로 켜져요.")
            case .restored: return String(localized: "구매 내역을 복원했어요.")
            case .nothingToRestore: return String(localized: "이 Apple 계정에서 복원할 Pro 구매를 찾지 못했어요.")
            case let .failed(message): return message
            }
        }
    }

    /// The store created by the app, for views hosted outside the injected environment.
    private(set) static weak var current: ProAccessStore?

    private(set) var state: ProAccessState
    private(set) var liveProducts: [ProProductID: LiveProductInfo] = [:]
    private(set) var productsState = ProductsState.idle
    private(set) var activity = Activity.idle
    var notice: Notice?
    private var refreshingStoreInstall = false
    private var establishing = false

    @ObservationIgnored private var products: [ProProductID: Product] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var probing = false
    @ObservationIgnored private var refreshWhileEstablishing = false
    @ObservationIgnored private var updatesListener: ListenerTask?
    @ObservationIgnored private var statusListener: ListenerTask?
    @ObservationIgnored private weak var privacyLock: PrivacyLockManager?
    @ObservationIgnored private var reevaluation: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let snapshot: ProAccessSnapshot

    private enum Keys {
        static let freePreview = "pro.freeModePreview"
        static let cachedAccess = "pro.cachedAccess.v1"
    }

    init(defaults: UserDefaults = .standard, snapshot: ProAccessSnapshot = .shared) {
        self.defaults = defaults
        self.snapshot = snapshot
        state = ProAccessState(cachedAccess: Self.readCachedAccess(from: defaults), now: Date())
        snapshot.update(state, held: false)
        Self.current = self
    }

    // MARK: Public API

    /// The resolved entitlement.
    var isProActive: Bool { state.isProActive }

    /// The resolved entitlement, for every new action: imports, servers, folders/tags,
    /// annotations, exports, enabling settings, sync, AI requests.
    func allows(_ feature: ProFeature) -> Bool { state.allows(feature) }

    /// For the open reader's own behavior (`ProFeature.readerSessionFeatures`: layout, rendering,
    /// auto-scroll/RSVP, read-aloud controls, hardware inputs, Bonjour remote). These keep
    /// working until the reader closes when Pro is lost mid-reading; anything else is `allows`.
    func allowsInOpenReader(_ feature: ProFeature) -> Bool {
        state.allows(feature) || (holdsProForOpenReader && ProFeature.readerSessionFeatures.contains(feature))
    }

    /// Pro was lost (refund, expiry, an enforced re-probe) while a reader was open, so that
    /// reader's session features are not rebuilt or stopped mid-reading. `status` always shows
    /// the real entitlement, and Free → Pro applies at once.
    private(set) var holdsProForOpenReader = false

    var status: EntitlementStatus { state.status }
    var runtime: RuntimeMode { state.runtime }
    /// StoreKit decides (App Store / TestFlight build).
    var isEnforced: Bool { state.runtime.isEnforced }
    var isStoreUnconfirmed: Bool { state.runtime.isStoreUnconfirmed }
    var isVerifyingStoreInstall: Bool { refreshingStoreInstall || establishing }
    /// Unsigned, ad-hoc, development-signed, hosted (LiveContainer) or simulator install.
    var isSideload: Bool { state.runtime.isSideload }
    var canPreviewFreeMode: Bool { Self.canPreviewFreeMode(in: runtime) }
    /// The unsigned-build-only "무료 모드 미리보기" switch, as it currently acts.
    var isFreePreviewEnabled: Bool { canPreviewFreeMode && state.isPreviewingFree }
    var showsProUI: Bool { runtime.showsProUI(isFreePreviewEnabled: isFreePreviewEnabled) }

    private static func canPreviewFreeMode(in runtime: RuntimeMode) -> Bool { runtime == .sideload(.unsigned) }

    var planCards: [PlanCard] {
        PaywallPresenter.cards(live: liveProducts, regionCode: Locale.current.region?.identifier)
    }

    /// The user's own annual pass is renewing, in grace or retrying billing, so "구독 관리" applies,
    /// whichever grant wins (a lifetime purchase does not stop an annual pass from renewing).
    var hasManageableSubscription: Bool { state.hasManageableSubscription }

    /// The app lock, so notices that finish asynchronously (purchase, restore) wait until it opens.
    func attach(privacyLock: PrivacyLockManager) {
        self.privacyLock = privacyLock
    }

    /// Whether a monetization presentation (notice, paywall) may show now: never over the app lock.
    var canPresent: Bool { !(privacyLock?.isLocked ?? false) }

    /// `notice`, held back while the app lock is closed.
    var presentableNotice: Notice? { canPresent ? notice : nil }

    /// Starts the runtime probe and, in enforced mode, the `Transaction.updates` listener, product
    /// and entitlement loading. Safe to call more than once; only the first call does anything.
    func start() {
        guard !started else { return }
        started = true
        scheduleReevaluation()
        Task { await bootstrap() }
    }

    /// Other runtimes neither show the switch nor apply its saved value.
    func setFreePreviewEnabled(_ enabled: Bool) {
        guard canPreviewFreeMode else { return }
        defaults.set(enabled, forKey: Keys.freePreview)
        send(.freePreviewChanged(enabled))
    }

    /// Re-reads the App Store state, e.g. when the app returns to the foreground.
    func refresh() {
        send(.clockAdvanced(Date()))
        if isStoreUnconfirmed {
            // The previous probe did not confirm the App Store install; ask again.
            Task { await bootstrap() }
            return
        }
        guard isEnforced else { return }
        Task {
            if productsState != .loaded { await refreshProducts() }
            await refreshEntitlements()
        }
    }

    func verifyStoreInstall() async {
        guard isStoreUnconfirmed, !isVerifyingStoreInstall else { return }
        refreshingStoreInstall = true
        defer { refreshingStoreInstall = false }
        do {
            let mode = try await ProRuntimeProbe.verifyStoreInstall()
            if mode.isEnforced {
                await establishEnforcement()
                return
            }
        } catch {
            if Self.isCancellation(error) { return }
        }
        notice = .failed(String(localized: "App Store 설치를 확인하지 못했어요. Apple 계정과 네트워크 연결을 확인한 뒤 다시 시도해 주세요."))
    }

    func purchase(_ id: ProProductID, using purchaseAction: PurchaseAction) async {
        guard isEnforced, activity == .idle else { return }
        if products[id] == nil { await refreshProducts() }
        guard let product = products[id] else {
            notice = .failed(String(localized: "App Store에서 상품 정보를 불러오지 못했어요. 네트워크 연결을 확인한 뒤 다시 시도해 주세요."))
            return
        }
        activity = .purchasing(id)
        defer { activity = .idle }
        do {
            let result = try await purchaseAction(product)
            switch ProStoreKitClient.complete(result) {
            case let .purchased(delivery):
                let delivered = await deliver(delivery)
                await refreshEntitlements()
                if delivered { notice = .purchased }
            case .pending:
                notice = .pending
            case .cancelled:
                break
            case .unverified:
                notice = .failed(String(localized: "App Store에서 구매를 확인하지 못했어요. 잠시 뒤 ‘구매 복원’을 눌러 주세요."))
            }
        } catch {
            if Self.isCancellation(error) { return }
            notice = .failed(String(localized: "구매를 완료하지 못했어요. 잠시 뒤 다시 시도해 주세요."))
        }
    }

    func restorePurchases() async {
        guard isEnforced, activity == .idle else { return }
        activity = .restoring
        defer { activity = .idle }
        do {
            try await ProStoreKitClient.restore()
            await refreshEntitlements()
            notice = isProActive ? .restored : .nothingToRestore
        } catch {
            if Self.isCancellation(error) { return }
            notice = .failed(String(localized: "구매 내역을 복원하지 못했어요. Apple 계정과 네트워크 연결을 확인해 주세요."))
        }
    }

    // MARK: Lifecycle

    private func bootstrap() async {
        guard !probing, !isEnforced, !isVerifyingStoreInstall else { return }
        probing = true
        defer { probing = false }
        let mode = await ProRuntimeProbe.detect()
        // An explicit check may have started while the passive App Store probe was suspended.
        guard !isEnforced, !isVerifyingStoreInstall else { return }
        guard mode.isEnforced else {
            send(.runtimeResolved(mode))
            scheduleReevaluation()
            return
        }
        await establishEnforcement()
    }

    private func establishEnforcement() async {
        // Enforcement is published only together with its first App Store decision; until then
        // the previous runtime's access rules stay in effect.
        establishing = true
        // One listener for the app's lifetime: purchases made elsewhere, renewals, Ask to Buy
        // approvals, refunds and Family Sharing changes all arrive here.
        updatesListener = ListenerTask(ProStoreKitClient.observeUpdates { [weak self] result in
            await self?.receive(update: result)
        })
        // Renewal-state changes (grace, billing retry, auto-renew off) are observed separately:
        // they are not always delivered as a transaction.
        statusListener = ListenerTask(ProStoreKitClient.observeSubscriptionStatus { [weak self] in
            await self?.refreshEntitlements()
        })
        await refreshProducts()
        // Revocations received meanwhile are already in `state.revocations`; the reducer merges
        // this read into them, never the other way round.
        let inputs = await ProStoreKitClient.readEntitlements(annual: products[.annual])
        send(.enforcementEstablished(inputs, at: Date()))
        establishing = false
        scheduleReevaluation()
        let replayed = await ProStoreKitClient.replayUnfinished { [weak self] delivery in
            _ = await self?.deliver(delivery)
        }
        let needsRefresh = refreshWhileEstablishing || replayed
        refreshWhileEstablishing = false
        if needsRefresh {
            await refreshEntitlements()
        }
    }

    private func receive(update delivery: ProStoreKitClient.Delivery) async {
        guard isEnforced else {
            // Void any cached grant immediately; replayUnfinished will deliver and acknowledge
            // this transaction once enforcement has been established.
            if delivery.record.revocationDate != nil { send(.transactionRevoked(delivery.record)) }
            return
        }
        _ = await deliver(delivery)
        await refreshEntitlements()
    }

    private func deliver(_ delivery: ProStoreKitClient.Delivery) async -> Bool {
        guard isEnforced, delivery.record.product != nil else { return false }
        // A read started before delivery cannot replace the newly applied transaction.
        refreshGeneration += 1
        let expected = send(.transactionDelivered(delivery.record, at: Date()))
        scheduleReevaluation()
        // Defaults writes are asynchronous; leave the transaction replayable if the flush fails.
        guard let expected, defaults.synchronize(),
              Self.readCachedAccess(from: defaults) == expected else { return false }
        await delivery.finish()
        return true
    }

    private func refreshProducts() async {
        guard isEnforced || establishing, productsState != .loading else { return }
        productsState = .loading
        do {
            let loaded = try await ProStoreKitClient.loadProducts()
            products = loaded.products
            liveProducts = loaded.live
            productsState = loaded.products.isEmpty ? .failed : .loaded
        } catch {
            productsState = .failed
        }
    }

    private func refreshEntitlements() async {
        guard isEnforced else {
            if establishing { refreshWhileEstablishing = true }
            return
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        send(.loadingStarted)
        let inputs = await ProStoreKitClient.readEntitlements(annual: products[.annual])
        // A newer refresh started while this one was reading; its answer wins.
        guard generation == refreshGeneration else { return }
        // Merged into the live revocations by the reducer (union, then superseded ones dropped).
        send(.entitlementsLoaded(inputs, at: Date()))
        scheduleReevaluation()
    }

    /// Re-resolves when a subscription period or grace period ends, then asks the App Store again.
    private func scheduleReevaluation() {
        reevaluation?.cancel()
        guard let date = state.nextReevaluationDate else { return }
        let delay = max(1, date.timeIntervalSinceNow + 1)
        reevaluation = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.send(.clockAdvanced(Date()))
            await self.refreshEntitlements()
        }
    }

    @discardableResult
    private func send(_ event: ProAccessEvent) -> CachedAccess? {
        // The reader saw Pro if the entitlement was active or already held for it.
        let wasActive = state.isProActive || holdsProForOpenReader
        var updated = state
        updated.apply(event)
        if updated.runtime != state.runtime {
            updated.apply(.freePreviewChanged(
                Self.canPreviewFreeMode(in: updated.runtime) && defaults.bool(forKey: Keys.freePreview)
            ))
        }
        let cacheToPersist = updated.cacheToPersist
        var expected = cacheToPersist ?? updated.cachedAccess
        if let cache = cacheToPersist, cache != updated.cachedAccess {
            if let data = try? JSONEncoder().encode(cache) {
                defaults.set(data, forKey: Keys.cachedAccess)
                updated.apply(.cacheRestored(cache))
            } else {
                expected = nil
            }
        }
        state = updated
        if case .freePreviewChanged = event {
            // The user's own switch applies at once.
            holdsProForOpenReader = false
        } else if state.isProActive {
            holdsProForOpenReader = false
        } else if wasActive && Self.readerIsOpen {
            if !holdsProForOpenReader {
                holdsProForOpenReader = true
                releaseHoldWhenReaderCloses()
            }
        } else {
            holdsProForOpenReader = false
        }
        snapshot.update(state, held: holdsProForOpenReader)
        return expected
    }

    private static func readCachedAccess(from defaults: UserDefaults) -> CachedAccess? {
        defaults.data(forKey: Keys.cachedAccess).flatMap { try? JSONDecoder().decode(CachedAccess.self, from: $0) }
    }

    /// A reader is open (every reader registers with the command center while it is shown).
    private static var readerIsOpen: Bool { ReaderCommandCenter.shared.status.hasActiveReader }

    /// Ends `holdsProForOpenReader` once no reader is open any more.
    private func releaseHoldWhenReaderCloses() {
        guard holdsProForOpenReader else { return }
        let open = withObservationTracking {
            Self.readerIsOpen
        } onChange: {
            Task { @MainActor [weak self] in self?.releaseHoldWhenReaderCloses() }
        }
        guard !open else { return }
        holdsProForOpenReader = false
        snapshot.update(state, held: false)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case StoreKitError.userCancelled = error { return true }
        return false
    }
}

/// Cancels the wrapped listener when the owner goes away.
private final class ListenerTask {
    let task: Task<Void, Never>

    init(_ task: Task<Void, Never>) {
        self.task = task
    }

    deinit { task.cancel() }
}
