import UIKit

@MainActor
enum ReaderHaptics {
    enum Event {
        case bookmarkToggled, chapterBoundary, pageTurn, sliderChapterTick, quickAction, success, warning
    }

    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private static let softImpact = UIImpactFeedbackGenerator(style: .soft)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    static func prepare(_ event: Event, enabled: Bool) {
        guard enabled else { return }
        switch event {
        case .bookmarkToggled, .quickAction: lightImpact.prepare()
        case .chapterBoundary: softImpact.prepare()
        case .pageTurn, .sliderChapterTick: selection.prepare()
        case .success, .warning: notification.prepare()
        }
    }

    static func play(_ event: Event, enabled: Bool) {
        guard enabled else { return }
        switch event {
        case .bookmarkToggled, .quickAction: lightImpact.impactOccurred()
        case .chapterBoundary: softImpact.impactOccurred()
        case .pageTurn, .sliderChapterTick:
            selection.selectionChanged()
            selection.prepare()
        case .success: notification.notificationOccurred(.success)
        case .warning: notification.notificationOccurred(.warning)
        }
    }
}
