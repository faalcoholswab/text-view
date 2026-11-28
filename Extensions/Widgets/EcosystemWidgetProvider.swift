import Foundation
import ReaderCore
import UIKit
import WidgetKit

struct EcosystemWidgetEntry: TimelineEntry {
    let date: Date
    var snapshot: SharedEcosystemSnapshot?
    var cover: UIImage?

    var hasTodayStats: Bool {
        guard let snapshot else { return false }
        return Calendar.current.isDate(snapshot.generatedAt, inSameDayAs: date)
    }

    var todayStreak: Int? {
        guard let snapshot else { return nil }
        if hasTodayStats { return snapshot.streakDays }
        let calendar = Calendar.current
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: date),
           calendar.isDate(snapshot.generatedAt, inSameDayAs: yesterday), snapshot.todayReadingMinutes > 0 {
            return snapshot.streakDays
        }
        return 0
    }
}

struct EcosystemWidgetProvider: TimelineProvider {
    let includesCover: Bool

    func placeholder(in context: Context) -> EcosystemWidgetEntry { .init(date: Date()) }

    func getSnapshot(in context: Context, completion: @escaping (EcosystemWidgetEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : readEntry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<EcosystemWidgetEntry>) -> Void) {
        let now = Date()
        let entry = readEntry(at: now)
        let refresh = Calendar.current.dateInterval(of: .day, for: now)?.end ?? now.addingTimeInterval(3600)
        if includesCover {
            completion(Timeline(entries: [entry], policy: .after(refresh)))
        } else {
            let midnight = EcosystemWidgetEntry(date: refresh, snapshot: entry.snapshot)
            completion(Timeline(entries: [entry, midnight], policy: .after(refresh)))
        }
    }

    private func readEntry(at now: Date) -> EcosystemWidgetEntry {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedEcosystemStore.appGroupIdentifier
        ), let snapshot = SharedEcosystemStore.readSnapshot(in: container) else { return .init(date: now) }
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
        return .init(date: now, snapshot: snapshot, cover: cover)
    }
}
