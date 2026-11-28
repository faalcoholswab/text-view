import Foundation
import Observation
#if canImport(ReaderCore)
import ReaderCore
#endif
@preconcurrency import WatchConnectivity

// A future Watch target can reference WatchCompanionMessage.swift and ReaderRemoteCommand.swift
// in Packages/ReaderCore/Sources/ReaderCore directly, without copying or adding the iOS package.
@MainActor
@Observable
final class WatchReaderClient: NSObject, WCSessionDelegate {
    private(set) var snapshot = WatchProgressSnapshot(status: .idle)
    private(set) var isReachable = false
    private(set) var isSending = false
    private(set) var feedback: String?
    @ObservationIgnored private var session: WCSession?

    func start() {
        guard session == nil, WCSession.isSupported() else { return }
        let session = WCSession.default
        self.session = session
        session.delegate = self
        session.activate()
    }

    func send(_ command: WatchCommand) {
        guard let session, session.activationState == .activated, session.isReachable, !isSending,
              let data = try? WatchCompanionMessage.command(command).encode() else { return }
        isSending = true
        feedback = nil
        session.sendMessageData(data) { [weak self] reply in
            let message = try? WatchCompanionMessage(data: reply)
            Task { @MainActor in
                guard let self else { return }
                self.isSending = false
                self.receive(message)
            }
        } errorHandler: { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSending = false
                self.feedback = "iPhone에 연결하지 못했어요."
                self.isReachable = self.session?.isReachable == true
            }
        }
    }

    private func receive(_ message: WatchCompanionMessage?) {
        guard case let .progress(progress, outcome) = message else { return }
        snapshot = progress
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
            receive(context)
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
        Task { @MainActor in receive(message) }
    }
}
