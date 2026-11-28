import Foundation
import Observation
import os
import ReaderCore

/// App-wide thermal and Low Power Mode state. Views read `reduced`/`critical` (observed); decode
/// queues and other actors read the lock-protected `current` snapshot without hopping to the main actor.
@Observable
@MainActor
final class ReaderPowerPolicy {
    static let shared = ReaderPowerPolicy()

    private(set) var assessment: ReaderPowerAssessment
    var reduced: Bool { assessment.reduced }
    var critical: Bool { assessment.critical }

    nonisolated static var current: ReaderPowerAssessment { snapshot.withLock { $0 } }
    private nonisolated static let snapshot = OSAllocatedUnfairLock(initialState: ReaderPowerPolicy.read())

    @ObservationIgnored private var tokens: [NSObjectProtocol] = []

    private init() {
        assessment = Self.read()
        let center = NotificationCenter.default
        for name in [ProcessInfo.thermalStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    private func refresh() {
        let next = Self.read()
        Self.snapshot.withLock { $0 = next }
        if next != assessment { assessment = next }
    }

    private nonisolated static func read() -> ReaderPowerAssessment {
        let info = ProcessInfo.processInfo
        let thermal: ReaderThermalLevel
        switch info.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .serious
        }
        return ReaderPowerAssessment(thermal: thermal, lowPowerMode: info.isLowPowerModeEnabled)
    }
}
