import Foundation
import MonetizationKit
import Observation
import ReaderCore

/// Runs the hardware inputs for the reader that currently owns `ReaderCommandCenter`. One shared
/// instance, so a reader closing after its successor appeared never stops the successor's inputs.
@MainActor
final class ReaderHardwareInputs {
    static let shared = ReaderHardwareInputs()

    let volumeKeys = VolumeKeyPageTurner()
    private let gamepad = GamepadPageTurner()
    private let backTap = BackTapPageTurner()
    private weak var owner: ReaderCommandRegistration?
    private var configuration: ReaderInputConfiguration?

    private init() {}

    func apply(_ configuration: ReaderInputConfiguration, owner registration: ReaderCommandRegistration) {
        guard ReaderCommandCenter.shared.isActive(registration) else { return }
        owner = registration
        self.configuration = configuration
        run()
    }

    /// Volume keys, game controllers and Back Tap are Pro. Without it none of them starts (so the
    /// system volume is never moved); the saved preferences stay as they are, and the inputs come
    /// back on their own when Pro does.
    private func run() {
        guard let configuration, let owner, ReaderCommandCenter.shared.isActive(owner) else { return }
        let allowed = Self.allowsHardwareInputs { [weak self] in self?.run() }
        let hardware = configuration.hardware
        let active = configuration.sceneActive && allowed
        volumeKeys.update(enabled: active && hardware.volumeKeysTurnPages, inverted: hardware.volumeKeysInverted)
        gamepad.update(enabled: active && hardware.gamepadEnabled, settings: hardware)
        backTap.update(
            enabled: active && hardware.backTapEnabled && !configuration.powerReduced,
            sensitivity: hardware.backTapSensitivity, command: hardware.backTapCommand
        )
    }

    /// Reads the entitlement and calls `changed` once when it may have changed.
    private static func allowsHardwareInputs(changed: @escaping @MainActor () -> Void) -> Bool {
        guard let store = ProAccessStore.current else { return ProAccessSnapshot.shared.allowsInOpenReader(.hardwareInputs) }
        return withObservationTracking {
            store.allowsInOpenReader(.hardwareInputs)
        } onChange: {
            Task { @MainActor in changed() }
        }
    }

    func release(owner registration: ReaderCommandRegistration) {
        guard owner === registration else { return }
        owner = nil
        configuration = nil
        volumeKeys.update(enabled: false, inverted: false)
        gamepad.update(enabled: false, settings: ViewerSettings.HardwareInput())
        backTap.update(enabled: false, sensitivity: .medium, command: .nextPage)
    }
}
