#if canImport(SwiftUI)
import SwiftUI

public struct EmptyState: View {
    private let title: LocalizedStringKey
    private let message: LocalizedStringKey
    private let systemImage: String
    private let actionTitle: LocalizedStringKey?
    private let action: (() -> Void)?

    @ScaledMetric(relativeTo: .body) private var scaledGroupSpacing = ReadingSpacing.item
    @ScaledMetric(relativeTo: .body) private var scaledCornerRadius = ReadingSpacing.item

    public init(title: LocalizedStringKey, message: LocalizedStringKey, systemImage: String) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.actionTitle = nil
        self.action = nil
    }

    public init(
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        systemImage: String,
        actionTitle: LocalizedStringKey,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: min(scaledGroupSpacing + 4, 24)) {
            VStack(spacing: min(scaledGroupSpacing, 20)) {
                Image(systemName: systemImage)
                    .font(.largeTitle.weight(.regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(ReadingColor.accent)
                    .accessibilityHidden(true)
                VStack(spacing: ReadingSpacing.tight + 2) {
                    Text(title)
                        .font(ReadingTypography.heading)
                        .foregroundStyle(ReadingColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(message)
                        .font(ReadingTypography.body)
                        .foregroundStyle(ReadingColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 420)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)

            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(ReadingTypography.body.weight(.medium))
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .padding(.horizontal, ReadingSpacing.item)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, ReadingSpacing.section - 4)
        .padding(.horizontal, ReadingSpacing.gutter)
        .frame(maxWidth: .infinity)
        .background(
            ReadingColor.panel,
            in: RoundedRectangle(cornerRadius: min(scaledCornerRadius + 4, 22), style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: min(scaledCornerRadius + 4, 22), style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}
#endif
