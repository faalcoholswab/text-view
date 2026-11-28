import Foundation
import ReaderCore
import UIKit
@preconcurrency import WatchConnectivity

private final class WatchReply: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Data) -> Void)?

    init(_ handler: @escaping (Data) -> Void) { self.handler = handler }

    func send(_ data: Data) {
        lock.lock()
        let reply = handler
        handler = nil
        lock.unlock()
        reply?(data)
    }
}

extension TTSReaderController {
    // Preparation is already a play request even though the synthesizer has not begun speaking.
    var ecosystemPlaybackRequested: Bool { isActive && !isPaused }
}

@MainActor
final class WatchCompanionBridge: NSObject, WCSessionDelegate {
    static let shared = WatchCompanionBridge()

    private var session: WCSession?
    private var canControlReader = false
    private var lastSent: WatchProgressSnapshot?
    private weak var speechController: TTSReaderController?
    private var speechReaderID: UUID?

    func bindSpeech(_ controller: TTSReaderController?, readerID: UUID) {
        speechReaderID = readerID
        speechController = controller
        publishProgress()
    }

    func unbindSpeech(readerID: UUID) {
        guard speechReaderID == readerID else { return }
        speechReaderID = nil
        speechController = nil
        publishProgress()
    }

    func setReaderAvailable(_ available: Bool) {
        canControlReader = available
        if available, session == nil, WCSession.isSupported() {
            let session = WCSession.default
            self.session = session
            session.delegate = self
            session.activate()
        }
        publishProgress()
    }

    private var publicStatus: ReaderRemoteStatus {
        let center = ReaderCommandCenter.shared
        let status = center.statusForExternalConsumer()
        guard canControlReader, UIApplication.shared.applicationState == .active, !status.isRedacted else { return .idle }
        return ReaderRemoteStatus(
            hasActiveReader: status.hasActiveReader, title: status.title, progress: status.progress,
            isSpeaking: speechController?.ecosystemPlaybackRequested == true
        )
    }

    func publishProgress() {
        guard let session, session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let snapshot = WatchProgressSnapshot(status: publicStatus)
        guard snapshot != lastSent,
              let dictionary = try? WatchCompanionMessage.progress(snapshot).dictionary() else { return }
        do {
            try session.updateApplicationContext(dictionary)
            lastSent = snapshot
        } catch {
            // Activation and pairing can change between the capability check and this call.
        }
    }

    private func handle(_ command: WatchCommand) -> WatchCompanionMessage {
        let center = ReaderCommandCenter.shared
        let outcome: ReaderCommandOutcome?
        if let readerCommand = command.readerCommand {
            if !publicStatus.hasActiveReader {
                outcome = .noActiveReader
            } else if readerCommand == .toggleTTS {
                if let speechController {
                    outcome = command.needsReaderAction(playbackRequested: speechController.ecosystemPlaybackRequested)
                        ? center.perform(readerCommand, source: .watch) : .performed
                } else {
                    outcome = .unavailable
                }
            } else {
                outcome = center.perform(readerCommand, source: .watch)
            }
        } else {
            outcome = nil
        }
        publishProgress()
        return .progress(WatchProgressSnapshot(status: publicStatus), outcome: outcome)
    }

    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?
    ) {
        guard error == nil, activationState == .activated else { return }
        Task { @MainActor in
            lastSent = nil
            publishProgress()
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            lastSent = nil
            publishProgress()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(
        _ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void
    ) {
        let message = try? WatchCompanionMessage(data: messageData)
        let response = WatchReply(replyHandler)
        Task { @MainActor [message, response] in
            let reply: WatchCompanionMessage
            if case let .command(command) = message {
                reply = handle(command)
            } else {
                reply = .progress(WatchProgressSnapshot(status: .idle), outcome: .unavailable)
            }
            response.send((try? reply.encode()) ?? Data())
        }
    }
}
