import DesignSystem
import Foundation
import ReaderCore
import SwiftUI

@MainActor
struct ReadingStatsCard: View {
    let stats: ReadingStats

    var body: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: ReadingSpacing.item) {
                Text("읽기 통계")
                    .font(ReadingTypography.heading)
                    .accessibilityAddTraits(.isHeader)
                ReadingStatsMetrics(summary: stats.summary(now: context.date, calendar: ReadingStatsDates.calendar))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ReadingSpacing.gutter)
            .background(ReadingColor.panel, in: RoundedRectangle(cornerRadius: ReadingSpacing.item))
        }
    }
}

@MainActor
struct ReadingStatsDetailView: View {
    let store: ReadingStatsStore
    @Environment(LibrarySession.self) private var library: LibrarySession?
    @State private var confirmReset = false

    var body: some View {
        TimelineView(.everyMinute) { context in
            let calendar = ReadingStatsDates.calendar
            let stats = library.map { store.displayStats(in: $0) } ?? store.publicStats
            let summary = stats.summary(now: context.date, calendar: calendar)
            List {
                Section {
                    let goal = store.dailyGoalMinutes
                    ReadingStatsGoalProgress(seconds: summary.todaySeconds, goalMinutes: goal)
                    Stepper(value: Binding(
                        get: { store.dailyGoalMinutes }, set: { store.setDailyGoal(minutes: $0) }
                    ), in: ReadingStatsStore.dailyGoalRange, step: 5) {
                        Text("하루 목표 \(goal)분")
                    }
                } header: {
                    Text("하루 목표")
                } footer: {
                    Text("마지막 조작 뒤 2분까지만 읽기 시간을 기록해요. 하루 기록이 60초에 이르면 그날을 연속 읽기에 반영해요.")
                }
                Section("요약") {
                    ReadingStatsMetrics(summary: summary)
                        .padding(.vertical, ReadingSpacing.tight)
                }
                Section("최근 7일 기록") {
                    let today = calendar.startOfDay(for: context.date)
                    let secondsByDay = Dictionary(uniqueKeysWithValues: stats.logs.map { ($0.day, $0.seconds) })
                    ForEach(0..<7) { daysAgo in
                        if let date = calendar.date(byAdding: .day, value: -daysAgo, to: today) {
                            let day = ReadingDay(date: date, calendar: calendar)
                            ReadingStatsDayRow(date: date, seconds: secondsByDay[day] ?? 0, calendar: calendar)
                        }
                    }
                }
                Section {
                    if store.hasSaveError {
                        Text("읽기 통계를 저장하지 못했어요.")
                            .foregroundStyle(ReadingColor.muted)
                        Button("다시 저장", action: { store.flush() })
                    }
                    Button("읽기 통계 지우기", role: .destructive) { confirmReset = true }
                        .accessibilityHint("지우기 전에 확인할 수 있어요.")
                } footer: {
                    Text("읽기 통계는 기기에 저장되며 서재 백업에도 포함돼요. 백업을 복원하면 현재 통계가 백업 값으로 바뀌어요.")
                }
            }
        }
        .navigationTitle("읽기 통계")
        .alert("읽기 통계를 지울까요?", isPresented: $confirmReset) {
            Button("지우기", role: .destructive) { store.resetAll() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("읽기 시간과 완독 기록이 모두 지워져요. 읽던 위치와 책갈피는 그대로 남아요.")
        }
    }
}

private struct ReadingStatsGoalProgress: View {
    let seconds: Double
    let goalMinutes: Int

    var body: some View {
        let target = Double(goalMinutes * 60)
        let achieved = seconds >= target
        let duration = readingDuration(seconds)
        let progress = String(localized: "\(duration) / \(goalMinutes)분")
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            Text(progress)
                .font(ReadingTypography.heading.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
            ProgressView(value: min(seconds, target), total: target)
                .progressViewStyle(.linear)
                .tint(ReadingColor.accent)
            if achieved {
                ReadingStatsBadge(title: Text("목표 달성"), systemImage: "checkmark.seal.fill")
            }
        }
        .padding(.vertical, ReadingSpacing.tight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("오늘 읽은 시간"))
        .accessibilityValue(achieved ? Text("목표 달성 · \(progress)") : Text(progress))
    }
}

private struct ReadingStatsBadge: View {
    let title: Text
    let systemImage: String

    var body: some View {
        Label {
            title.monospacedDigit()
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(ReadingColor.accent)
                .accessibilityHidden(true)
        }
        .font(ReadingTypography.label.weight(.semibold))
        .foregroundStyle(ReadingColor.text)
        .padding(.horizontal, ReadingSpacing.compact)
        .padding(.vertical, ReadingSpacing.tight)
        .background(ReadingColor.panel, in: Capsule())
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ReadingStatsMetrics: View {
    let summary: ReadingStatsSummary
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var metricWidth: CGFloat = 115

    var body: some View {
        let column: GridItem.Size = dynamicTypeSize.isAccessibilitySize
            ? .flexible(minimum: 0) : .adaptive(minimum: metricWidth)
        VStack(alignment: .leading, spacing: ReadingSpacing.item) {
            ReadingStatsBadge(title: Text("\(summary.currentStreakDays)일 연속"), systemImage: "flame.fill")
            LazyVGrid(columns: [GridItem(column, spacing: ReadingSpacing.item, alignment: .topLeading)],
                      alignment: .leading, spacing: ReadingSpacing.item) {
                metric("오늘 읽은 시간", value: readingDuration(summary.todaySeconds))
                metric("최근 7일 읽은 시간", value: readingDuration(summary.last7DaysSeconds))
                metric("최근 7일 하루 평균", value: readingDuration(summary.last7DaysSeconds / 7))
                metric("누적 읽기 시간", value: readingDuration(summary.totalSeconds))
                metric("완독 권수", value: String(localized: "\(summary.finishedBookCount)권"))
            }
        }
    }

    private func metric(_ title: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text(title)
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
            Text(value)
                .font(ReadingTypography.heading.monospacedDigit())
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
    }
}

private struct ReadingStatsDayRow: View {
    let date: Date
    let seconds: Double
    let calendar: Calendar
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let format = Date.FormatStyle(locale: .autoupdatingCurrent, calendar: calendar, timeZone: calendar.timeZone)
        let name = date.formatted(format.month().day().weekday())
        let duration = readingDuration(seconds)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: ReadingSpacing.item))
        layout {
            Text(name)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(duration)
                .monospacedDigit()
                .foregroundStyle(ReadingColor.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityValue(Text(duration))
    }
}

private func readingDuration(_ seconds: Double) -> String {
    let minutes = Int(seconds / 60)
    let hours = minutes / 60
    let remainder = minutes % 60
    if hours == 0 { return String(localized: "\(remainder)분") }
    if remainder == 0 { return String(localized: "\(hours)시간") }
    return String(localized: "\(hours)시간 \(remainder)분")
}
