import MonetizationKit
import SwiftUI

extension View {
    /// Runs the Bonjour remote host while this device allows it, Pro includes it, the scene is in
    /// front, and the app lock is open (a locked app must not be controlled or describe the open book).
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

    func body(content: Content) -> some View {
        // A host enabled during a Pro period stays configured but stops advertising without Pro.
        let enabled = ReaderRemoteHostPreference.shared.isEnabled && proAccess.allowsInOpenReader(.bonjourRemote)
            && scenePhase == .active && !privacyLock.isLocked
        content.onChange(of: enabled, initial: true) { _, enabled in
            if enabled { didEnableHost = true }
            // Avoid touching the host Keychain item on launch when remote hosting is off.
            guard didEnableHost else { return }
            ReaderRemoteHost.shared.update(enabled: enabled)
        }
    }
}
