import Darwin
import Foundation

enum PrivacyLockClock {
    static var now: PrivacyLockClockReading {
        PrivacyLockClockReading(uptime: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), bootID: bootID)
    }

    // kern.boottime shifts with wall-clock edits. The session UUID does not, but
    // iOS 18 and later no longer expose it to apps.
    private static let bootID: UUID? = {
        var text = [CChar](repeating: 0, count: 37)
        var size = text.count
        let status = text.withUnsafeMutableBufferPointer {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
        }
        guard status == 0, text.last == 0 else { return nil }
        return UUID(uuidString: String(cString: text))
    }()
}
