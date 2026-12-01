import Foundation
import MetricKit
import os

enum ReaderMetrics {
    private static let log = OSLog(subsystem: "com.local.textview", category: .dynamicTracing)

    struct Interval {
        fileprivate let name: StaticString
        fileprivate let id: OSSignpostID

        func end() {
            os_signpost(.end, log: ReaderMetrics.log, name: name, signpostID: id)
        }
    }

    static func begin(_ name: StaticString) -> Interval? {
        guard log.signpostsEnabled else { return nil }
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return Interval(name: name, id: id)
    }

    static func event(_ name: StaticString) {
        guard log.signpostsEnabled else { return }
        os_signpost(.event, log: log, name: name)
    }
}

final class ReaderDailyMetrics: NSObject, MXMetricManagerSubscriber {
    static let shared = ReaderDailyMetrics()

    struct Aggregate: Sendable {
        let period: DateInterval
        let cpuSeconds: Double?
        let logicalWriteBytes: Double?
        let averagePixelLuminance: Double?
    }

    private let delivery = OSAllocatedUnfairLock(initialState: [Aggregate]())

    // Inspect the last batch in LLDB without retaining payload metadata or writing to disk.
    var latestDelivery: [Aggregate] { delivery.withLock { $0 } }

    private override init() {
        super.init()
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        let aggregates = payloads.map { payload in
            let luminance = payload.displayMetrics?.averagePixelLuminance
            return Aggregate(
                period: DateInterval(start: payload.timeStampBegin, end: payload.timeStampEnd),
                cpuSeconds: payload.cpuMetrics?.cumulativeCPUTime.converted(to: .seconds).value,
                logicalWriteBytes: payload.diskIOMetrics?.cumulativeLogicalWrites.converted(to: .bytes).value,
                averagePixelLuminance: luminance?.averageMeasurement.value
            )
        }
        delivery.withLock { $0 = aggregates }
    }
}
