import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct ReaderInlineSearchBar: View {
    let state: ReaderInlineSearchState
    var hapticsEnabled: Bool = true
    var pageLabel: String? = nil
    var isNavigating = false
    var isTruncated = false
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onOpenResults: () -> Void
    let onClose: () -> Void
    let onMoveBar: (Bool) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if state.isPresented {
            let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
            VStack(spacing: ReadingSpacing.tight) {
                if typeSize.isAccessibilitySize {
                    query
                    position
                    counter
                    controls
                } else {
                    HStack(spacing: ReadingSpacing.compact) {
                        query
                        position
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: ReadingSpacing.tight) {
                            counter
                            Spacer(minLength: 0)
                            controls
                        }
                        VStack(spacing: 0) {
                            counter
                            controls
                        }
                    }
                }
            }
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.top, 16)
            .padding(.bottom, ReadingSpacing.tight)
            .frame(maxWidth: 500)
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.tertiary)
                    .frame(width: 32, height: 4)
                    .padding(.top, 6)
                    .accessibilityHidden(true)
            }
            .readerControlSurface(in: shape)
            .simultaneousGesture(DragGesture(minimumDistance: 18, coordinateSpace: .global).onEnded { drag in
                let delta = drag.translation
                guard abs(delta.height) > abs(delta.width), abs(delta.height) > 26 else { return }
                onMoveBar(delta.height < 0)
            })
        }
    }

    private var query: some View {
        HStack(spacing: ReadingSpacing.tight) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: state.query)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
        }
        .font(ReadingTypography.label.weight(.medium))
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: state.barAtTop ? Text("검색 막대를 아래로 이동") : Text("검색 막대를 위로 이동")) {
            onMoveBar(!state.barAtTop)
        }
    }

    @ViewBuilder
    private var position: some View {
        if isNavigating {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("이동하는 중")
        } else if let pageLabel {
            Text(verbatim: pageLabel)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .accessibilityLabel(Text("현재 위치 \(pageLabel)"))
        }
    }

    private var counter: some View {
        let value = state.displayCounter + (isTruncated ? "+" : "")
        return Text(verbatim: value)
            .font(ReadingTypography.label.weight(.semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(Text("검색 결과 \(value)"))
    }

    private var controls: some View {
        HStack(spacing: 0) {
            control("chevron.up", label: "이전 검색 결과", haptic: .pageTurn, action: onPrevious)
                .disabled(!state.hasMatches || isNavigating)
            control("chevron.down", label: "다음 검색 결과", haptic: .pageTurn, action: onNext)
                .disabled(!state.hasMatches || isNavigating)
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
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(label))
    }
}
