import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct ReaderInlineSearchBar: View {
    let state: ReaderInlineSearchState
    var hapticsEnabled: Bool = true
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onOpenResults: () -> Void
    let onClose: () -> Void

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if state.isPresented {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ReadingSpacing.compact) {
                    searchSummary(queryWidth: 88)
                    controls
                }
                VStack(spacing: ReadingSpacing.tight) {
                    searchSummary(queryWidth: 152)
                    controls
                }
            }
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.vertical, ReadingSpacing.tight)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(ReadingColor.text.opacity(0.16), lineWidth: 1 / displayScale)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        }
    }

    private func searchSummary(queryWidth: CGFloat) -> some View {
        HStack(spacing: ReadingSpacing.compact) {
            HStack(spacing: ReadingSpacing.tight) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                Text(verbatim: state.query)
                    .lineLimit(1)
            }
            .foregroundStyle(ReadingColor.muted)
            .frame(maxWidth: queryWidth, alignment: .leading)

            Text(verbatim: state.displayCounter)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(Text("검색 결과 \(state.displayCounter)"))
        }
        .font(ReadingTypography.label)
        .foregroundStyle(ReadingColor.text)
    }

    private var controls: some View {
        HStack(spacing: ReadingSpacing.compact) {
            control("chevron.up", label: "이전 검색 결과", haptic: .pageTurn, action: onPrevious)
                .disabled(!state.hasMatches)
            control("chevron.down", label: "다음 검색 결과", haptic: .pageTurn, action: onNext)
                .disabled(!state.hasMatches)
            control("list.bullet", label: "검색 결과 목록", haptic: .quickAction, action: onOpenResults)
            control("xmark", label: "검색 닫기", haptic: .quickAction, action: onClose)
        }
    }

    private func control(
        _ symbol: String,
        label: LocalizedStringKey,
        haptic: ReaderHaptics.Event,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            ReaderHaptics.play(haptic, enabled: hapticsEnabled)
            action()
        } label: {
            Image(systemName: symbol)
                .font(ReadingTypography.chromeIcon)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }
}
