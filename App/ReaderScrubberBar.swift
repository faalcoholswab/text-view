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
    var previewTitle: (Double) -> String?
    var previewDetail: (Double) -> String
    var previewETA: (Double) -> String?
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
        previewTitle: @escaping (Double) -> String? = { _ in nil },
        previewDetail: @escaping (Double) -> String,
        previewETA: @escaping (Double) -> String? = { _ in nil },
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        _value = value
        self.range = range
        self.chapterStarts = chapterStarts
        self.accentColor = accentColor
        self.trackColor = trackColor
        self.hapticsEnabled = hapticsEnabled
        self.previewTitle = previewTitle
        self.previewDetail = previewDetail
        self.previewETA = previewETA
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
                    .frame(width: 22, height: 22)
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
            .overlay(alignment: .top) {
                if let dragPosition {
                    let bubbleWidth = min(228, max(0, width - 16))
                    let halfBubble = bubbleWidth / 2
                    let edge = min(8, width / 2)
                    let center = min(max(thumb, halfBubble + edge), width - halfBubble - edge)
                    preview(at: denormalized(dragPosition))
                        .frame(width: bubbleWidth)
                        .alignmentGuide(.top) { $0[.bottom] + 6 }
                        .offset(x: center - width / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: 44)
        .onChange(of: gestureActive) { _, active in
            if !active { endDrag() }
        }
        .onDisappear(perform: endDrag)
        .accessibilityRepresentation {
            Slider(value: $value, in: range, label: {
                Text("읽기 진행률")
            }, onEditingChanged: onEditingChanged)
            .accessibilityValue(Text(verbatim: previewDetail(value)))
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
        VStack(alignment: .leading, spacing: 4) {
            if let title = previewTitle(value) {
                Text(verbatim: title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
            }
            Text(verbatim: previewDetail(value))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(2)
            if let eta = previewETA(value) {
                Text(verbatim: eta)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12))
        }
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
}
