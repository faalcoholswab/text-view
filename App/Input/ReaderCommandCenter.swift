import Foundation
import MonetizationKit
import Observation
import ReaderCore

/// What the open reader reports for remote status. `ReaderRemoteStatus` drops the title and
/// position of a secret vault book, so these never leave the device for one.
struct ReaderCommandStatusInputs: Equatable {
    var title: String
    /// Reading position in 0...1, when the reader knows it.
    var progress: Double?
    var isSecretVault: Bool
    var isSpeaking: Bool
    /// Read-aloud is open, playing or paused. Audio-session ownership is decided live by
    /// `ReaderAudioSessionCoordinator`, not by this value.
    var isSpeechActive: Bool
    var isAutoScrolling: Bool
}

/// The actions one open reader offers to non-touch inputs. Each returns whether it did anything;
/// the reader applies its own checks (a sheet over the page, scrubbing, read-aloud rules).
@MainActor
struct ReaderCommandHandler {
    /// One page back (`-1`) or forward (`1`).
    var turn: @MainActor (Int) -> Bool
    var toggleAutoScroll: @MainActor () -> Bool
    var toggleTTS: @MainActor () -> Bool
    var addBookmark: @MainActor () -> Bool
    /// Pages turn right to left (RTL comics, vertical CJK text), so gamepad left/right swap.
    var rightToLeft: @MainActor () -> Bool
    var status: @MainActor () -> ReaderCommandStatusInputs
}

/// One mounted reader's link to the center. The reader hook keeps `handler` current on every
/// update of the reader, so the closures never act on a stale copy of the view.
@MainActor
final class ReaderCommandRegistration {
    var handler: ReaderCommandHandler?
    /// Told after an input changed the page or a mode, like a touch would be (reading stats).
    var noteInteraction: (@MainActor () -> Void)?
    /// A sheet, alert or other presentation of the reader covers the page; set by the reader hook.
    var isObstructed: @MainActor () -> Bool = { false }
    /// The app privacy lock currently covers the mounted reader; set by the reader hook.
    var isLocked: @MainActor () -> Bool = { false }
    fileprivate var inputs: ReaderCommandStatusInputs?

    /// Called from the hook's body; a plain stored property, so it never invalidates a view.
    func update(_ handler: ReaderCommandHandler) {
        self.handler = handler
    }
}

/// The single entry point for reader actions from every non-touch input: volume keys, a game
/// controller, Back Tap, the Bonjour remote, the Watch, and Shortcuts.
@MainActor
@Observable
final class ReaderCommandCenter {
    static let shared = ReaderCommandCenter()

    /// Sanitized state of the open reader (`.idle` when none); never carries vault title/progress.
    private(set) var status: ReaderRemoteStatus = .idle
    /// The open reader's whole-screen dimming, toggled by `toggleDimScreen`.
    private(set) var isDimmed = false
    @ObservationIgnored private var active: ReaderCommandRegistration?
    @ObservationIgnored private var vaultRedactionDepth = 0

    private init() {}

    func beginVaultRedaction() {
        vaultRedactionDepth += 1
        if status != .idle { status = .idle }
    }

    func endVaultRedaction() {
        guard vaultRedactionDepth > 0 else { return }
        vaultRedactionDepth -= 1
        if vaultRedactionDepth == 0 { publish(active?.inputs) }
    }

    /// The newest reader to appear takes the inputs; a closing one never removes its successor.
    func activate(_ registration: ReaderCommandRegistration) {
        guard active !== registration else { return }
        active = registration
        isDimmed = false
        publish(registration.inputs)
    }

    func deactivate(_ registration: ReaderCommandRegistration) {
        guard active === registration else { return }
        active = nil
        isDimmed = false
        publish(nil)
    }

    func isActive(_ registration: ReaderCommandRegistration) -> Bool { active === registration }

    func updateStatus(_ inputs: ReaderCommandStatusInputs, for registration: ReaderCommandRegistration) {
        registration.inputs = inputs
        if active === registration { publish(inputs) }
    }

    /// Live sanitized state for external consumers (Bonjour remote, Apple Watch): consults the
    /// active reader's live privacy lock, active vault transitions, and visibility rather than stale cache.
    func statusForExternalConsumer() -> ReaderRemoteStatus {
        guard vaultRedactionDepth == 0, let registration = active, !registration.isLocked() else { return .idle }
        if let liveInputs = registration.handler?.status() ?? registration.inputs {
            return ReaderRemoteStatus(
                hasActiveReader: true, isSecretVault: liveInputs.isSecretVault, title: liveInputs.title,
                progress: liveInputs.progress, isSpeaking: liveInputs.isSpeaking,
                isAutoScrolling: liveInputs.isAutoScrolling, isDimmed: isDimmed
            )
        }
        return ReaderRemoteStatus(hasActiveReader: true, isSecretVault: true, isDimmed: isDimmed)
    }

    /// Pages of the open reader turn right to left.
    var rightToLeft: Bool { active?.handler?.rightToLeft() ?? false }

    /// Read-aloud of the open reader speaks right now, asked of the reader rather than taken
    /// from `status`, which follows the reader's updates.
    var isSpeakingNow: Bool { active?.handler?.status().isSpeaking ?? false }

    @discardableResult
    func perform(_ command: ReaderRemoteCommand, source: ReaderCommandSource) -> ReaderCommandOutcome {
        guard let registration = active, let handler = registration.handler else { return .noActiveReader }
        guard !registration.isLocked() else { return .unavailable }
        // Volume keys, game controllers, Back Tap and the Bonjour remote are Pro; a setting kept
        // from a Pro period stays saved but does nothing (a volume press stays a volume change).
        if let feature = Self.proFeature(for: source), !ProAccessSnapshot.shared.allowsInOpenReader(feature) {
            return .unavailable
        }
        // Volume keys keep adjusting the read-aloud volume while it speaks.
        if source == .volumeKeys, isSpeakingNow || ReaderAudioSessionCoordinator.shared.speechHoldsSession {
            return .unavailable
        }
        let performed: Bool
        switch command {
        case .previousPage: performed = handler.turn(-1)
        case .nextPage: performed = handler.turn(1)
        case .toggleAutoScroll: performed = handler.toggleAutoScroll()
        case .toggleTTS: performed = handler.toggleTTS()
        case .addBookmark: performed = handler.addBookmark()
        case .toggleDimScreen:
            // Like the reader's own controls, dimming waits while something covers the page.
            performed = !registration.isObstructed()
            if performed { isDimmed.toggle() }
        }
        guard performed else { return .unavailable }
        registration.noteInteraction?()
        // The reply to a remote carries the state the action produced, not the one before it.
        let inputs = handler.status()
        registration.inputs = inputs
        publish(inputs)
        return .performed
    }

    private static func proFeature(for source: ReaderCommandSource) -> ProFeature? {
        switch source {
        case .volumeKeys, .gamepad, .backTap: return .hardwareInputs
        case .bonjourRemote: return .bonjourRemote
        case .keyboard, .watch, .shortcut: return nil
        }
    }

    private func publish(_ inputs: ReaderCommandStatusInputs?) {
        let next: ReaderRemoteStatus
        if let inputs {
            next = ReaderRemoteStatus(
                hasActiveReader: true, isSecretVault: inputs.isSecretVault, title: inputs.title,
                progress: inputs.progress, isSpeaking: inputs.isSpeaking,
                isAutoScrolling: inputs.isAutoScrolling, isDimmed: isDimmed
            )
        } else {
            next = active == nil ? .idle : ReaderRemoteStatus(hasActiveReader: true, isSecretVault: true, isDimmed: isDimmed)
        }
        if next != status { status = next }
    }
}
