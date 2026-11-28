import DesignSystem
import SwiftUI

@MainActor
struct SmoothAutoScrollControlBar: View {
    let controller: SmoothAutoScrollController
    let palette: ReaderPalette
    let onSpeedChange: (Double) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(spacing: ReadingSpacing.tight) {
                    speed
                    HStack(spacing: ReadingSpacing.compact) { slower; faster; playback; close }
                }
            } else {
                HStack(spacing: ReadingSpacing.compact) { slower; speed; faster; playback; close }
            }
        }
        .padding(.horizontal, ReadingSpacing.compact)
        .padding(.vertical, ReadingSpacing.tight)
        .foregroundStyle(palette.text)
        .background(palette.chromeBackground, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(palette.chromeBorder)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("자동 스크롤")
    }

    private var speed: some View {
        Text("\(Int(controller.pointsPerSecond.rounded())) pt/s")
            .font(ReadingTypography.label.monospacedDigit())
            .fixedSize()
            .accessibilityLabel("스크롤 속도")
            .accessibilityValue("초당 \(Int(controller.pointsPerSecond.rounded()))포인트")
    }

    private var slower: some View {
        button("스크롤 느리게", icon: "minus") { changeSpeed(by: -SmoothAutoScrollController.speedStep) }
            .disabled(controller.pointsPerSecond <= SmoothAutoScrollController.speedRange.lowerBound)
    }

    private var faster: some View {
        button("스크롤 빠르게", icon: "plus") { changeSpeed(by: SmoothAutoScrollController.speedStep) }
            .disabled(controller.pointsPerSecond >= SmoothAutoScrollController.speedRange.upperBound)
    }

    private var playback: some View {
        button(controller.isPaused ? "스크롤 계속" : "스크롤 일시 정지",
               icon: controller.isPaused ? "play.fill" : "pause.fill", action: controller.togglePause)
    }

    private var close: some View {
        button("자동 스크롤 닫기", icon: "xmark", action: controller.stop)
    }

    private func button(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
            .accessibilityLabel(Text(title))
    }

    private func changeSpeed(by amount: Double) {
        controller.setSpeed(controller.pointsPerSecond + amount)
        onSpeedChange(controller.pointsPerSecond)
    }
}
