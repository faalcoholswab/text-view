#if canImport(SwiftUI)
import SwiftUI

public struct ReadingProgressLabel: View {
    private let fraction: Double
    private let color: Color

    public init(fraction: Double, color: Color = ReadingColor.muted) {
        self.fraction = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        self.color = color
    }

    public var body: some View {
        let percentage = Text(fraction, format: .percent.precision(.fractionLength(0)))
        percentage
            .font(ReadingTypography.label.monospacedDigit())
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text("읽은 비율"))
            .accessibilityValue(percentage)
    }
}
#endif
