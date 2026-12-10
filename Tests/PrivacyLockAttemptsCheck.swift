import Foundation

@main
enum PrivacyLockAttemptsCheck {
    private static let second: UInt64 = 1_000_000_000
    private static let start = 120 * second
    private static let firstBootID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let secondBootID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    static func main() {
        let cases: [(String, () throws -> Void)] = [
            ("initial state", checkInitialState),
            ("failure thresholds and cap", checkFailureThresholds),
            ("reset after unlock", checkUnlockReset),
            ("monotonic countdown", checkCountdown),
            ("backward uptime jump", checkBackwardJump),
            ("uptime wrap", checkUptimeWrap),
            ("boot ID changes", checkBootIDChanges),
            ("countdown without a boot ID", checkMissingBootID),
            ("Codable round-trip", checkRoundTrip),
            ("legacy and malformed cooldowns", checkMalformedCooldowns),
            ("invalid cooldown windows", checkInvalidCooldownWindows),
            ("out-of-range failure counts", checkInvalidFailureCounts),
            ("undecodable failure counts", checkUndecodableFailures),
        ]
        var failed = false
        for (name, check) in cases {
            do {
                try check()
            } catch {
                print("FAIL \(name): \(error)")
                failed = true
            }
        }
        if failed { exit(EXIT_FAILURE) }
        print("PASS \(cases.count) privacy lock fixtures")
    }

    private struct FixtureFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect<Value: Equatable>(_ actual: Value, _ expected: Value, _ label: String) throws {
        if actual != expected {
            throw FixtureFailure(description: "\(label): expected \(expected), got \(actual)")
        }
    }

    private static func reading(_ uptime: UInt64, bootID: UUID? = firstBootID) -> PrivacyLockClockReading {
        PrivacyLockClockReading(uptime: uptime, bootID: bootID)
    }

    private static func reservedAttempts(at now: PrivacyLockClockReading, count: Int = 5) -> PrivacyLockAttempts {
        var attempts = PrivacyLockAttempts()
        for _ in 0..<count { attempts.reserve(at: now) }
        return attempts
    }

    private static func decode(_ json: String) throws -> PrivacyLockAttempts {
        try JSONDecoder().decode(PrivacyLockAttempts.self, from: Data(json.utf8))
    }

    private static func roundTrip(_ attempts: PrivacyLockAttempts) throws -> PrivacyLockAttempts {
        try JSONDecoder().decode(PrivacyLockAttempts.self, from: JSONEncoder().encode(attempts))
    }

    private static func checkRearm(
        _ attempts: PrivacyLockAttempts, at now: PrivacyLockClockReading, _ label: String
    ) throws {
        var rearmed = attempts
        try expect(rearmed.remaining(at: now), 30, "\(label), remaining before rearm")
        try expect(rearmed.rearmIfNeeded(at: now), true, "\(label), rearm required")
        try expect(rearmed.failures, 5, "\(label), failures after rearm")
        let next = reading(now.uptime + second, bootID: now.bootID)
        try expect(rearmed.remaining(at: next), 29, "\(label), remaining one second after rearm")
        try expect(rearmed.rearmIfNeeded(at: next), false, "\(label), repeat rearm")
    }

    private static func checkInitialState() throws {
        let now = reading(start)
        var attempts = PrivacyLockAttempts()
        try expect(attempts.failures, 0, "initial failures")
        try expect(attempts.isValid, true, "initial validity")
        try expect(attempts.remaining(at: now), 0, "initial remaining seconds")
        try expect(attempts.rearmIfNeeded(at: now), false, "rearm with no failures")
    }

    private static func checkFailureThresholds() throws {
        let durations = [0, 0, 0, 0, 30, 60, 120, 240, 480, 900, 900]
        var attempts = PrivacyLockAttempts()
        var uptime = start
        for (index, duration) in durations.enumerated() {
            let attempt = index + 1
            let now = reading(uptime)
            try expect(attempts.remaining(at: now), 0, "remaining before attempt \(attempt)")
            attempts.reserve(at: now)
            try expect(attempts.failures, min(attempt, 10), "failure count after attempt \(attempt)")
            try expect(attempts.isValid, true, "validity after attempt \(attempt)")
            try expect(attempts.remaining(at: now), duration, "cooldown after attempt \(attempt)")
            try expect(attempts.rearmIfNeeded(at: now), false, "rearm after attempt \(attempt)")
            uptime += UInt64(duration) * second + second
        }
    }

    private static func checkUnlockReset() throws {
        let now = reading(start)
        var attempts = reservedAttempts(at: now)
        try expect(attempts.remaining(at: now), 30, "remaining before unlock reset")
        attempts = PrivacyLockAttempts()
        try expect(attempts.failures, 0, "failures after unlock reset")
        try expect(attempts.remaining(at: now), 0, "remaining after unlock reset")
        attempts.reserve(at: now)
        try expect(attempts.failures, 1, "first failure after unlock")
        try expect(attempts.remaining(at: now), 0, "cooldown after first failure following unlock")
    }

    private static func checkCountdown() throws {
        var attempts = reservedAttempts(at: reading(start))
        let samples: [(UInt64, Int)] = [
            (0, 30), (1, 30), (second - 1, 30), (second, 29), (second + 1, 29),
            (30 * second - 1, 1), (30 * second, 0), (30 * second + 1, 0),
        ]
        for (elapsed, remaining) in samples {
            let now = reading(start + elapsed)
            try expect(attempts.remaining(at: now), remaining, "remaining after \(elapsed) ns")
            try expect(attempts.rearmIfNeeded(at: now), false, "rearm after \(elapsed) ns")
        }
        try expect(attempts.failures, 5, "failures after cooldown expires")
    }

    private static func checkBackwardJump() throws {
        var attempts = reservedAttempts(at: reading(start))
        try expect(attempts.remaining(at: reading(start + 8 * second)), 22, "remaining before backward jump")
        let earlier = reading(start + 2 * second)
        try expect(attempts.remaining(at: earlier), 28, "remaining after a jump within the window")
        try expect(attempts.rearmIfNeeded(at: earlier), false, "rearm within the original window")
        try checkRearm(attempts, at: reading(start - second), "uptime before the original start")
    }

    private static func checkUptimeWrap() throws {
        let now = reading(UInt64.max - 30 * second)
        let attempts = reservedAttempts(at: now)
        try expect(attempts.remaining(at: now), 30, "cooldown ending at maximum uptime")
        try expect(attempts.remaining(at: reading(UInt64.max - 1)), 1, "last nanosecond before deadline")
        try expect(attempts.remaining(at: reading(UInt64.max)), 0, "deadline at maximum uptime")
        try checkRearm(attempts, at: reading(0), "uptime after wrap")
        let nearMax = reading(UInt64.max - 5 * second)
        let overflowing = reservedAttempts(at: nearMax)
        try expect(overflowing.remaining(at: nearMax), 30, "overflowing deadline fails closed")
        let hugeFailures = try decode(#"{"failures":100}"#)
        try expect(hugeFailures.isValid, false, "decoded excessive failures marked invalid")
        try expect(hugeFailures.remaining(at: reading(start)), 900, "excessive failures clamp without shift overflow")
    }

    private static func checkBootIDChanges() throws {
        let transitions: [(UUID?, UUID?, String)] = [
            (firstBootID, secondBootID, "changed boot ID"),
            (firstBootID, nil, "missing current boot ID"),
            (nil, secondBootID, "missing original boot ID"),
        ]
        for (original, current, label) in transitions {
            let attempts = reservedAttempts(at: reading(start, bootID: original))
            try checkRearm(attempts, at: reading(start + 60 * second, bootID: current), label)
        }
    }

    private static func checkMissingBootID() throws {
        var attempts = reservedAttempts(at: reading(start, bootID: nil))
        let expired = reading(start + 30 * second, bootID: nil)
        try expect(attempts.remaining(at: expired), 0, "expired cooldown without a boot ID")
        try expect(attempts.rearmIfNeeded(at: expired), false, "rearm after expiry without a boot ID")
        try checkRearm(attempts, at: reading(start - second, bootID: nil), "backward uptime without a boot ID")
    }

    private static func checkRoundTrip() throws {
        let bootIDs: [UUID?] = [firstBootID, nil]
        for bootID in bootIDs {
            let label = "boot ID \(String(describing: bootID))"
            let now = reading(start, bootID: bootID)
            var restored = try roundTrip(reservedAttempts(at: now))
            try expect(restored.isValid, true, "restored validity with \(label)")
            try expect(restored.failures, 5, "restored failures with \(label)")
            let later = reading(start + 9 * second, bootID: bootID)
            try expect(restored.remaining(at: later), 21, "restored countdown with \(label)")
            try expect(restored.rearmIfNeeded(at: later), false, "rearm after restoring a cooldown with \(label)")
        }

        let now = reading(start)
        var pending = try roundTrip(reservedAttempts(at: now, count: 4))
        try expect(pending.failures, 4, "restored failures below the lockout threshold")
        try expect(pending.remaining(at: now), 0, "restored state below the lockout threshold")
        pending.reserve(at: now)
        try expect(pending.remaining(at: now), 30, "lockout threshold after restoring failures")
    }

    private static func checkMalformedCooldowns() throws {
        let now = reading(start, bootID: nil)
        try checkRearm(try decode(#"{"failures":5}"#), at: now, "absent cooldown")
        let cooldowns = [
            ("null cooldown", "null"),
            ("legacy date cooldown", "1234.5"),
            ("missing start", #"{"deadline":150000000000}"#),
            ("missing deadline", #"{"startedAt":120000000000}"#),
            ("negative start", #"{"startedAt":-1,"deadline":30000000000}"#),
            ("negative deadline", #"{"startedAt":120000000000,"deadline":-1}"#),
            ("overflowing start", #"{"startedAt":18446744073709551616,"deadline":150000000000}"#),
            ("overflowing deadline", #"{"startedAt":120000000000,"deadline":18446744073709551616}"#),
            ("invalid boot ID", #"{"startedAt":120000000000,"deadline":150000000000,"bootID":"invalid"}"#),
        ]
        for (label, cooldown) in cooldowns {
            let attempts = try decode(#"{"failures":5,"cooldown":\#(cooldown)}"#)
            try checkRearm(attempts, at: now, label)
        }
    }

    private static func checkInvalidCooldownWindows() throws {
        let deadlines = [
            ("deadline before start", start - 1),
            ("shorter than the expected duration", start + 30 * second - 1),
            ("longer than the expected duration", start + 30 * second + 1),
        ]
        for (label, deadline) in deadlines {
            let attempts = try decode(#"{"failures":5,"cooldown":{"startedAt":\#(start),"deadline":\#(deadline)}}"#)
            try checkRearm(attempts, at: reading(start, bootID: nil), label)
        }

        let wrapped = try decode(#"""
            {"failures":5,"cooldown":{"startedAt":\#(UInt64.max - second + 1),"deadline":\#(29 * second)}}
            """#)
        try expect(wrapped.remaining(at: reading(UInt64.max, bootID: nil)), 30, "remaining for a wrapped deadline")
        try checkRearm(wrapped, at: reading(0, bootID: nil), "wrapped persisted cooldown")
    }

    private static func checkInvalidFailureCounts() throws {
        for count in [-1, 11, Int.min, Int.max] {
            let attempts = try decode(#"{"failures":\#(count)}"#)
            try expect(attempts.failures, count, "decoded failure count \(count)")
            try expect(attempts.isValid, false, "validity of failure count \(count)")
        }
    }

    private static func checkUndecodableFailures() throws {
        let payloads = [
            ("non-object attempts record", "[]"),
            ("missing count", "{}"),
            ("null count", #"{"failures":null}"#),
            ("string count", #"{"failures":"5"}"#),
            ("fractional count", #"{"failures":5.5}"#),
            ("positive overflow", #"{"failures":18446744073709551616}"#),
            ("negative overflow", #"{"failures":-18446744073709551616}"#),
        ]
        for (label, payload) in payloads {
            try expect((try? decode(payload))?.failures, nil, "decode rejects \(label)")
        }
    }
}
