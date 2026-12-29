import SwiftUI

struct TodayReadingLabel: View {
    let progress: String
    let fraction: Double
    let streak: Int
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 48

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 14))
        let achieved = fraction >= 1
        layout {
            ZStack {
                Circle().stroke(Color.accentColor.opacity(0.14), lineWidth: 5)
                if fraction > 0 {
                    Circle()
                        .trim(from: 0, to: min(1, fraction))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Image(systemName: achieved ? "checkmark" : "book.closed.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: diameter, height: diameter)
            .padding(3)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("오늘 읽은 시간")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(verbatim: progress)
                    .font(.headline.monospacedDigit())
                if achieved {
                    Text("목표 달성")
                        .font(.subheadline.weight(.medium))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if streak > 0 {
                Label {
                    Text("\(streak)일 연속")
                } icon: {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                .font(.footnote.weight(.semibold))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("읽기 통계"))
        .accessibilityValue(summary)
    }

    private var summary: Text {
        let duration = Text("오늘 읽은 시간") + Text(verbatim: " " + progress)
        let result = fraction >= 1 ? duration + Text(verbatim: ", ") + Text("목표 달성") : duration
        return streak > 0 ? result + Text(verbatim: ", ") + Text("\(streak)일 연속") : result
    }
}
