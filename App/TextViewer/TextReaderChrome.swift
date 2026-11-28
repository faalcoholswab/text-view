import DesignSystem
import ReaderCore
import SwiftUI

/// The position slider and its summary line. The dragged position lives here, so scrubbing
/// redraws only this bar; the document moves once, on release.
@MainActor
struct TextReaderProgressControls: View {
    let model: TextViewerViewModel
    let paged: Bool
    let quickJumps: Bool
    let bookmarks: [Bookmark]
    let palette: ReaderPalette
    @Binding var scrubbing: Bool
    let noteInteraction: () -> Void
    @State private var scrubPosition = 0.0

    var body: some View {
        let fraction = scrubbing ? scrubPosition : model.fraction
        let line = TextViewerView.summary(
            fraction: fraction, page: model.pagePosition, paged: paged, scrubbing: scrubbing
        )
        return VStack(spacing: 0) {
            HStack(spacing: ReadingSpacing.tight) {
                if quickJumps { bookmarkJump(-1) }
                Slider(
                    value: Binding(
                        get: { scrubbing ? scrubPosition : model.fraction },
                        set: {
                            if scrubbing {
                                scrubPosition = $0
                            } else {
                                noteInteraction()
                                model.seek(to: $0)
                            }
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        noteInteraction()
                        if editing { scrubPosition = model.fraction }
                        scrubbing = editing
                        if !editing { model.seek(to: scrubPosition) }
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

    private func bookmarkJump(_ direction: Int) -> some View {
        let target = bookmark(toward: direction)
        return Button {
            noteInteraction()
            if let target { model.jump(to: target.byteOffset) }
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

    /// The nearest saved bookmark before or after the shown position; saved progress stands in only
    /// until the shown window is laid out.
    private func bookmark(toward direction: Int) -> Bookmark? {
        let current = model.visibleOffset ?? model.byteOffset
        return direction < 0
            ? bookmarks.filter { $0.byteOffset < current }.max { $0.byteOffset < $1.byteOffset }
            : bookmarks.filter { $0.byteOffset > current }.min { $0.byteOffset < $1.byteOffset }
    }
}

/// The footer reads the position itself, so a page turn redraws only this line rather than the whole reader.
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
