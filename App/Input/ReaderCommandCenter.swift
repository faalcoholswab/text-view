import Foundation
import MonetizationKit
import Observation
import ReaderCore

struct ReaderCommandStatusInputs: Equatable {
    var title: String
    var progress: Double?
    var isSecretVault: Bool
    var isSpeaking: Bool
    var isSpeechActive: Bool
    var isAutoScrolling: Bool
}

@MainActor
struct ReaderCommandHandler {
    var turn: @MainActor (Int) -> Bool
    var toggleAutoScroll: @MainActor () -> Bool
    var toggleTTS: @MainActor () -> Bool
    var addBookmark: @MainActor () -> Bool
    var rightToLeft: @MainActor () -> Bool
    var status: @MainActor () -> ReaderCommandStatusInputs
}

@MainActor
final class ReaderCommandRegistration {
    var handler: ReaderCommandHandler?
    var noteInteraction: (@MainActor () -> Void)?
    var isObstructed: @MainActor () -> Bool = { false }
    var isLocked: @MainActor () -> Bool = { false }
    fileprivate var inputs: ReaderCommandStatusInputs?

    func update(_ handler: ReaderCommandHandler) {
        self.handler = handler
    }
}

@MainActor
@Observable
final class ReaderCommandCenter {
    static let shared = ReaderCommandCenter()

    private(set) var status: ReaderRemoteStatus = .idle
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

    var rightToLeft: Bool { active?.handler?.rightToLeft() ?? false }

    var isSpeakingNow: Bool { active?.handler?.status().isSpeaking ?? false }

    @discardableResult
    func perform(_ command: ReaderRemoteCommand, source: ReaderCommandSource) -> ReaderCommandOutcome {
        guard let registration = active, let handler = registration.handler else { return .noActiveReader }
        guard !registration.isLocked() else { return .unavailable }
        if source == .bonjourRemote {
            let external = statusForExternalConsumer()
            guard external.hasActiveReader,
                  ReaderCommandPolicy.allows(isExternalRemote: true, isRedacted: external.isRedacted) else {
                return .unavailable
            }
        }
        if let feature = Self.proFeature(for: source), !ProAccessSnapshot.shared.allowsInOpenReader(feature) {
            return .unavailable
        }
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
            performed = !registration.isObstructed()
            if performed { isDimmed.toggle() }
        }
        guard performed else { return .unavailable }
        registration.noteInteraction?()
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
