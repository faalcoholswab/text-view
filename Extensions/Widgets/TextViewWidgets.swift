import ReaderCore
import SwiftUI
import UIKit
import WidgetKit

@main
struct TextViewWidgets: WidgetBundle {
    var body: some Widget {
        ResumeReadingWidget()
        ReadingGoalWidget()
    }
}

private let families: [WidgetFamily] = [.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular]

private struct ResumeReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TextView.ResumeReading", provider: EcosystemWidgetProvider(includesCover: true)) { entry in
            ResumeReadingWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(uiColor: .secondarySystemBackground) }
        }
        .configurationDisplayName("이어 읽기")
        .description("최근 책과 읽은 위치를 확인해요.")
        .supportedFamilies(families)
    }
}

private struct ReadingGoalWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TextView.ReadingGoal", provider: EcosystemWidgetProvider(includesCover: false)) { entry in
            ReadingGoalWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(uiColor: .secondarySystemBackground) }
        }
        .configurationDisplayName("오늘의 독서 목표·스트릭")
        .description("오늘의 독서 시간과 연속으로 읽은 날을 확인해요.")
        .supportedFamilies(families)
    }
}

private struct ResumeReadingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: EcosystemWidgetEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                CircularProgress(label: "독서 진행률", symbol: "book", fraction: entry.snapshot?.currentBook?.progress)
            case .accessoryRectangular:
                bookDetails
            case .systemMedium:
                HStack(spacing: 12) {
                    cover.frame(width: 68, height: 96)
                    bookDetails.frame(maxWidth: .infinity, alignment: .leading)
                }
            default:
                VStack(alignment: .leading, spacing: 6) {
                    cover.frame(width: 35, height: 46)
                    bookDetails
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .privacySensitive()
    }

    private var bookDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("이어 읽기").font(.caption).foregroundStyle(.secondary)
            if let book = entry.snapshot?.currentBook {
                Text(book.title).font(.headline).lineLimit(1)
                if family == .systemMedium, let author = book.author, !author.isEmpty {
                    Text(author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                ProgressView(value: book.progress)
                    .accessibilityLabel("독서 진행률")
                    .accessibilityValue(Text(book.progress, format: .percent.precision(.fractionLength(0))))
                if family == .systemMedium {
                    Text(book.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption).accessibilityHidden(true)
                }
            } else {
                Text("최근 책이 없어요").font(.subheadline).lineLimit(1)
            }
        }
    }

    private var cover: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            if let image = entry.cover {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "book.closed").foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}

private struct ReadingGoalWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: EcosystemWidgetEntry

    private var goalProgress: Double? {
        entry.snapshot.map { entry.hasTodayStats ? $0.goalProgress : 0 }
    }

    var body: some View {
        if family == .accessoryCircular {
            CircularProgress(label: "오늘의 독서 목표", symbol: "target", fraction: goalProgress)
        } else {
            VStack(alignment: .leading, spacing: family == .accessoryRectangular ? 3 : 8) {
                Text("오늘의 독서 목표").font(.caption).foregroundStyle(.secondary)
                if let snapshot = entry.snapshot, let goalProgress {
                    Text("\(entry.hasTodayStats ? snapshot.todayReadingMinutes : 0)분 / \(snapshot.dailyGoalMinutes)분")
                        .font(.headline.monospacedDigit())
                    ProgressView(value: goalProgress).accessibilityLabel("독서 목표 진행률")
                    if let streak = entry.todayStreak {
                        Text("연속 \(streak)일").font(.caption)
                    }
                } else {
                    Text("독서 기록이 없어요").font(.subheadline).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct CircularProgress: View {
    let label: LocalizedStringKey
    let symbol: String
    let fraction: Double?

    var body: some View {
        Gauge(value: fraction ?? 0) {
            Text(label)
        } currentValueLabel: {
            if let fraction {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
            } else {
                Image(systemName: symbol)
            }
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .accessibilityLabel(Text(label))
        .accessibilityValue(fraction.map { Text($0, format: .percent.precision(.fractionLength(0))) } ?? Text("기록 없음"))
    }
}
