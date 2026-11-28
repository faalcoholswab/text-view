import SwiftUI

@MainActor
struct PrivacyLockCountdown<Content: View>: View {
    @Environment(PrivacyLockManager.self) private var privacyLock
    @State private var sample: PrivacyLockClockReading?
    @ViewBuilder let content: (Int) -> Content

    var body: some View {
        let remaining = privacyLock.remainingPINLockout(at: sample)
        content(remaining)
            .task(id: remaining > 0) {
                guard remaining > 0 else {
                    sample = nil
                    return
                }
                do {
                    while !Task.isCancelled {
                        sample = PrivacyLockClock.now
                        try await Task.sleep(for: .seconds(1), clock: .continuous)
                    }
                } catch {
                    // The view disappeared or its cooldown finished.
                }
            }
    }
}
