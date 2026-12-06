import ReaderCore
import SwiftUI

extension View {
    @MainActor
    func readerInputs(_ handler: ReaderCommandHandler, settings: ViewerSettingsStore) -> some View {
        modifier(ReaderInputHook(handler: handler, settings: settings))
    }
}

struct ReaderInputConfiguration: Equatable {
    var hardware: ViewerSettings.HardwareInput
    var sceneActive: Bool
    var powerReduced: Bool
}

@MainActor
private struct ReaderInputHook: ViewModifier {
    let handler: ReaderCommandHandler
    let settings: ViewerSettingsStore
    @State private var registration = ReaderCommandRegistration()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @Environment(ReadingStatsStore.self) private var readingStats: ReadingStatsStore?
    @Environment(ReaderObstruction.self) private var obstruction: ReaderObstruction?

    private var configuration: ReaderInputConfiguration {
        ReaderInputConfiguration(
            hardware: settings.value.hardwareInput, sceneActive: scenePhase == .active && privacyLock?.isLocked != true,
            powerReduced: ReaderPowerPolicy.shared.reduced
        )
    }

    func body(content: Content) -> some View {
        let configuration = configuration
        content
            .overlay { ReaderRemoteDimOverlay(registration: registration) }
            .background {
                ReaderCommandRelay(registration: registration, handler: handler)
                if configuration.hardware.volumeKeysTurnPages && configuration.sceneActive {
                    HiddenSystemVolumeView()
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onAppear {
                registration.noteInteraction = { [readingStats] in readingStats?.noteInteraction() }
                registration.isObstructed = { [obstruction] in obstruction?.isPresented ?? false }
                registration.isLocked = { [privacyLock] in privacyLock?.isLocked == true }
                ReaderCommandCenter.shared.activate(registration)
                ReaderHardwareInputs.shared.apply(configuration, owner: registration)
            }
            .onChange(of: configuration) { _, configuration in
                ReaderHardwareInputs.shared.apply(configuration, owner: registration)
            }
            .onDisappear {
                ReaderCommandCenter.shared.deactivate(registration)
                ReaderHardwareInputs.shared.release(owner: registration)
            }
    }
}

@MainActor
private struct ReaderCommandRelay: View {
    let registration: ReaderCommandRegistration
    let handler: ReaderCommandHandler

    var body: some View {
        let _ = registration.update(handler)
        let inputs = handler.status()
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: inputs, initial: true) { _, inputs in
                ReaderCommandCenter.shared.updateStatus(inputs, for: registration)
            }
    }
}

@MainActor
private struct ReaderRemoteDimOverlay: View {
    let registration: ReaderCommandRegistration

    var body: some View {
        let center = ReaderCommandCenter.shared
        if center.isDimmed && center.isActive(registration) {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
