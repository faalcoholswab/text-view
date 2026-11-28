import Foundation
import GameController
import ReaderCore

/// Sends game controller presses to the open reader through the button mapping in settings.
@MainActor
final class GamepadPageTurner {
    private typealias Button = ViewerSettings.HardwareInput.GamepadButton

    private var settings = ViewerSettings.HardwareInput()
    private var observers: [NSObjectProtocol] = []
    private var configured: [GCController] = []

    var isRunning: Bool { !observers.isEmpty }

    func update(enabled: Bool, settings: ViewerSettings.HardwareInput) {
        self.settings = settings
        guard enabled else { stop(); return }
        guard !isRunning else { return }
        let center = NotificationCenter.default
        // Both notifications re-read the connected list, so no controller object crosses threads.
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { @Sendable [weak self] _ in
                MainActor.assumeIsolated { self?.refreshControllers() }
            })
        }
        refreshControllers()
    }

    private func refreshControllers() {
        let connected = GCController.controllers()
        configured.removeAll { controller in !connected.contains { $0 === controller } }
        connected.forEach(configure)
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for controller in configured {
            guard let pad = controller.extendedGamepad else { continue }
            for (_, input) in Self.buttons(of: pad) { input.pressedChangedHandler = nil }
        }
        configured.removeAll()
    }

    private func configure(_ controller: GCController) {
        guard let pad = controller.extendedGamepad, !configured.contains(where: { $0 === controller }) else { return }
        // Handlers then run on the main queue, which `MainActor.assumeIsolated` relies on.
        controller.handlerQueue = .main
        configured.append(controller)
        for (button, input) in Self.buttons(of: pad) {
            input.pressedChangedHandler = { @Sendable [weak self] _, _, pressed in
                guard pressed else { return }
                MainActor.assumeIsolated { self?.press(button) }
            }
        }
    }

    private func press(_ button: Button) {
        let center = ReaderCommandCenter.shared
        guard let command = settings.command(for: button, rightToLeft: center.rightToLeft) else { return }
        center.perform(command, source: .gamepad)
    }

    private static func buttons(of pad: GCExtendedGamepad) -> [(Button, GCControllerButtonInput)] {
        [
            (.dpadUp, pad.dpad.up), (.dpadDown, pad.dpad.down), (.dpadLeft, pad.dpad.left), (.dpadRight, pad.dpad.right),
            (.leftShoulder, pad.leftShoulder), (.rightShoulder, pad.rightShoulder),
            (.leftTrigger, pad.leftTrigger), (.rightTrigger, pad.rightTrigger),
            (.buttonA, pad.buttonA), (.buttonB, pad.buttonB), (.buttonX, pad.buttonX), (.buttonY, pad.buttonY),
        ]
    }
}
