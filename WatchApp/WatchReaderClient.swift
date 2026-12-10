import Foundation
import Observation
// Without ReaderCore, the Watch target must compile WatchCompanionMessage.swift and ReaderRemoteCommand.swift directly.
#if canImport(ReaderCore)
import ReaderCore
#endif
@preconcurrency import WatchConnectivity

#if !canImport(ReaderCore)
private struct WatchSnapshotArbiter {
    private(set) var contextEpoch: UInt64 = 0
    private var hasQueuedProgressRefresh = false

    mutating func receivedContext() { contextEpoch &+= 1 }

    func acceptsReply(sentAt epoch: UInt64) -> Bool { epoch == contextEpoch }

    mutating func queueProgressRefresh() { hasQueuedProgressRefresh = true }

    mutating func takeQueuedProgressRefresh() -> Bool {
        defer { hasQueuedProgressRefresh = false }
        return hasQueuedProgressRefresh
    }
}
#endif

@MainActor
@Observable
final class WatchReaderClient: NSObject, WCSessionDelegate {
    private(set) var snapshot = WatchProgressSnapshot(status: .idle)
    private(set) var isReachable = false
    private(set) var isSending = false
    private(set) var feedback: String?
    @ObservationIgnored private var session: WCSession?
    @ObservationIgnored private var arbiter = WatchSnapshotArbiter()

    func start() {
        guard session == nil, WCSession.isSupported() else { return }
        let session = WCSession.default
        self.session = session
        session.delegate = self
        session.activate()
    }

    func send(_ command: WatchCommand) {
        send(command, preservingFeedback: false)
    }

    private func send(_ command: WatchCommand, preservingFeedback: Bool) {
        if isSending {
            if command == .requestProgress { arbiter.queueProgressRefresh() }
            return
        }
        guard let session, session.activationState == .activated, session.isReachable,
              let data = try? WatchCompanionMessage.command(command).encode() else { return }
        let epoch = arbiter.contextEpoch
        isSending = true
        if !preservingFeedback { feedback = nil }
        session.sendMessageData(data) { [weak self] reply in
            let message = try? WatchCompanionMessage(data: reply)
            Task { @MainActor in
                guard let self else { return }
                defer { self.finishSending() }
                guard case let .progress(progress, outcome) = message else { return }
                if self.arbiter.acceptsReply(sentAt: epoch) { self.snapshot = progress }
                if outcome != nil || !preservingFeedback { self.applyFeedback(outcome) }
            }
        } errorHandler: { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !preservingFeedback || self.feedback == nil {
                    self.feedback = "iPhone에 연결하지 못했어요."
                }
                self.isReachable = self.session?.isReachable == true
                self.finishSending()
            }
        }
    }

    private func finishSending() {
        isSending = false
        if arbiter.takeQueuedProgressRefresh() { send(.requestProgress, preservingFeedback: true) }
    }

    private func receiveContext(_ message: WatchCompanionMessage?) {
        guard case let .progress(progress, _) = message else { return }
        arbiter.receivedContext()
        snapshot = progress
    }

    private func applyFeedback(_ outcome: ReaderCommandOutcome?) {
        switch outcome {
        case .noActiveReader: feedback = "iPhone에서 책을 열어 주세요."
        case .unavailable: feedback = "지금은 이 동작을 할 수 없어요."
        case .performed, .none: feedback = nil
        }
    }

    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?
    ) {
        guard error == nil, activationState == .activated else { return }
        let context = try? WatchCompanionMessage(dictionary: session.receivedApplicationContext)
        let reachable = session.isReachable
        Task { @MainActor in
            receiveContext(context)
            isReachable = reachable
            if reachable { send(.requestProgress) }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            isReachable = reachable
            if reachable { send(.requestProgress) }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let message = try? WatchCompanionMessage(dictionary: applicationContext)
        Task { @MainActor in receiveContext(message) }
    }
}
