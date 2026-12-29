import DesignSystem
import SwiftUI
import TextEngine

struct ReaderSearchSummary: View {
    /// nil while searching. Zero is a completed, empty search.
    let count: Int?
    let truncated: Bool
    let documentPages: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize || truncated
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Group {
                if let count {
                    if truncated {
                        Text("검색 결과가 많아 처음 \(count)개만 표시해요.")
                    } else {
                        Text("검색 결과 \(count)개")
                    }
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                        Text("검색하는 중…")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let documentPages {
                Text("전체 \(documentPages)")
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
        }
        .font(.footnote.weight(.medium).monospacedDigit())
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

struct ReaderSearchResultLabel: View {
    let location: String?
    let excerpt: SearchExcerpt
    let selected: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .center, spacing: ReadingSpacing.compact) {
            VStack(alignment: .leading, spacing: 6) {
                if let location {
                    Text(verbatim: location)
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SearchExcerptText(excerpt: excerpt)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            } else if !typeSize.isAccessibilitySize {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
    }
}
