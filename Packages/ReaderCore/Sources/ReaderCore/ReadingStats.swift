import Foundation

/// Session-only accounting on a monotonic clock. An eligible reader can accrue only up
/// to two minutes after its most recent interaction, even if a checkpoint runs late.
public struct ReadingIdleTracker: Sendable {
    public struct Interval: Sendable {
        public let seconds: TimeInterval
        public let endUptime: TimeInterval
    }

    private static let idleThreshold: TimeInterval = 120
    private var isActive = false
    private var lastInteraction: TimeInterval?
    private var cursor: TimeInterval?

    public init() {}

    public var isAccruing: Bool { cursor != nil }

    public mutating func setActive(_ active: Bool, at uptime: TimeInterval) -> Interval? {
        guard active != isActive else { return nil }
        isActive = active
        if active {
            if let deadline, uptime < deadline { cursor = uptime }
            return nil
        }
        let elapsed = checkpoint(at: uptime)
        cursor = nil
        return elapsed
    }

    public mutating func interact(at uptime: TimeInterval) -> Interval? {
        let elapsed = deadline.map { uptime >= $0 } == true ? checkpoint(at: uptime) : nil
        lastInteraction = uptime
        if isActive, cursor == nil { cursor = uptime }
        return elapsed
    }

    public mutating func checkpoint(at uptime: TimeInterval) -> Interval? {
        guard let start = cursor, let deadline else { return nil }
        let end = min(uptime, deadline)
        cursor = uptime < deadline ? end : nil
        guard end > start else { return nil }
        return Interval(seconds: end - start, endUptime: end)
    }

    private var deadline: TimeInterval? { lastInteraction.map { $0 + Self.idleThreshold } }
}

public struct ReadingDay: Codable, Sendable, Hashable, Comparable {
    public let year: Int, month: Int, day: Int

    public init(date: Date, calendar: Calendar) {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        year = components.year ?? 0
        month = components.month ?? 1
        day = components.day ?? 1
    }

    public var key: String {
        "\(Self.padded(year, to: 4))-\(Self.padded(month, to: 2))-\(Self.padded(day, to: 2))"
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    private static func padded(_ value: Int, to width: Int) -> String {
        let digits = String(value.magnitude)
        return (value < 0 ? "-" : "") + String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    fileprivate func previous(in calendar: Calendar) -> Self? {
        // Noon avoids missing/ambiguous midnights when reconstructing a stored day.
        let components = DateComponents(year: year, month: month, day: day, hour: 12)
        guard let date = calendar.date(from: components), Self(date: date, calendar: calendar) == self,
              let start = calendar.dateInterval(of: .day, for: date)?.start else { return nil }
        return Self(date: start.addingTimeInterval(-1), calendar: calendar)
    }

    private enum CodingKeys: String, CodingKey { case year, month, day }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        year = try values.decode(Int.self, forKey: .year)
        month = try values.decode(Int.self, forKey: .month)
        day = try values.decode(Int.self, forKey: .day)
        // The persisted components do not carry a calendar identifier; some calendars have 13 months.
        guard (-999_999...999_999).contains(year), (1...13).contains(month), (1...31).contains(day) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid day"))
        }
    }
}

public struct DailyReadingLog: Codable, Sendable, Hashable {
    public let day: ReadingDay
    public fileprivate(set) var seconds: Double
    public fileprivate(set) var finishedBookIDs: [UUID]

    fileprivate static let maxSeconds: Double = 86_400

    fileprivate init(day: ReadingDay) {
        self.day = day
        seconds = 0
        finishedBookIDs = []
    }

    private enum CodingKeys: String, CodingKey { case day, seconds, finishedBookIDs }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(day: try values.decode(ReadingDay.self, forKey: .day))
        seconds = (values.value(Double.self, forKey: .seconds) ?? 0).bounded(to: Self.maxSeconds)
        var seen: Set<UUID> = []
        finishedBookIDs = values.lossyArray(UUID.self, forKey: .finishedBookIDs).filter { seen.insert($0).inserted }
    }
}

public struct ReadingStatsSummary: Sendable, Hashable {
    public let todaySeconds: Double
    public let last7DaysSeconds: Double
    public let totalSeconds: Double
    public let finishedBookCount: Int
    public let currentStreakDays: Int
    public let longestStreakDays: Int
}

public struct ReadingStats: Codable, Sendable, Hashable {
    public static let currentVersion: Int = 1
    public static let maxSessionSeconds: Double = 4 * 60 * 60
    /// Keep the historical cutoff: streaks are recomputed from saved daily totals.
    public static let minimumStreakSeconds: Double = 60

    private static let maxLogs = 3_660
    private static let maxHistoricalDays = 1_000_000_000
    private static let maxTotalSeconds = Double(maxHistoricalDays) * DailyReadingLog.maxSeconds

    public var version: Int { Self.currentVersion }
    public private(set) var logs: [DailyReadingLog] = []
    private var archive = Archive()
    var backupTimeByDevice: [String: CloudReadingStatsContribution]?
    var backupTimeBySource: [UUID: [String: Double]]?

    public init() {}

    public mutating func record(seconds: Double, endingAt end: Date, calendar: Calendar) {
        guard seconds.isFinite, seconds > 0, end.timeIntervalSinceReferenceDate.isFinite else { return }
        var remaining = min(seconds, Self.maxSessionSeconds)
        var cursor = end
        while remaining > 0, var interval = calendar.dateInterval(of: .day, for: cursor) {
            if cursor == interval.start {
                // An end exactly at midnight belongs to the previous day for session accounting.
                guard let previous = calendar.dateInterval(of: .day, for: cursor.addingTimeInterval(-1)) else { break }
                interval = previous
            }
            let portion = min(remaining, cursor.timeIntervalSince(interval.start))
            guard portion > 0 else { break }
            let day = ReadingDay(date: interval.start, calendar: calendar)
            // Archived daily balances are no longer available, so they cannot accept more time.
            if let through = archive.through, day <= through { break }
            let index = logIndex(for: day)
            logs[index].seconds = min(DailyReadingLog.maxSeconds, logs[index].seconds + portion)
            remaining -= portion
            cursor = interval.start
        }
        prune(calendar: calendar)
    }

    public mutating func markFinished(bookID: UUID, at date: Date, calendar: Calendar) {
        guard date.timeIntervalSinceReferenceDate.isFinite, !hasFinished(bookID) else { return }
        let day = ReadingDay(date: date, calendar: calendar)
        if let through = archive.through, day <= through {
            archive.finishedBookIDs.insert(bookID)
        } else {
            let index = logIndex(for: day)
            logs[index].finishedBookIDs.append(bookID)
            prune(calendar: calendar)
        }
    }

    mutating func mergeFinish(bookID: UUID, at date: Date, calendar: Calendar) {
        let day = ReadingDay(date: date, calendar: calendar)
        if let through = archive.through, day <= through {
            if !hasFinished(bookID) { archive.finishedBookIDs.insert(bookID) }
            return
        }
        if let index = logs.firstIndex(where: { $0.finishedBookIDs.contains(bookID) }) {
            guard day < logs[index].day else { return }
            // Inserting a new oldest log at capacity would immediately compact its date away.
            if logs.count == Self.maxLogs, let first = logs.first, day < first.day,
               logs[index].seconds > 0 || logs[index].finishedBookIDs.count > 1 { return }
            logs[index].finishedBookIDs.removeAll { $0 == bookID }
            if logs[index].seconds == 0 && logs[index].finishedBookIDs.isEmpty { logs.remove(at: index) }
        }
        archive.finishedBookIDs.remove(bookID)
        markFinished(bookID: bookID, at: date, calendar: calendar)
    }

    public mutating func resetAll() {
        self = Self()
    }

    /// Removes completions even when they have been compacted into the archive.
    public func excludingFinishedBooks(_ ids: Set<UUID>) -> Self {
        remappingFinishedBooks([:], excluding: ids)
    }

    /// A locked restore supplies only matches to public books; unmatched IDs are then discarded.
    public func remappingFinishedBooks(
        _ idMap: [UUID: UUID], excluding ids: Set<UUID> = [], keepingOnlyMapped: Bool = false
    ) -> Self {
        guard keepingOnlyMapped || !ids.isEmpty || !idMap.isEmpty else { return self }
        func destination(_ id: UUID) -> UUID? {
            guard !ids.contains(id) else { return nil }
            return keepingOnlyMapped ? idMap[id] : (idMap[id] ?? id)
        }
        var result = self
        result.archive.finishedBookIDs = Set(archive.finishedBookIDs.compactMap(destination))
        var seen = result.archive.finishedBookIDs
        for index in result.logs.indices {
            result.logs[index].finishedBookIDs = result.logs[index].finishedBookIDs.compactMap(destination)
                .filter { seen.insert($0).inserted }
        }
        result.logs.removeAll { $0.seconds == 0 && $0.finishedBookIDs.isEmpty }
        return result
    }

    func publicProjection(privateSecondsByDay: [String: Double], privateFinishedBookIDs: Set<UUID>) -> Self {
        var result = excludingFinishedBooks(privateFinishedBookIDs)
        // The archive has no per-day balances or provenance. Its totals and streak cannot be
        // separated safely, especially after restoring a snapshot made before vault filtering.
        result.archive = Archive()
        for index in result.logs.indices {
            let day = result.logs[index].day.key
            result.logs[index].seconds = max(0, result.logs[index].seconds - (privateSecondsByDay[day] ?? 0))
        }
        result.logs.removeAll { $0.seconds == 0 && $0.finishedBookIDs.isEmpty }
        return result
    }

    /// Every book with a completion, including compacted ones.
    public var allFinishedBookIDs: Set<UUID> {
        archive.finishedBookIDs.union(logs.lazy.flatMap(\.finishedBookIDs))
    }

    /// Completions only, without reading time or streaks, and without `excluded`.
    func finishesOnly(excluding excluded: Set<UUID>) -> Self {
        var result = self
        result.archive = Archive()
        result.archive.finishedBookIDs = archive.finishedBookIDs.subtracting(excluded)
        for index in result.logs.indices {
            result.logs[index].seconds = 0
            result.logs[index].finishedBookIDs.removeAll { excluded.contains($0) }
        }
        result.logs.removeAll { $0.finishedBookIDs.isEmpty }
        return result
    }

    func hasFinished(_ id: UUID) -> Bool {
        archive.finishedBookIDs.contains(id) || logs.contains { $0.finishedBookIDs.contains(id) }
    }

    var archivedFinishedBookIDs: Set<UUID> { archive.finishedBookIDs }

    func privateProjection(
        secondsByDay: [String: Double], finishedBookIDs: Set<UUID>, preserveUnclassifiedArchive: Bool
    ) -> Self {
        var result = self
        if !preserveUnclassifiedArchive {
            let retained = result.archive.finishedBookIDs.intersection(finishedBookIDs)
            result.archive = Archive()
            result.archive.finishedBookIDs = retained
        }
        for index in result.logs.indices {
            let day = result.logs[index].day.key
            result.logs[index].seconds = max(0, min(result.logs[index].seconds, secondsByDay[day] ?? 0))
            result.logs[index].finishedBookIDs.removeAll { !finishedBookIDs.contains($0) }
        }
        result.logs.removeAll { $0.seconds == 0 && $0.finishedBookIDs.isEmpty }
        return result
    }

    /// Combines disjoint sources of display time. Compacted histories have no day-level streaks
    /// to merge; keep the latest known tail and the longest recorded streak.
    func addingDisplayHistory(_ other: Self, calendar: Calendar) -> Self {
        if self == Self() { return other }
        if other == Self() { return self }
        var result = Self()
        result.archive = archive
        result.archive.seconds = min(Self.maxTotalSeconds, archive.seconds + other.archive.seconds)
        result.archive.finishedBookIDs.formUnion(other.archive.finishedBookIDs)
        if let through = other.archive.through, result.archive.through.map({ $0 < through }) ?? true {
            result.archive.through = through
        }
        if let tail = other.archive.streak.lastDay,
           result.archive.streak.lastDay.map({ $0 < tail }) ?? true {
            result.archive.streak.lastDay = tail
            result.archive.streak.length = other.archive.streak.length
        }
        result.archive.streak.longest = max(archive.streak.longest, other.archive.streak.longest)

        var seen = result.archive.finishedBookIDs
        for var log in (logs + other.logs).sorted(by: { $0.day < $1.day }) {
            log.finishedBookIDs = log.finishedBookIDs.filter { seen.insert($0).inserted }
            if let through = result.archive.through, log.day <= through {
                result.archive.seconds = min(Self.maxTotalSeconds, result.archive.seconds + log.seconds)
                result.archive.finishedBookIDs.formUnion(log.finishedBookIDs)
            } else if let last = result.logs.indices.last, result.logs[last].day == log.day {
                result.logs[last].seconds = min(DailyReadingLog.maxSeconds, result.logs[last].seconds + log.seconds)
                result.logs[last].finishedBookIDs.append(contentsOf: log.finishedBookIDs)
            } else if log.seconds > 0 || !log.finishedBookIDs.isEmpty {
                result.logs.append(log)
            }
        }
        result.prune(calendar: calendar)
        return result
    }

    public func summary(now: Date, calendar: Calendar) -> ReadingStatsSummary {
        let today = ReadingDay(date: now, calendar: calendar)
        let yesterday = today.previous(in: calendar)
        var recentDays: Set<ReadingDay> = [today]
        var previous = yesterday
        for _ in 0..<6 {
            guard let day = previous else { break }
            recentDays.insert(day)
            previous = day.previous(in: calendar)
        }

        var todaySeconds: Double = 0
        var last7DaysSeconds: Double = 0
        var totalSeconds = archive.seconds
        var finishedBookCount = archive.finishedBookIDs.count
        var streak = Streak()
        if let through = archive.through, through <= today {
            streak = archive.streak
        }
        for log in logs {
            totalSeconds += log.seconds
            finishedBookCount += log.finishedBookIDs.count
            if log.day == today { todaySeconds = log.seconds }
            if recentDays.contains(log.day) { last7DaysSeconds += log.seconds }
            if log.day <= today { streak.include(log, calendar: calendar) }
        }
        let currentStreak = streak.lastDay != nil && (streak.lastDay == today || streak.lastDay == yesterday)
            ? streak.length : 0
        return ReadingStatsSummary(
            todaySeconds: todaySeconds, last7DaysSeconds: last7DaysSeconds,
            totalSeconds: min(totalSeconds, Self.maxTotalSeconds), finishedBookCount: finishedBookCount,
            currentStreakDays: currentStreak, longestStreakDays: streak.longest
        )
    }

    private mutating func logIndex(for day: ReadingDay) -> Int {
        var lower = 0
        var upper = logs.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if logs[middle].day < day { lower = middle + 1 } else { upper = middle }
        }
        if lower == logs.count || logs[lower].day != day {
            logs.insert(DailyReadingLog(day: day), at: lower)
        }
        return lower
    }

    private mutating func prune(calendar: Calendar) {
        let overflow = logs.count - Self.maxLogs
        guard overflow > 0 else { return }
        for log in logs.prefix(overflow) {
            archive.through = log.day
            archive.seconds = min(Self.maxTotalSeconds, archive.seconds + log.seconds)
            archive.finishedBookIDs.formUnion(log.finishedBookIDs)
            archive.streak.include(log, calendar: calendar)
        }
        logs.removeFirst(overflow)
    }

    private struct Streak: Sendable, Hashable {
        var lastDay: ReadingDay?
        var length = 0
        var longest = 0

        mutating func include(_ log: DailyReadingLog, calendar: Calendar) {
            guard log.seconds >= ReadingStats.minimumStreakSeconds else { return }
            if let lastDay, log.day.previous(in: calendar) == lastDay {
                length = min(length + 1, ReadingStats.maxHistoricalDays)
            } else {
                length = 1
            }
            lastDay = log.day
            longest = max(longest, length)
        }
    }

    private struct Archive: Codable, Sendable, Hashable {
        var through: ReadingDay?
        var seconds: Double = 0
        var finishedBookIDs: Set<UUID> = []
        var streak = Streak()

        init() {}

        private enum CodingKeys: String, CodingKey {
            case through, seconds, finishedBookIDs, lastStreakDay, tailStreakDays, longestStreakDays
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            through = values.value(ReadingDay.self, forKey: .through)
            seconds = (values.value(Double.self, forKey: .seconds) ?? 0).bounded(to: ReadingStats.maxTotalSeconds)
            finishedBookIDs = Set(values.lossyArray(UUID.self, forKey: .finishedBookIDs))
            guard let through else { return }
            let limit = Double(ReadingStats.maxHistoricalDays)
            if let lastDay = values.value(ReadingDay.self, forKey: .lastStreakDay), lastDay <= through {
                let length = Int((values.value(Double.self, forKey: .tailStreakDays) ?? 0).bounded(to: limit))
                if length > 0 {
                    streak.lastDay = lastDay
                    streak.length = length
                }
            }
            let longest = Int((values.value(Double.self, forKey: .longestStreakDays) ?? 0).bounded(to: limit))
            streak.longest = max(streak.length, longest)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encodeIfPresent(through, forKey: .through)
            try values.encode(seconds, forKey: .seconds)
            try values.encode(finishedBookIDs.sorted { $0.uuidString < $1.uuidString }, forKey: .finishedBookIDs)
            try values.encodeIfPresent(streak.lastDay, forKey: .lastStreakDay)
            try values.encode(streak.length, forKey: .tailStreakDays)
            try values.encode(streak.longest, forKey: .longestStreakDays)
        }
    }

    private enum CodingKeys: String, CodingKey { case version, logs, archive, backupTimeByDevice, backupTimeBySource }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        archive = values.value(Archive.self, forKey: .archive) ?? Archive()
        backupTimeByDevice = try values.decodeIfPresent([String: CloudReadingStatsContribution].self, forKey: .backupTimeByDevice)
        backupTimeBySource = try values.decodeIfPresent([UUID: [String: Double]].self, forKey: .backupTimeBySource)
        var seen = archive.finishedBookIDs
        for var log in values.lossyArray(DailyReadingLog.self, forKey: .logs).sorted(by: { $0.day < $1.day }) {
            log.finishedBookIDs = log.finishedBookIDs.filter { seen.insert($0).inserted }
            if let through = archive.through, log.day <= through {
                archive.finishedBookIDs.formUnion(log.finishedBookIDs)
            } else if let last = logs.indices.last, logs[last].day == log.day {
                logs[last].seconds = min(DailyReadingLog.maxSeconds, logs[last].seconds + log.seconds)
                logs[last].finishedBookIDs.append(contentsOf: log.finishedBookIDs)
            } else {
                logs.append(log)
            }
        }
        // Only oversized imports need pruning here; live data is already pruned with its caller's calendar.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        prune(calendar: calendar)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(logs, forKey: .logs)
        if archive != Archive() { try values.encode(archive, forKey: .archive) }
        try values.encodeIfPresent(backupTimeByDevice, forKey: .backupTimeByDevice)
        try values.encodeIfPresent(backupTimeBySource, forKey: .backupTimeBySource)
    }
}

private extension Double {
    func bounded(to maximum: Double) -> Double {
        isFinite && self > 0 ? min(self, maximum) : 0
    }
}

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decode(type, forKey: key)
    }

    func lossyArray<T: Decodable>(_ type: T.Type, forKey key: Key) -> [T] {
        guard var elements = try? nestedUnkeyedContainer(forKey: key) else { return [] }
        var result: [T] = []
        while !elements.isAtEnd, let element = try? elements.superDecoder() {
            if let decoded = try? T(from: element) { result.append(decoded) }
        }
        return result
    }
}
