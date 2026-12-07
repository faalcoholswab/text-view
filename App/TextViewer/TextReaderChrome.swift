import DesignSystem
import ReaderCore
import SwiftUI
import TextEngine

@MainActor
struct TextReaderProgressControls: View {
    let model: TextViewerViewModel
    let paged: Bool
    let quickJumps: Bool
    let bookmarks: [Bookmark]
    let palette: ReaderPalette
    let chapters: [TextChapter]
    let paceEstimator: ReadingPaceEstimator
    let hapticsEnabled: Bool
    @Binding var scrubbing: Bool
    let noteInteraction: () -> Void
    @State private var scrubPosition = 0.0

    var body: some View {
        let fraction = scrubbing ? scrubPosition : model.fraction
        let line = TextViewerView.summary(
            fraction: fraction, page: model.pagePosition, paged: paged && !scrubbing
        )
        return VStack(spacing: 0) {
            HStack(spacing: ReadingSpacing.tight) {
                if quickJumps { bookmarkJump(-1) }
                ReaderScrubberBar(
                    value: Binding(
                        get: { scrubbing ? scrubPosition : model.fraction },
                        set: {
                            if scrubbing {
                                scrubPosition = $0
                            } else {
                                seek(to: $0)
                            }
                        }
                    ),
                    chapterStarts: chapters.map { Double($0.byteOffset) / Double(max(model.fileSize, 1)) },
                    accentColor: palette.accent,
                    trackColor: palette.chromeBorder,
                    hapticsEnabled: hapticsEnabled,
                    previewTitle: { fraction in chapters.last { $0.byteOffset <= byteOffset(at: fraction) }?.title },
                    previewDetail: { TextViewerView.summary(fraction: $0, page: nil, paged: false) },
                    previewETA: { fraction in
                        guard let count = model.pagePosition?.count, paceEstimator.isMeasured else { return nil }
                        let remaining = ReadingPaceEstimator.estimateRemainingUnits(
                            progress: fraction, totalUnits: Double(count)
                        )
                        return paceEstimator.estimatedRemaining(units: remaining).map(ReaderETALabel.format)
                    },
                    onEditingChanged: { editing in
                        noteInteraction()
                        if editing { scrubPosition = model.fraction }
                        scrubbing = editing
                        if !editing { seek(to: scrubPosition) }
                    }
                )
                .accessibilityLabel("읽을 위치")
                .accessibilityValue(Text(verbatim: line))
                .accessibilityHint("조절하면 문서의 다른 위치로 이동해요.")
                .frame(minHeight: 44)
                .disabled(!model.canNavigate)
                if quickJumps { bookmarkJump(1) }
            }
            Text(verbatim: line)
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, ReadingSpacing.gutter)
        .padding(.vertical, ReadingSpacing.tight)
    }

    private func byteOffset(at fraction: Double) -> UInt64 {
        fraction >= 1 ? model.fileSize : UInt64(max(0, fraction) * Double(model.fileSize))
    }

    private func seek(to fraction: Double) {
        noteInteraction()
        model.jump(to: byteOffset(at: fraction))
    }

    private func bookmarkJump(_ direction: Int) -> some View {
        let target = bookmark(toward: direction)
        return Button {
            noteInteraction()
            if let target {
                ReaderHaptics.play(.quickAction, enabled: hapticsEnabled)
                model.jump(to: target.byteOffset)
            }
        } label: {
            Label(
                direction < 0 ? "이전 책갈피" : "다음 책갈피",
                systemImage: direction < 0 ? "chevron.backward.to.line" : "chevron.forward.to.line"
            )
            .labelStyle(.iconOnly)
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(target == nil || !model.canNavigate)
        .accessibilityHint(direction < 0 ? "읽는 위치 앞의 책갈피로 이동해요." : "읽는 위치 뒤의 책갈피로 이동해요.")
    }

    private func bookmark(toward direction: Int) -> Bookmark? {
        let current = model.visibleOffset ?? model.byteOffset
        return direction < 0
            ? bookmarks.filter { $0.byteOffset < current }.max { $0.byteOffset < $1.byteOffset }
            : bookmarks.filter { $0.byteOffset > current }.min { $0.byteOffset < $1.byteOffset }
    }
}

@MainActor
struct TextReaderStatusFooter: View {
    let model: TextViewerViewModel
    let paged: Bool
    let palette: ReaderPalette

    var body: some View {
        ReaderStatusFooter(
            text: TextViewerView.summary(fraction: model.fraction, page: model.pagePosition, paged: paged),
            palette: palette
        )
    }
}
