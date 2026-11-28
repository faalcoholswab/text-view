import DesignSystem
import ReaderCore
import SwiftUI

/// Compact format label shown on library, recent, and remote rows.
struct FormatBadge: View {
    let format: BookFormat
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption2) private var horizontalPadding: CGFloat = 7
    @ScaledMetric(relativeTo: .caption2) private var verticalPadding: CGFloat = 2

    var body: some View {
        Text(format.badgeTitle)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ReadingColor.muted)
            .padding(.horizontal, min(horizontalPadding, 12))
            .padding(.vertical, min(verticalPadding, 5))
            .background(ReadingColor.panel, in: Capsule(style: .continuous))
            .overlay(Capsule(style: .continuous).strokeBorder(ReadingColor.muted.opacity(0.35), lineWidth: 0.5))
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
            .accessibilityLabel(format.displayName)
    }
}

/// Subtle decorative progress bar paired with `ReadingProgressLabel` on started books.
struct BookProgressTrack: View {
    let fraction: Double

    private var clamped: Double {
        fraction.isFinite ? min(max(fraction, 0), 1) : 0
    }

    var body: some View {
        ProgressView(value: clamped, total: 1.0)
            .progressViewStyle(.linear)
            .tint(ReadingColor.accent)
            .accessibilityHidden(true)
    }
}

extension BookFormat {
    var localizedDisplayName: String {
        switch self {
        case .plainText: return String(localized: "텍스트")
        case .pdf: return "PDF"
        case .epub: return String(localized: "전자책 (EPUB)")
        case .comicArchive: return String(localized: "만화 압축 파일")
        case .html: return String(localized: "HTML 문서")
        case .markdown: return String(localized: "Markdown 문서")
        case .fb2: return String(localized: "전자책 (FB2)")
        case .docx: return String(localized: "Word 문서 (DOCX)")
        case .mobi: return String(localized: "Kindle 전자책 (MOBI/AZW3)")
        }
    }

    var badgeTitle: String {
        switch self {
        case .plainText: return String(localized: "텍스트")
        case .comicArchive: return String(localized: "만화")
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        case .html: return "HTML"
        case .markdown: return "MD"
        case .fb2: return "FB2"
        case .docx: return "DOCX"
        case .mobi: return "MOBI"
        }
    }
}
