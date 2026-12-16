import Foundation

public struct SharedEcosystemSnapshot: Codable, Equatable, Sendable {
    public struct CurrentBook: Codable, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let author: String?
        public let format: BookFormat
        public let progress: Double
        public let coverThumbnailFileName: String?
    }

    public struct Candidate: Sendable {
        public let book: Book
        public let progress: ReadingProgress?

        public init(book: Book, progress: ReadingProgress?) {
            self.book = book
            self.progress = progress?.bookID == book.id ? progress : nil
        }

        private var activity: Date {
            max(book.lastOpenedAt ?? .distantPast, progress?.updatedAt ?? .distantPast)
        }

        public static func mostRecentPublic(in candidates: [Self]) -> Self? {
            let visible = candidates.filter { !$0.book.isSecretVault }
            let opened = visible.filter { $0.book.lastOpenedAt != nil }
            return (opened.isEmpty ? visible : opened).max { lhs, rhs in
                if lhs.activity != rhs.activity { return lhs.activity < rhs.activity }
                if lhs.book.addedAt != rhs.book.addedAt { return lhs.book.addedAt < rhs.book.addedAt }
                return lhs.book.id.uuidString < rhs.book.id.uuidString
            }
        }
    }

    public let version: Int
    public let currentBook: CurrentBook?
    public let todayReadingMinutes: Int
    public let streakDays: Int
    public let dailyGoalMinutes: Int
    public let goalProgress: Double
    public let generatedAt: Date

    public static func build(
        candidates: [Candidate], publicActivity: EcosystemReadingActivity, dailyGoalMinutes: Int,
        generatedAt: Date = Date(), thumbnailBookID: UUID? = nil
    ) -> Self {
        let current = Candidate.mostRecentPublic(in: candidates).map { candidate in
            let book = candidate.book
            return CurrentBook(
                id: book.id, title: String(book.title.unicodeScalars.prefix(512)),
                author: book.author.map { String($0.unicodeScalars.prefix(512)) }, format: book.format,
                progress: candidate.progress?.fraction ?? 0,
                coverThumbnailFileName: book.id == thumbnailBookID ? SharedEcosystemStore.thumbnailFileName(for: book.id) : nil
            )
        }
        let seconds = publicActivity.todaySeconds
        let goal = max(0, dailyGoalMinutes)
        return Self(
            version: SharedEcosystemStore.version, currentBook: current, todayReadingMinutes: Int(seconds / 60),
            streakDays: publicActivity.streakDays, dailyGoalMinutes: goal,
            goalProgress: goal == 0 ? 0 : min(1, seconds / (Double(goal) * 60)), generatedAt: generatedAt
        )
    }

    public func hasSameContent(as other: Self, calendar: Calendar) -> Bool {
        currentBook == other.currentBook && todayReadingMinutes == other.todayReadingMinutes &&
            streakDays == other.streakDays && dailyGoalMinutes == other.dailyGoalMinutes &&
            goalProgress == other.goalProgress && calendar.isDate(generatedAt, inSameDayAs: other.generatedAt)
    }
}

public enum SharedEcosystemStore {
    public static let appGroupIdentifier = "group.com.local.textview"
    public static let snapshotFileName = "ecosystem-snapshot.json"
    public static let thumbnailDirectoryName = "EcosystemThumbnails"
    public static let maximumSnapshotBytes = 32 * 1024
    public static let maximumThumbnailBytes = 128 * 1024
    public static let version = 1

    public static func thumbnailFileName(for id: UUID) -> String { "\(id.uuidString).jpg" }

    public static func encode(_ snapshot: SharedEcosystemSnapshot) throws -> Data {
        try JSONEncoder().encode(snapshot)
    }

    public static func decode(_ data: Data) throws -> SharedEcosystemSnapshot {
        guard data.count <= maximumSnapshotBytes else { throw FormatError.invalidSnapshot }
        let snapshot = try JSONDecoder().decodeUTF8(SharedEcosystemSnapshot.self, from: data)
        guard snapshot.version == version, snapshot.generatedAt.timeIntervalSinceReferenceDate.isFinite,
              (0...Int(DailyReadingLog.maxSeconds / 60)).contains(snapshot.todayReadingMinutes), snapshot.streakDays >= 0,
              snapshot.dailyGoalMinutes >= 0, (0...1).contains(snapshot.goalProgress) else {
            throw FormatError.invalidSnapshot
        }
        if let book = snapshot.currentBook {
            guard (0...1).contains(book.progress),
                  book.coverThumbnailFileName == nil || book.coverThumbnailFileName == thumbnailFileName(for: book.id)
            else { throw FormatError.invalidSnapshot }
        }
        return snapshot
    }

    public static func readSnapshot(in container: URL) -> SharedEcosystemSnapshot? {
        let file = container.appendingPathComponent(snapshotFileName)
        guard let data = readRegularFile(file, maximumBytes: maximumSnapshotBytes) else { return nil }
        return try? decode(data)
    }

    public static func readRegularFile(_ file: URL, maximumBytes: Int) -> Data? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size <= maximumBytes,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        return data
    }

    public enum FormatError: Error { case invalidSnapshot }
}

public struct EcosystemReadingActivity: Equatable, Sendable {
    public let todaySeconds: Double
    public let streakDays: Int

    public init(todaySeconds: Double = 0, streakDays: Int = 0) {
        self.todaySeconds = todaySeconds.isFinite ? min(DailyReadingLog.maxSeconds, max(0, todaySeconds)) : 0
        self.streakDays = max(0, streakDays)
    }

    public init(publicTimeIn document: CloudReadingStatsState, now: Date, calendar: Calendar) {
        var seconds: [String: Double] = [:]
        var maxSourceByDay: [String: Double] = [:]
        func add(_ amount: Double, for day: String) {
            guard amount > 0 else { return }
            seconds[day, default: 0] += amount
            maxSourceByDay[day] = max(maxSourceByDay[day] ?? 0, amount)
        }
        for log in document.local.logs {
            let day = log.day.key
            add(max(0, log.seconds - (document.privateSecondsByDay[day] ?? 0)), for: day)
        }
        for log in document.restoredPublicStats?.logs ?? [] {
            add(log.seconds, for: log.day.key)
        }
        for (id, contribution) in document.remote {
            let baseline = document.remoteBaseline[id]?.secondsByDay ?? [:]
            for (day, total) in contribution.secondsByDay {
                add(max(0, total - (baseline[day] ?? 0)), for: day)
            }
        }
        let todayDay = ReadingDay(date: now, calendar: calendar)
        func time(on date: Date) -> Double { seconds[ReadingDay(date: date, calendar: calendar).key] ?? 0 }
        let todayLimit = min(
            DailyReadingLog.maxSeconds,
            max(DailyReadingLog.limit(for: todayDay, in: calendar), maxSourceByDay[todayDay.key] ?? 0)
        )
        let today = min(todayLimit, time(on: now))
        var date = now
        if today < ReadingStats.minimumStreakSeconds,
           let yesterday = calendar.date(byAdding: .day, value: -1, to: date) { date = yesterday }
        var streak = 0
        while time(on: date) >= ReadingStats.minimumStreakSeconds {
            streak += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: date), previous < date else { break }
            date = previous
        }
        self.init(todaySeconds: today, streakDays: streak)
    }
}
