import AVFoundation
import MediaPlayer
import MonetizationKit
import OSLog
import ReaderCore
import SwiftUI
import UIKit

@MainActor
final class VolumeKeyPageTurner {
    // iOS changes the volume in sixteenths.
    private static let step: Float = 1 / 16
    private static let tolerance: Float = 0.001
    private static let snapTimeout: TimeInterval = 0.6
    private static let logger = Logger(subsystem: "com.local.textview", category: "volume-keys")

    private var observation: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private weak var volumeView: MPVolumeView?
    private var baseline: Float = 0.5
    private var snapTarget: Float?
    private var snapStarted: TimeInterval = 0
    private var inverted = false
    private var generation = 0

    init() {
        ReaderAudioSessionCoordinator.shared.onSpeechReleased = { [weak self] in self?.reclaimSession() }
    }

    var isRunning: Bool { observation != nil }

    func update(enabled: Bool, inverted: Bool) {
        self.inverted = inverted
        guard enabled else { stop(); return }
        if observation == nil { start() }
    }

    func attach(_ view: MPVolumeView) {
        volumeView = view
        if isRunning { moveOffLimit() }
    }

    func detach(_ view: MPVolumeView) {
        if volumeView === view { volumeView = nil }
    }

    private func start() {
        generation += 1
        let current = generation
        let session = AVAudioSession.sharedInstance()
        observation = session.observe(\.outputVolume, options: [.new]) { @Sendable [weak self] _, change in
            guard let volume = change.newValue else { return }
            // KVO may report on any thread; volume handling and UIKit belong to the main actor.
            Task { @MainActor [weak self] in self?.volumeChanged(to: volume, generation: current) }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: nil
        ) { @Sendable [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            // One extra hop lets read-aloud's own handler (also on the main queue) resume first.
            DispatchQueue.main.async {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, current == self.generation else { return }
                        self.reclaimSession()
                    }
                }
            }
        }
        snapTarget = nil
        if !speechBusy { activateAmbientSession() }
        baseline = session.outputVolume
        moveOffLimit()
    }

    func stop() {
        generation += 1
        observation?.invalidate()
        observation = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        snapTarget = nil
    }

    private func reclaimSession() {
        guard isRunning, !speechBusy else { return }
        activateAmbientSession()
        snapTarget = nil
        baseline = AVAudioSession.sharedInstance().outputVolume
        moveOffLimit()
    }

    private var speechBusy: Bool {
        ReaderAudioSessionCoordinator.shared.speechHoldsSession || ReaderCommandCenter.shared.isSpeakingNow
    }

    // Receiving volume changes requires an active audio session; use a mixing category.
    private func activateAmbientSession() {
        let session = AVAudioSession.sharedInstance()
        let mixes = { session.category == .ambient || session.categoryOptions.contains(.mixWithOthers) }
        if !mixes() {
            do {
                try session.setCategory(.ambient)
            } catch {
                Self.logger.error("Could not set the volume-key audio category: \(error.localizedDescription)")
            }
        }
        guard mixes() else { return }
        do {
            try session.setActive(true)
        } catch {
            Self.logger.error("Could not activate the volume-key audio session: \(error.localizedDescription)")
        }
    }

    private func moveOffLimit() {
        guard isRunning, !speechBusy else { return }
        if baseline >= 1 - Self.tolerance {
            setVolume(1 - Self.step)
        } else if baseline <= Self.tolerance {
            setVolume(Self.step)
        }
    }

    private func volumeChanged(to volume: Float, generation current: Int) {
        guard current == generation, observation != nil else { return }
        if let target = snapTarget {
            let elapsed = ProcessInfo.processInfo.systemUptime - snapStarted
            if abs(volume - target) < Self.tolerance || elapsed > Self.snapTimeout {
                snapTarget = nil
                if abs(volume - target) < Self.tolerance { return }
            } else {
                return
            }
        }
        let change = volume - baseline
        guard abs(change) >= Self.tolerance else { return }
        if speechBusy {
            baseline = volume
            return
        }
        let louder = change > 0
        let command: ReaderRemoteCommand = louder != inverted ? .previousPage : .nextPage
        guard ReaderCommandCenter.shared.perform(command, source: .volumeKeys) == .performed else {
            baseline = volume
            return
        }
        setVolume(baseline)
    }

    private func setVolume(_ value: Float) {
        guard let view = volumeView, let slider = view.subviews.lazy.compactMap({ $0 as? UISlider }).first else {
            baseline = AVAudioSession.sharedInstance().outputVolume
            return
        }
        baseline = value
        snapTarget = value
        snapStarted = ProcessInfo.processInfo.systemUptime
        let current = generation
        // The volume slider ignores a value set within the same pass that reported the change.
        Task { @MainActor [weak self, weak view, weak slider] in
            guard let self, current == self.generation, self.isRunning else { return }
            guard let view, let slider, self.volumeView === view, slider.superview === view, !self.speechBusy else {
                self.snapTarget = nil
                self.baseline = AVAudioSession.sharedInstance().outputVolume
                return
            }
            slider.setValue(value, animated: false)
        }
    }
}

// An invisible `MPVolumeView` must remain in the window to suppress the system volume HUD.
struct HiddenSystemVolumeView: View {
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?

    var body: some View {
        let allowed = (proAccess ?? ProAccessStore.current)?.allowsInOpenReader(.hardwareInputs)
            ?? ProAccessSnapshot.shared.allowsInOpenReader(.hardwareInputs)
        if allowed {
            HiddenSystemVolumeRepresentable()
        }
    }
}

private struct HiddenSystemVolumeRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        ReaderHardwareInputs.shared.volumeKeys.attach(view)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}

    static func dismantleUIView(_ uiView: MPVolumeView, coordinator: ()) {
        ReaderHardwareInputs.shared.volumeKeys.detach(uiView)
    }
}
