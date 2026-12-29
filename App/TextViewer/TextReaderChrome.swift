import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct TextReaderProgressControls: View {
    let model: TextViewerViewModel
    let quickJumps: Bool
    let bookmarks: [Bookmark]
    let palette: ReaderPalette
    let hapticsEnabled: Bool
    @Binding var scrubbing: Bool
    let noteInteraction: () -> Void
    var onTapPosition: (() -> Void)? = nil
    @State private var scrubPosition = 0.0

    var body: some View {
        let line = scrubbing ? pageLabel(at: scrubPosition) : currentLabel
        return VStack(spacing: 0) {
            HStack(spacing: ReadingSpacing.tight) {
                if quickJumps { bookmarkJump(-1) }
                ReaderScrubberBar(
                    value: Binding(
                        get: { scrubbing ? scrubPosition : currentPosition },
                        set: {
                            if scrubbing {
                                scrubPosition = $0
                            } else {
                                seek(to: $0)
                            }
                        }
                    ),
                    chapterStarts: model.chapterStarts,
                    accentColor: palette.accent,
                    trackColor: palette.chromeBorder,
                    hapticsEnabled: hapticsEnabled,
                    previewDetail: pageLabel(at:),
                    onEditingChanged: { editing in
                        noteInteraction()
                        if editing { scrubPosition = currentPosition }
                        scrubbing = editing
                        if !editing { seek(to: scrubPosition) }
                    }
                )
                .accessibilityLabel("읽을 위치")
                .accessibilityValue(Text(verbatim: line))
                .accessibilityHint("조절하면 문서의 다른 위치로 이동해요.")
                .frame(height: 32)
                .disabled(!model.canNavigate)
                if quickJumps { bookmarkJump(1) }
            }
            ReaderScrubberBar.positionReadout(onTapPosition: onTapPosition, hidesStaticLabel: true) {
                Text(verbatim: line)
                    .font(.footnote.monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(palette.secondary)
            .disabled(!model.canNavigate)
        }
        .padding(.horizontal, ReadingSpacing.gutter)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private var currentPosition: Double {
        model.pagePosition?.fraction ?? model.fraction
    }

    private var currentLabel: String {
        guard let page = model.pagePosition, page.count > 0 else { return ReaderScrubberLabel.percent(model.fraction) }
        return ReaderScrubberLabel.pages(page)
    }

    private func pageLabel(at fraction: Double) -> String {
        guard let page = model.pagePosition, page.count > 0 else { return ReaderScrubberLabel.percent(fraction) }
        let target = ReaderPageReadout.index(at: fraction, count: page.count) + 1
        return ReaderScrubberLabel.pages(target, total: page.count, estimated: !page.isExact)
    }

    private func seek(to fraction: Double) {
        noteInteraction()
        model.seek(to: fraction)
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
