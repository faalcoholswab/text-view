import Foundation
import ReaderCore
import UIKit
import WidgetKit

struct EcosystemWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: SharedEcosystemSnapshot?
    let cover: UIImage?
    private let dayStats: WidgetDayStats

    init(date: Date, snapshot: SharedEcosystemSnapshot? = nil, cover: UIImage? = nil, calendar: Calendar) {
        self.date = date
        self.snapshot = snapshot
        self.cover = cover
        dayStats = WidgetDayStats(snapshot: snapshot, at: date, calendar: calendar)
    }

    var hasTodayStats: Bool { dayStats.hasTodayStats }
    var todayStreak: Int? { dayStats.streak }
}

struct EcosystemWidgetProvider: TimelineProvider {
    let includesCover: Bool
    let calendar: Calendar

    init(includesCover: Bool, calendar: Calendar = .autoupdatingCurrent) {
        self.includesCover = includesCover
        self.calendar = calendar
    }

    func placeholder(in context: Context) -> EcosystemWidgetEntry { .init(date: Date(), calendar: calendar) }

    func getSnapshot(in context: Context, completion: @escaping (EcosystemWidgetEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : readEntry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<EcosystemWidgetEntry>) -> Void) {
        let now = Date()
        let entry = readEntry(at: now)
        let refresh = WidgetDayStats.nextRefresh(after: now, calendar: calendar)
        if includesCover {
            completion(Timeline(entries: [entry], policy: .after(refresh)))
        } else {
            let midnight = EcosystemWidgetEntry(date: refresh, snapshot: entry.snapshot, calendar: calendar)
            completion(Timeline(entries: [entry, midnight], policy: .after(refresh)))
        }
    }

    private func readEntry(at now: Date) -> EcosystemWidgetEntry {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedEcosystemStore.appGroupIdentifier
        ), let snapshot = SharedEcosystemStore.readSnapshot(in: container) else { return .init(date: now, calendar: calendar) }
        var cover: UIImage?
        if includesCover, let fileName = snapshot.currentBook?.coverThumbnailFileName {
            let directory = container.appendingPathComponent(SharedEcosystemStore.thumbnailDirectoryName, isDirectory: true)
            if SharedInboxFormat.isRealDirectory(directory),
               let data = SharedEcosystemStore.readRegularFile(
                directory.appendingPathComponent(fileName), maximumBytes: SharedEcosystemStore.maximumThumbnailBytes
               ) {
                cover = UIImage(data: data)
            }
        }
        return .init(date: now, snapshot: snapshot, cover: cover, calendar: calendar)
    }
}
