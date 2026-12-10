import DesignSystem
import Foundation
import ReaderCore
import SwiftUI

@MainActor
struct ReaderScrubberBar: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var chapterStarts: [Double]
    var accentColor: Color
    var trackColor: Color
    var hapticsEnabled: Bool
    var accessibilityStep: Double?
    var barHeight: CGFloat
    var previewDetail: (Double) -> String
    var onEditingChanged: (Bool) -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState private var gestureActive = false
    @State private var dragPosition: Double?

    init(
        value: Binding<Double>,
        range: ClosedRange<Double> = 0...1,
        chapterStarts: [Double] = [],
        accentColor: Color = .accentColor,
        trackColor: Color = .secondary.opacity(0.25),
        hapticsEnabled: Bool = true,
        accessibilityStep: Double? = nil,
        barHeight: CGFloat = 32,
        previewDetail: @escaping (Double) -> String,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        _value = value
        self.range = range
        self.chapterStarts = chapterStarts
        self.accentColor = accentColor
        self.trackColor = trackColor
        self.hapticsEnabled = hapticsEnabled
        self.accessibilityStep = accessibilityStep
        self.barHeight = barHeight
        self.previewDetail = previewDetail
        self.onEditingChanged = onEditingChanged
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let inset = min(12, width / 2)
            let trackWidth = width - 2 * inset
            let progress = dragPosition ?? normalized(value)
            let thumb = inset + trackWidth * physicalPosition(progress)
            let start = inset + trackWidth * physicalPosition(0)
            let trackCenter = proxy.size.height / 2
            let thumbRadius: CGFloat = 11

            ZStack {
                Capsule()
                    .fill(trackColor)
                    .frame(width: trackWidth, height: 4)
                    .position(x: width / 2, y: trackCenter)
                Capsule()
                    .fill(accentColor)
                    .frame(width: abs(thumb - start), height: 4)
                    .position(x: (thumb + start) / 2, y: trackCenter)
                chapterDots(inset: inset, trackWidth: trackWidth)
                Circle()
                    .fill(accentColor)
                    .overlay { Circle().strokeBorder(.background, lineWidth: 2) }
                    .frame(width: 2 * thumbRadius, height: 2 * thumbRadius)
                    .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                    .position(x: thumb, y: trackCenter)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($gestureActive) { _, active, _ in active = true }
                    .onChanged { updateDrag(x: $0.location.x, inset: inset, trackWidth: trackWidth) }
                    .onEnded { _ in endDrag() }
            )
            .overlay {
                if let dragPosition {
                    ReaderScrubPreviewLayout(
                        thumb: thumb, inset: inset, bottom: trackCenter - thumbRadius - ReadingSpacing.compact
                    ) {
                        preview(at: denormalized(dragPosition))
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(height: barHeight)
        .onChange(of: gestureActive) { _, active in
            if !active { endDrag() }
        }
        .onDisappear(perform: endDrag)
        .accessibilityRepresentation {
            if let accessibilityStep {
                Slider(value: $value, in: range, step: accessibilityStep, label: {
                    Text("읽기 진행률")
                }, onEditingChanged: onEditingChanged)
                .accessibilityValue(Text(verbatim: previewDetail(value)))
            } else {
                Slider(value: $value, in: range, label: {
                    Text("읽기 진행률")
                }, onEditingChanged: onEditingChanged)
                .accessibilityValue(Text(verbatim: previewDetail(value)))
            }
        }
    }

    private func chapterDots(inset: CGFloat, trackWidth: CGFloat) -> some View {
        let positions = ScrubberTickLayout.coalesce(positions: chapterStarts).map { physicalPosition($0.position) }
        return Canvas { context, size in
            let y = size.height / 2 + 6
            for position in positions {
                let center = inset + trackWidth * position
                context.fill(
                    Path(ellipseIn: CGRect(x: center - 1.5, y: y, width: 3, height: 3)),
                    with: .color(accentColor.opacity(0.42))
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func preview(at value: Double) -> some View {
        Text(verbatim: previewDetail(value))
            .font(.caption.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(.primary.opacity(0.12)) }
            .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
    }

    private func normalized(_ value: Double) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return min(max((value - range.lowerBound) / span, 0), 1)
    }

    private func denormalized(_ progress: Double) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * progress
    }

    private func physicalPosition(_ progress: Double) -> CGFloat {
        CGFloat(layoutDirection == .rightToLeft ? 1 - progress : progress)
    }

    private func updateDrag(x: CGFloat, inset: CGFloat, trackWidth: CGFloat) {
        guard trackWidth > 0 else { return }
        let fraction = Double(min(max((x - inset) / trackWidth, 0), 1))
        let progress = layoutDirection == .rightToLeft ? 1 - fraction : fraction
        let previous = dragPosition ?? normalized(value)
        let isStarting = dragPosition == nil
        dragPosition = progress
        if isStarting { onEditingChanged(true) }
        if ScrubberTickLayout.crossedChapterBoundary(
            from: previous, to: progress, chapterStarts: chapterStarts
        ) != nil {
            ReaderHaptics.play(.sliderChapterTick, enabled: hapticsEnabled)
        }
        value = denormalized(progress)
    }

    private func endDrag() {
        guard dragPosition != nil else { return }
        dragPosition = nil
        onEditingChanged(false)
    }

    @ViewBuilder
    static func positionReadout<Label: View>(
        onTapPosition: (() -> Void)? = nil, hidesStaticLabel: Bool = false, @ViewBuilder label: () -> Label
    ) -> some View {
        if let onTapPosition {
            Button(action: onTapPosition) {
                HStack(spacing: 4) {
                    label()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHint("이동할 위치를 입력해요.")
        } else {
            label().accessibilityHidden(hidesStaticLabel)
        }
    }
}

private struct ReaderScrubPreviewLayout: Layout {
    let thumb: CGFloat
    let inset: CGFloat
    let bottom: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let bubble = subviews.first else { return }
        let width = min(bubble.sizeThatFits(.unspecified).width, bounds.width - 2 * inset)
        let size = ProposedViewSize(width: width, height: nil)
        let center = min(max(thumb, inset + width / 2), bounds.width - inset - width / 2)
        bubble.place(at: CGPoint(x: bounds.minX + center, y: bounds.minY + bottom), anchor: .bottom, proposal: size)
    }
}

enum ReaderScrubberLabel {
    static func page(_ index: Int) -> String {
        String(localized: "\(index + 1)쪽")
    }

    static func pages(_ first: Int, through last: Int? = nil, total: Int, estimated: Bool = false) -> String {
        let page = first.formatted()
        let position = if let last, last != first { "\(page)–\(last.formatted())" } else { page }
        let count = total.formatted()
        return estimated
            ? String(localized: "약 \(position) / \(count)쪽")
            : String(localized: "\(position) / \(count)쪽")
    }

    static func percent(_ fraction: Double) -> String {
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
        return "\(percent)%"
    }
}

@MainActor
struct PageReaderScrubberControls: View {
    let page: Int
    let pageCount: Int
    let enabled: Bool
    let rightToLeft: Bool
    let palette: ReaderPalette
    let go: (Int) -> Void
    let step: (Int) -> Void
    let scrubbingChanged: (Bool) -> Void
    var span: ((Int) -> PageReaderSpan)? = nil
    var showsSlider = true
    var onTapPosition: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var scrubPage: Double?

    var body: some View {
        let hasSlider = showsSlider && pageCount > 1
        let summary = ReaderScrubberBar.positionReadout(
            onTapPosition: onTapPosition, hidesStaticLabel: hasSlider
        ) {
            Text(verbatim: pageLabel(at: scrubPage ?? Double(page)))
                .font(ReadingTypography.label.monospacedDigit())
        }
        .foregroundStyle(palette.secondary)
        .disabled(onTapPosition != nil && !enabled)
        Group {
            if hasSlider && dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: ReadingSpacing.tight) {
                    slider
                    summary
                    pageButton(rightToLeft ? 1 : -1)
                    pageButton(rightToLeft ? -1 : 1)
                }
            } else if hasSlider {
                VStack(spacing: 2) {
                    HStack(spacing: ReadingSpacing.compact) {
                        pageButton(rightToLeft ? 1 : -1)
                        slider
                        pageButton(rightToLeft ? -1 : 1)
                    }
                    summary
                }
            } else {
                HStack {
                    pageButton(rightToLeft ? 1 : -1)
                    summary.frame(maxWidth: .infinity)
                    pageButton(rightToLeft ? -1 : 1)
                }
            }
        }
        .padding(.horizontal, ReadingSpacing.item)
        .foregroundStyle(palette.text)
    }

    private var slider: some View {
        ReaderScrubberBar(
            value: Binding(get: { scrubPage ?? Double(page) }, set: { value in
                if scrubPage != nil { scrubPage = value } else { go(pageIndex(at: value)) }
            }),
            range: 0...Double(pageCount - 1),
            accentColor: palette.accent, trackColor: palette.chromeBorder, hapticsEnabled: false,
            accessibilityStep: 1, barHeight: ReadingSpacing.minTouchTarget, previewDetail: pageLabel(at:),
            onEditingChanged: { editing in
                if editing {
                    scrubPage = Double(page)
                } else if let target = scrubPage {
                    scrubPage = nil
                    go(pageIndex(at: target))
                }
                scrubbingChanged(editing)
            }
        )
        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
        .accessibilityLabel("쪽 이동")
        .accessibilityHint(span == nil ? "위아래로 쓸어 한 쪽씩 이동해요." : "위아래로 쓸어 한 화면씩 이동해요.")
        .disabled(!enabled)
    }

    private func pageIndex(at value: Double) -> Int {
        min(max(Int(value.rounded()), 0), max(pageCount - 1, 0))
    }

    private func pageLabel(at value: Double) -> String {
        let index = pageIndex(at: value)
        let covered = span?(index) ?? PageReaderSpan(first: index, last: index, pageCount: pageCount)
        guard covered.pageCount > 0 else { return ReaderScrubberLabel.percent(0) }
        return ReaderScrubberLabel.pages(covered.first + 1, through: covered.last + 1, total: covered.pageCount)
    }

    private func pageButton(_ direction: Int) -> some View {
        let previous = direction < 0
        let target = page + direction
        return Button {
            step(target)
        } label: {
            Label(
                previous ? "이전 쪽" : "다음 쪽",
                systemImage: previous != rightToLeft ? "chevron.backward" : "chevron.forward"
            )
            .modifier(PageReaderNavigationLabelStyle(showsTitle: dynamicTypeSize.isAccessibilitySize))
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(!enabled || !(0..<pageCount).contains(target))
        .accessibilityHint(Text("\(targetPages(at: target))쪽으로 이동해요."))
    }

    private func targetPages(at index: Int) -> String {
        guard (0..<pageCount).contains(index) else { return "" }
        let covered = span?(index) ?? PageReaderSpan(first: index, last: index, pageCount: pageCount)
        let first = (covered.first + 1).formatted()
        return covered.first == covered.last ? first : "\(first)–\((covered.last + 1).formatted())"
    }
}

private struct PageReaderNavigationLabelStyle: ViewModifier {
    let showsTitle: Bool

    func body(content: Content) -> some View {
        if showsTitle { content.labelStyle(.titleAndIcon) } else { content.labelStyle(.iconOnly) }
    }
}
