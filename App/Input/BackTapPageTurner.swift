import CoreMotion
import Foundation
import ReaderCore

/// Turns a double tap on the back of the device into a reader command. The accelerometer runs
/// only while `ReaderHardwareInputs` enables it: a reader on screen, the scene active, the
/// setting on, and no reduced power mode.
@MainActor
final class BackTapPageTurner {
    private static let sampleRate = 100.0

    private let motion = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.local.textview.back-tap"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        return queue
    }()
    private var sensitivity: BackTapSensitivity?
    private var command = ReaderRemoteCommand.nextPage
    private var generation = 0

    var isRunning: Bool { sensitivity != nil }

    func update(enabled: Bool, sensitivity: BackTapSensitivity, command: ReaderRemoteCommand) {
        self.command = command
        guard enabled, motion.isAccelerometerAvailable else { stop(); return }
        guard self.sensitivity != sensitivity else { return }
        stop()
        start(sensitivity)
    }

    func stop() {
        guard sensitivity != nil else { return }
        generation += 1
        sensitivity = nil
        motion.stopAccelerometerUpdates()
    }

    private func start(_ sensitivity: BackTapSensitivity) {
        self.sensitivity = sensitivity
        generation += 1
        let current = generation
        // 100 samples a second stay off the main thread; only a detected tap hops to it.
        let processor = BackTapSampleProcessor(sensitivity: sensitivity)
        motion.accelerometerUpdateInterval = 1 / Self.sampleRate
        motion.startAccelerometerUpdates(to: queue) { @Sendable [weak self] data, _ in
            guard let data, processor.process(timestamp: data.timestamp, z: data.acceleration.z) else { return }
            Task { @MainActor [weak self] in self?.tapped(generation: current) }
        }
    }

    private func tapped(generation current: Int) {
        guard current == generation else { return }
        ReaderCommandCenter.shared.perform(command, source: .backTap)
    }
}

/// Owned by one accelerometer run and used only on its serial queue.
private final class BackTapSampleProcessor: @unchecked Sendable {
    private var detector: BackTapDetector

    init(sensitivity: BackTapSensitivity) {
        detector = BackTapDetector(sensitivity: sensitivity)
    }

    func process(timestamp: TimeInterval, z: Double) -> Bool {
        detector.process(timestamp: timestamp, z: z)
    }
}
