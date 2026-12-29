import SwiftUI

/// The cover and the reading action belong to one large button.
struct ResumeBookLabel<Cover: View>: View {
    let title: String
    let author: String?
    let format: String
    let lastOpened: Text?
    let fraction: Double?
    let ink: BookInk
    @ViewBuilder let cover: (CGFloat) -> Cover
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 102

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 18))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 16))
        let background = scheme == .dark ? ink.bottom : ink.top
        let wide = horizontalSize == .regular && !typeSize.isAccessibilitySize
        let size = min(max(width, wide ? 124 : 88), 136)
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        layout {
            cover(size)
                .frame(width: size, height: size * 1.5)
                .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 6)
                .shadow(color: .black.opacity(0.10), radius: 2, x: 0, y: 1)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                    if let author, !author.isEmpty {
                        Text(verbatim: author)
                            .font(.subheadline)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    }
                    HStack(spacing: 5) {
                        Text(verbatim: format)
                        if let lastOpened {
                            Text(verbatim: "·").accessibilityHidden(true)
                            lastOpened
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                if let fraction {
                    ShelfProgress(fraction: fraction, tint: scheme == .dark ? ink.light : ink.top)
                }
                if !wide { resumeAction }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if wide { resumeAction }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(
            LinearGradient(
                colors: [background.opacity(scheme == .dark ? 0.37 : 0.16), background.opacity(0.055)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: shape
        )
        .overlay {
            shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.55 : 0.08), lineWidth: 1)
        }
        .contentShape(shape)
    }

    private var resumeAction: some View {
        HStack(spacing: 7) {
            Image(systemName: "book.fill")
                .accessibilityHidden(true)
            Text(fraction == 1 ? "책 열기" : "이어 읽기")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(scheme == .dark ? ink.top : .white)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .background(scheme == .dark ? ink.light : ink.top, in: Capsule())
    }
}

struct ShelfProgress: View {
    let fraction: Double
    var tint: Color = .accentColor
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let value = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            ProgressView(value: value, total: 1)
                .progressViewStyle(.linear)
                .tint(tint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            Text(value, format: .percent.precision(.fractionLength(0)))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .fixedSize(horizontal: true, vertical: true)
        }
        .accessibilityHidden(true)
    }
}

extension View {
    // Put the reading value on the button, not on a nested progress indicator.
    func shelfReadingValue(_ fraction: Double?) -> some View {
        let value = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        let label = value.map {
            Text("읽은 비율") + Text(verbatim: " ") + Text($0, format: .percent.precision(.fractionLength(0)))
        }
        return accessibilityValue(label ?? Text(verbatim: ""))
    }
}

struct ShelfBookCaption: View {
    let title: String
    let format: String
    let linked: Bool
    let fraction: Double?
    let unread: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                Text(verbatim: format)
                if linked {
                    Image(systemName: "link")
                        .accessibilityLabel("원본 연결")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let fraction {
                ShelfProgress(fraction: fraction)
            } else {
                Text(unread ? "아직 안 읽음" : "읽는 중")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ShelfListDetails: View {
    let title: String
    let author: String?
    let format: String
    let date: Text
    let linked: Bool
    let fraction: Double
    let isSelecting: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let metadata = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 6))
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                if let author, !author.isEmpty {
                    Text(verbatim: author)
                        .font(.subheadline)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                }
                metadata {
                    Text(verbatim: format)
                        .fontWeight(.medium)
                    if !typeSize.isAccessibilitySize {
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    date
                    if linked {
                        Image(systemName: "link")
                            .accessibilityLabel("원본 연결")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                if fraction > 0 {
                    ShelfProgress(fraction: fraction)
                        .frame(maxWidth: 340)
                        .padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !isSelecting && !typeSize.isAccessibilitySize {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct ShelfFormatLabel: View {
    let name: String
    let count: Int
    let selected: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let onFill: Color = scheme == .dark ? .black : .white
        HStack(spacing: 6) {
            Text(verbatim: name)
                .font(.subheadline.weight(selected ? .semibold : .medium))
            Text("\(count)")
                .font(.caption.weight(.medium).monospacedDigit())
                .opacity(contrast == .increased ? 1 : 0.8)
        }
        .fixedSize()
        .foregroundStyle(selected ? onFill : .primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(selected ? Color.primary : Color.primary.opacity(0.065), in: Capsule())
        .overlay {
            if contrast == .increased {
                Capsule().strokeBorder(Color.primary, lineWidth: 1)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
