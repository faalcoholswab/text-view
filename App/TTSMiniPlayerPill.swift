import DesignSystem
import Foundation
import SwiftUI

@MainActor
struct TTSMiniPlayerPill: View {
    let isPaused: Bool
    let rate: Double
    var sleepDeadline: ContinuousClock.Instant? = nil
    let palette: ReaderPalette
    let hapticsEnabled: Bool
    let onTogglePlayback: () -> Void
    let onCycleRate: () -> Void
    let onExpand: () -> Void
    let onStop: () -> Void

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ReadingSpacing.compact) {
                playback
                speed
                countdown
                expand
                stop
            }
            VStack(spacing: 0) {
                HStack(spacing: ReadingSpacing.compact) {
                    playback
                    speed
                    expand
                    stop
                }
                countdown
            }
        }
        .padding(.horizontal, ReadingSpacing.compact)
        .padding(.vertical, ReadingSpacing.tight)
        .foregroundStyle(palette.text)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, palette.isDark ? .dark : .light)
        }
        .overlay {
            Capsule().strokeBorder(palette.chromeBorder, lineWidth: 1 / displayScale)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("읽어 주기 제어")
    }

    private var playback: some View {
        iconButton(isPaused ? "계속 읽기" : "일시 정지", symbol: isPaused ? "play.fill" : "pause.fill",
                   action: onTogglePlayback)
    }

    private var speed: some View {
        let multiplier = rate.formatted(.number.precision(.fractionLength(0...2)))
        return Button { perform(onCycleRate) } label: {
            Text(verbatim: "\(multiplier)×")
                .font(ReadingTypography.label.monospacedDigit())
                .fixedSize()
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .accessibilityLabel("읽는 속도")
        .accessibilityValue("\(multiplier)배")
    }

    @ViewBuilder
    private var countdown: some View {
        if let sleepDeadline {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let remaining = ContinuousClock().now.duration(to: sleepDeadline).components
                let seconds = max(0, remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0))
                let minutes = (seconds + 59) / 60
                HStack(spacing: ReadingSpacing.tight) {
                    Image(systemName: "moon.fill")
                        .accessibilityHidden(true)
                    Text(verbatim: seconds > 60
                         ? Duration.seconds(minutes * 60).formatted(.units(allowed: [.minutes], width: .narrow))
                         : Duration.seconds(seconds).formatted(.units(allowed: [.seconds], width: .narrow)))
                }
                .font(ReadingTypography.label.monospacedDigit())
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("수면 타이머")
                .accessibilityValue(seconds > 60
                    ? Text("\(minutes)분 남음") : Text("\(seconds / 60)분 \(seconds % 60)초 남음"))
            }
        }
    }

    private var expand: some View {
        iconButton("읽어 주기 제어 펼치기", symbol: "chevron.up", action: onExpand)
    }

    private var stop: some View {
        iconButton("읽어 주기 중지", symbol: "xmark", action: onStop)
    }

    private func iconButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button { perform(action) } label: {
            Image(systemName: symbol)
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .accessibilityLabel(Text(title))
    }

    private func perform(_ action: () -> Void) {
        ReaderHaptics.play(.quickAction, enabled: hapticsEnabled)
        action()
    }
}
