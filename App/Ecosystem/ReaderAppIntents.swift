import AppIntents
import Foundation
import Observation

@MainActor
@Observable
final class ReaderLaunchCoordinator {
    static let shared = ReaderLaunchCoordinator()

    enum Action: Equatable { case resume, startTTS }

    struct Request: Equatable, Identifiable {
        let id = UUID()
        let action: Action
    }

    private(set) var pending: Request?
    @ObservationIgnored weak var readingStats: ReadingStatsStore?

    func submit(_ action: Action) { pending = Request(action: action) }

    func take() -> Request? {
        defer { pending = nil }
        return pending
    }
}

struct ResumeReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "최근 책 이어서 읽기"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        ReaderLaunchCoordinator.shared.submit(.resume)
        return .result()
    }
}

struct StartTTSIntent: AppIntent {
    static let title: LocalizedStringResource = "TTS 바로 시작"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        ReaderLaunchCoordinator.shared.submit(.startTTS)
        return .result()
    }
}

struct CheckTodayReadingTimeIntent: AppIntent {
    static let title: LocalizedStringResource = "오늘 읽은 시간 확인"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let stats = ReaderLaunchCoordinator.shared.readingStats ?? ReadingStatsStore()
        let minutes: Int
        if let live = await stats.checkpointPublicReadingActivity() {
            minutes = Int(live.todaySeconds / 60)
        } else if let persisted = await AppGroupContainer.persistedReadingMinutes(),
                  ReadingStatsDates.calendar.isDate(persisted.generatedAt, inSameDayAs: Date()) {
            minutes = persisted.minutes
        } else {
            return .result(dialog: "오늘의 읽기 시간을 확인할 수 없어요.")
        }
        return .result(dialog: "오늘은 \(minutes)분 읽었어요.")
    }
}

struct TextViewShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumeReadingIntent(),
            phrases: ["\(.applicationName)에서 최근 책 이어서 읽기"],
            shortTitle: "이어서 읽기", systemImageName: "book"
        )
        AppShortcut(
            intent: StartTTSIntent(),
            phrases: ["\(.applicationName)에서 읽어 주기 시작"],
            shortTitle: "읽어 주기", systemImageName: "speaker.wave.2"
        )
        AppShortcut(
            intent: CheckTodayReadingTimeIntent(),
            phrases: ["\(.applicationName)에서 오늘 읽은 시간 확인"],
            shortTitle: "오늘 읽은 시간", systemImageName: "clock"
        )
    }
}
