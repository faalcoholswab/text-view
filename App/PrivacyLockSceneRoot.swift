import SwiftUI
import UIKit

@MainActor
struct PrivacyLockSceneRoot<Content: View>: View {
    let privacyLock: PrivacyLockManager
    @ViewBuilder let content: () -> Content
    @State private var hasRevealedContent = false

    var body: some View {
        ZStack {
            if hasRevealedContent || !privacyLock.isLocked {
                content()
            } else {
                Color(uiColor: .systemBackground).ignoresSafeArea()
            }
        }
        .background {
            PrivacyLockWindowBridge(
                privacyLock: privacyLock, isEnabled: privacyLock.isEnabled, isLocked: privacyLock.isLocked,
                checkedInitialStorage: privacyLock.checkedInitialStorage
            )
        }
        .onChange(of: privacyLock.isLocked, initial: true) { _, locked in
            // Never mount content before the first unlock, but keep presentations intact thereafter.
            if !locked { hasRevealedContent = true }
        }
    }
}

@MainActor
private struct PrivacyLockWindowBridge: UIViewRepresentable {
    let privacyLock: PrivacyLockManager
    let isEnabled: Bool
    let isLocked: Bool
    let checkedInitialStorage: Bool

    func makeCoordinator() -> PrivacyLockWindowCoordinator {
        PrivacyLockWindowCoordinator(privacyLock: privacyLock)
    }

    func makeUIView(context: Context) -> PrivacyLockWindowAnchor {
        let view = PrivacyLockWindowAnchor()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: PrivacyLockWindowAnchor, context: Context) {
        context.coordinator.refresh()
    }

    static func dismantleUIView(_ view: PrivacyLockWindowAnchor, coordinator: PrivacyLockWindowCoordinator) {
        coordinator.detach()
    }
}

@MainActor
private final class PrivacyLockWindowAnchor: UIView {
    weak var coordinator: PrivacyLockWindowCoordinator?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window { coordinator?.attach(to: window) }
    }
}

@MainActor
private final class PrivacyLockWindowCoordinator: NSObject {
    private enum Presentation { case shield, lock }

    private let privacyLock: PrivacyLockManager
    private weak var sourceWindow: UIWindow?
    private weak var scene: UIWindowScene?
    private weak var priorKeyWindow: UIWindow?
    private var overlayWindow: UIWindow?
    private var presentation: Presentation?
    private var active = false
    private var accessibilityStates: [ObjectIdentifier: (window: UIWindow, wasHidden: Bool)] = [:]

    init(privacyLock: PrivacyLockManager) {
        self.privacyLock = privacyLock
    }

    func attach(to source: UIWindow) {
        guard let windowScene = source.windowScene else { return }
        guard scene !== windowScene else {
            sourceWindow = source
            refresh()
            return
        }
        detach()
        sourceWindow = source
        scene = windowScene
        active = windowScene.activationState == .foregroundActive
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willDeactivate(_:)), name: UIScene.willDeactivateNotification, object: windowScene)
        center.addObserver(self, selector: #selector(didEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: windowScene)
        center.addObserver(self, selector: #selector(didActivate(_:)), name: UIScene.didActivateNotification, object: windowScene)
        center.addObserver(self, selector: #selector(didDisconnect(_:)), name: UIScene.didDisconnectNotification, object: windowScene)
        center.addObserver(self, selector: #selector(windowDidBecomeKey(_:)), name: UIWindow.didBecomeKeyNotification, object: nil)
        refresh()
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        dismissOverlay()
        sourceWindow = nil
        scene = nil
        active = false
    }

    @objc private func willDeactivate(_ notification: Notification) {
        active = false
        // The opaque cover must be installed synchronously, before UIKit snapshots this scene.
        refresh()
    }

    @objc private func didEnterBackground(_ notification: Notification) {
        active = false
        privacyLock.sceneDidEnterBackground()
        refresh()
    }

    @objc private func didActivate(_ notification: Notification) {
        active = true
        privacyLock.retryStorage()
        refresh()
    }

    @objc private func didDisconnect(_ notification: Notification) { detach() }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard active, presentation == .lock, let sourceWindow, let overlayWindow, !overlayWindow.isHidden,
              (notification.object as? UIWindow) === sourceWindow else { return }
        overlayWindow.makeKey()
    }

    func refresh() {
        guard let scene else { return }
        let next: Presentation
        if !privacyLock.checkedInitialStorage || (!active && (privacyLock.isEnabled || privacyLock.isLocked)) {
            next = .shield
        } else if privacyLock.isLocked {
            next = .lock
        } else {
            dismissOverlay()
            return
        }

        let window: UIWindow
        if let overlayWindow {
            window = overlayWindow
        } else {
            priorKeyWindow = scene.windows.first(where: \.isKeyWindow) ?? sourceWindow
            priorKeyWindow?.endEditing(true)
            window = UIWindow(windowScene: scene)
            // A scene window sits above every presentation in the content window, including full-screen readers.
            window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
            window.backgroundColor = .systemBackground
            window.accessibilityViewIsModal = true
            overlayWindow = window
        }

        for other in scene.windows where other !== window {
            let id = ObjectIdentifier(other)
            if accessibilityStates[id] == nil {
                accessibilityStates[id] = (other, other.accessibilityElementsHidden)
                other.accessibilityElementsHidden = true
            }
        }

        let isNewPresentation = presentation != next
        if isNewPresentation {
            presentation = next
            let controller: UIViewController
            switch next {
            case .shield:
                controller = UIViewController()
                controller.view.accessibilityElementsHidden = true
            case .lock:
                controller = UIHostingController(rootView: PrivacyLockOverlayView().environment(privacyLock))
            }
            controller.view.backgroundColor = .systemBackground
            controller.view.accessibilityViewIsModal = true
            window.rootViewController = controller
        }

        window.isHidden = false
        if next == .lock {
            if !window.isKeyWindow { window.makeKey() }
            if isNewPresentation { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        }
    }

    private func dismissOverlay() {
        guard let window = overlayWindow else { return }
        let restoreKeyWindow = window.isKeyWindow && active
        overlayWindow = nil
        presentation = nil
        window.isHidden = true
        window.rootViewController = nil
        for entry in accessibilityStates.values {
            entry.window.accessibilityElementsHidden = entry.wasHidden
        }
        accessibilityStates.removeAll()
        if restoreKeyWindow {
            (priorKeyWindow ?? sourceWindow)?.makeKey()
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        priorKeyWindow = nil
    }
}
