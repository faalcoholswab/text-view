import Foundation

struct PrivacyLockClockReading: Sendable {
    let uptime: UInt64
    let bootID: UUID?
}

struct PrivacyLockAttempts: Codable, Sendable {
    private struct Cooldown: Codable, Sendable {
        let startedAt: UInt64
        let deadline: UInt64
        let bootID: UUID?
    }

    private static let second: UInt64 = 1_000_000_000
    private(set) var failures = 0
    private var cooldown: Cooldown?

    private enum CodingKeys: String, CodingKey {
        case failures, cooldown
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        failures = try values.decode(Int.self, forKey: .failures)
        // Legacy Date deadlines and incomplete monotonic windows are both untrusted.
        cooldown = try? values.decode(Cooldown.self, forKey: .cooldown)
    }

    var isValid: Bool { (0...10).contains(failures) }

    mutating func reserve(at now: PrivacyLockClockReading) {
        failures = min(failures + 1, 10)
        arm(at: now)
    }

    @discardableResult
    mutating func rearmIfNeeded(at now: PrivacyLockClockReading) -> Bool {
        guard duration > 0, validDeadline(at: now) == nil else { return false }
        arm(at: now)
        return true
    }

    func remaining(at now: PrivacyLockClockReading) -> Int {
        guard duration > 0 else { return 0 }
        guard let deadline = validDeadline(at: now) else { return Int(duration / Self.second) }
        guard now.uptime < deadline else { return 0 }
        return Int((deadline - now.uptime + Self.second - 1) / Self.second)
    }

    private var duration: UInt64 {
        guard failures >= 5 else { return 0 }
        let step = min(failures - 5, 5)
        return UInt64(min(900, 30 * (1 << step))) * Self.second
    }

    private mutating func arm(at now: PrivacyLockClockReading) {
        guard duration > 0 else {
            cooldown = nil
            return
        }
        let (deadline, overflow) = now.uptime.addingReportingOverflow(duration)
        cooldown = overflow ? nil : Cooldown(startedAt: now.uptime, deadline: deadline, bootID: now.bootID)
    }

    private func validDeadline(at now: PrivacyLockClockReading) -> UInt64? {
        guard let cooldown, cooldown.bootID == now.bootID, cooldown.startedAt <= now.uptime,
              cooldown.deadline >= cooldown.startedAt,
              cooldown.deadline - cooldown.startedAt == duration else { return nil }
        // Without a boot ID, nondecreasing uptime does not rule out a reboot.
        return cooldown.deadline
    }
}
