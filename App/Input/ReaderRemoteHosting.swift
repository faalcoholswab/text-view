import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

extension ReaderRemoteLifetimePolicy.Scene {
    init(_ phase: ScenePhase) {
        switch phase {
        case .active: self = .active
        case .inactive: self = .inactive
        case .background: self = .background
        @unknown default: self = .background
        }
    }
}

extension ReaderRemoteLifetimePolicy {
    @MainActor
    init(phase: ScenePhase, proAccess: ProAccessStore?, isLocked: Bool) {
        self.init(
            scene: .init(phase),
            hostingAllowed: ReaderRemoteHostPreference.shared.isEnabled && proAccess?.allowsInOpenReader(.bonjourRemote) == true,
            isLocked: isLocked
        )
    }
}

extension View {
    @MainActor
    func readerRemoteHosting(privacyLock: PrivacyLockManager, proAccess: ProAccessStore) -> some View {
        modifier(ReaderRemoteHosting(privacyLock: privacyLock, proAccess: proAccess))
    }
}

@MainActor
private struct ReaderRemoteHosting: ViewModifier {
    let privacyLock: PrivacyLockManager
    let proAccess: ProAccessStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var didEnableHost = false
    @State private var pairingNoticePresenter = PairingNoticePresenter()

    func body(content: Content) -> some View {
        let policy = ReaderRemoteLifetimePolicy(phase: scenePhase, proAccess: proAccess, isLocked: privacyLock.isLocked)
        let pendingNotice = didEnableHost && scenePhase == .active && !privacyLock.isLocked
            ? ReaderRemoteHost.shared.pairingNotices.first : nil
        content
            .onChange(of: policy.keepsHostAlive, initial: true) { _, enabled in
                if enabled { didEnableHost = true }
                guard didEnableHost else { return }
                ReaderRemoteHost.shared.update(policy)
            }
            .onChange(of: pendingNotice, initial: true) { _, device in
                pairingNoticePresenter.update(device)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIWindow.didBecomeKeyNotification)) { _ in
                pairingNoticePresenter.update(pendingNotice)
            }
    }
}

@MainActor
private final class PairingNoticePresenter {
    private var device: ReaderRemotePairedDevice?
    private weak var alert: UIAlertController?
    private var failedRevocationID: String?
    private var waitingForTransition = false

    func update(_ device: ReaderRemotePairedDevice?) {
        self.device = device
        guard device != nil else { return }
        Task { @MainActor [weak self] in self?.presentNotice() }
    }

    private func presentNotice() {
        guard let device, !waitingForTransition else { return }
        let host = ReaderRemoteHost.shared
        guard host.pairingNotices.first == device else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first { $0.isKeyWindow && $0.windowLevel == .normal }
        guard let root = window?.rootViewController else { return }
        var presenter = root
        while let next = presenter.presentedViewController { presenter = next }
        if let transition = presenter.transitionCoordinator {
            waitingForTransition = transition.animate(alongsideTransition: nil) { [weak self] _ in
                Task { @MainActor in
                    self?.waitingForTransition = false
                    self?.presentNotice()
                }
            }
            if waitingForTransition { return }
        }
        guard alert?.presentingViewController == nil else { return }

        let name = device.name.isEmpty ? "이름 없는 리모컨" : device.name
        let failure = failedRevocationID == device.id
        let notice = UIAlertController(
            title: failure ? "페어링을 해제하지 못했어요" : "새 리모컨이 페어링됐어요",
            message: failure
                ? "‘\(name)’의 페어링 정보를 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요."
                : "‘\(name)’에서 이 기기를 조작할 수 있어요. 모르는 기기라면 페어링을 해제해 주세요.",
            preferredStyle: .alert
        )
        if host.pairedDevices.contains(where: { $0.id == device.id }) {
            notice.addAction(UIAlertAction(title: "페어링 해제", style: .destructive) { [weak self] _ in
                if host.revoke(device.id) {
                    host.dismissPairingNotice(device.id)
                } else {
                    self?.failedRevocationID = device.id
                    Task { @MainActor in self?.presentNotice() }
                }
            })
        }
        notice.addAction(UIAlertAction(title: "확인", style: .cancel) { _ in host.dismissPairingNotice(device.id) })
        alert = notice
        presenter.present(notice, animated: true)
    }
}
