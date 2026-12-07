import ArchiveKit
import DesignSystem
import SwiftUI
import UIKit

@MainActor
struct EPUBFootnoteSheet: View {
    @Environment(\.dismiss) private var dismiss

    let preview: EPUBFootnotePreview
    let palette: ReaderPalette?
    let isSensitive: Bool
    let onCopy: () -> Void
    let onJumpToTarget: () -> Void

    init(
        preview: EPUBFootnotePreview, palette: ReaderPalette? = nil,
        isSensitive: Bool = false,
        onCopy: @escaping () -> Void = {}, onJumpToTarget: @escaping () -> Void
    ) {
        self.preview = preview
        self.palette = palette
        self.isSensitive = isSensitive
        self.onCopy = onCopy
        self.onJumpToTarget = onJumpToTarget
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    bodyText
                    if preview.isTruncated {
                        Text("각주의 일부만 표시됩니다.")
                            .font(.footnote)
                            .foregroundStyle(palette?.secondary ?? Color(uiColor: .secondaryLabel))
                    }
                }
                .frame(maxWidth: 600, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
        }
        .foregroundStyle(palette?.text ?? Color(uiColor: .label))
        .tint(palette?.accent ?? Color.accentColor)
        .presentationBackground(palette?.background ?? Color(uiColor: .systemBackground))
        .presentationDetents([.fraction(0.34), .medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var bodyText: some View {
        let text = Text(verbatim: preview.bodyText)
            .font(.body)
            .lineSpacing(5)
        if isSensitive {
            text
        } else {
            text.textSelection(.enabled)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("각주")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(palette?.chromeControlBackground ?? Color(uiColor: .secondarySystemFill), in: Capsule())
                .accessibilityAddTraits(.isHeader)
            if !preview.label.isEmpty {
                Text(verbatim: preview.label)
                    .font(.subheadline)
            }
            Spacer(minLength: 8)
            Button {
                dismiss()
            } label: {
                Label("닫기", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                copyButton
                jumpButton
            }
            VStack(alignment: .trailing, spacing: 8) {
                copyButton
                jumpButton
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var copyButton: some View {
        Button {
            ReaderClipboard.copy(preview.bodyText, isSensitive: isSensitive)
            onCopy()
        } label: {
            Text("복사")
                .frame(minWidth: 44, minHeight: 44)
        }
        .tint(palette?.text ?? Color(uiColor: .label))
    }

    private var jumpButton: some View {
        Button {
            dismiss()
            onJumpToTarget()
        } label: {
            Text("원문 위치로 이동")
                .fontWeight(.semibold)
                .frame(minWidth: 44, minHeight: 44)
        }
    }
}
