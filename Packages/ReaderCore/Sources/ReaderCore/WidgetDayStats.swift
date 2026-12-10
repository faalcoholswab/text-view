import Foundation

public struct WidgetDayStats: Sendable {
    public let hasTodayStats: Bool
    public let streak: Int?

    public init(snapshot: SharedEcosystemSnapshot?, at date: Date, calendar: Calendar) {
        guard let snapshot else {
            hasTodayStats = false
            streak = nil
            return
        }
        hasTodayStats = calendar.isDate(snapshot.generatedAt, inSameDayAs: date)
        if hasTodayStats {
            streak = snapshot.streakDays
        } else if snapshot.todayReadingMinutes > 0, let yesterday = calendar.date(byAdding: .day, value: -1, to: date),
                  calendar.isDate(snapshot.generatedAt, inSameDayAs: yesterday) {
            streak = snapshot.streakDays
        } else {
            streak = 0
        }
    }

    public static func nextRefresh(after date: Date, calendar: Calendar) -> Date {
        calendar.dateInterval(of: .day, for: date)?.end ?? date.addingTimeInterval(3_600)
    }
}
