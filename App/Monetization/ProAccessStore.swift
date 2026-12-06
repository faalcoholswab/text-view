import Foundation
import MonetizationKit
import Observation
import os
import StoreKit
import SwiftUI
import UIKit

final class ProAccessSnapshot: Sendable {
    static let shared = ProAccessSnapshot()

    private struct Access: Sendable {
        var state = ProAccessState()
        var held = false
    }

    private let access = OSAllocatedUnfairLock(initialState: Access())

    func allows(_ feature: ProFeature) -> Bool {
        access.withLock { $0.state.allows(feature) }
    }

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

    var isProActive: Bool { state.isProActive }

    func allows(_ feature: ProFeature) -> Bool { state.allows(feature) }

    func allowsInOpenReader(_ feature: ProFeature) -> Bool {
        state.allows(feature) || (holdsProForOpenReader && ProFeature.readerSessionFeatures.contains(feature))
    }

    private(set) var holdsProForOpenReader = false

    var status: EntitlementStatus { state.status }
    var runtime: RuntimeMode { state.runtime }
    var isEnforced: Bool { state.runtime.isEnforced }
    var isStoreUnconfirmed: Bool { state.runtime.isStoreUnconfirmed }
    var isVerifyingStoreInstall: Bool { refreshingStoreInstall || establishing }
    var isSideload: Bool { state.runtime.isSideload }
    var canPreviewFreeMode: Bool { Self.canPreviewFreeMode(in: runtime) }
    var isFreePreviewEnabled: Bool { canPreviewFreeMode && state.isPreviewingFree }
    var showsProUI: Bool { runtime.showsProUI(isFreePreviewEnabled: isFreePreviewEnabled) }

    private static func canPreviewFreeMode(in runtime: RuntimeMode) -> Bool { runtime == .sideload(.unsigned) }

    var planCards: [PlanCard] {
        PaywallPresenter.cards(live: liveProducts, regionCode: Locale.current.region?.identifier)
    }

    var hasManageableSubscription: Bool { state.hasManageableSubscription }

    func attach(privacyLock: PrivacyLockManager) {
        self.privacyLock = privacyLock
    }

    var canPresent: Bool { !(privacyLock?.isLocked ?? false) }

    var presentableNotice: Notice? { canPresent ? notice : nil }

    func start() {
        guard !started else { return }
        started = true
        scheduleReevaluation()
        Task { await bootstrap() }
    }

    func setFreePreviewEnabled(_ enabled: Bool) {
        guard canPreviewFreeMode else { return }
        defaults.set(enabled, forKey: Keys.freePreview)
        send(.freePreviewChanged(enabled))
    }

    func refresh() {
        send(.clockAdvanced(Date()))
        if isStoreUnconfirmed {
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

    private func bootstrap() async {
        guard !probing, !isEnforced, !isVerifyingStoreInstall else { return }
        probing = true
        defer { probing = false }
        let mode = await ProRuntimeProbe.detect()
        guard !isEnforced, !isVerifyingStoreInstall else { return }
        guard mode.isEnforced else {
            send(.runtimeResolved(mode))
            scheduleReevaluation()
            return
        }
        await establishEnforcement()
    }

    private func establishEnforcement() async {
        establishing = true
        updatesListener = ListenerTask(ProStoreKitClient.observeUpdates { [weak self] result in
            await self?.receive(update: result)
        })
        statusListener = ListenerTask(ProStoreKitClient.observeSubscriptionStatus { [weak self] in
            await self?.refreshEntitlements()
        })
        await refreshProducts()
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
            if delivery.record.revocationDate != nil { send(.transactionRevoked(delivery.record)) }
            return
        }
        _ = await deliver(delivery)
        await refreshEntitlements()
    }

    private func deliver(_ delivery: ProStoreKitClient.Delivery) async -> Bool {
        guard isEnforced, delivery.record.product != nil else { return false }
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
        guard generation == refreshGeneration else { return }
        send(.entitlementsLoaded(inputs, at: Date()))
        scheduleReevaluation()
    }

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

    private static var readerIsOpen: Bool { ReaderCommandCenter.shared.status.hasActiveReader }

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

private final class ListenerTask {
    let task: Task<Void, Never>

    init(_ task: Task<Void, Never>) {
        self.task = task
    }

    deinit { task.cancel() }
}
