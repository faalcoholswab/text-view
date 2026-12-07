import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

struct ReaderEndOfBookCard: View {
    var bookTitle: String
    var readingTimeLabel: String? = nil
    var nextBookTitle: String? = nil
    var nextBookCover: UIImage? = nil
    var palette: ReaderPalette? = nil
    var onOpenNextBook: () -> Void
    var onRestart: () -> Void
    var onReturnToLibrary: () -> Void
    var onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color { palette?.accent ?? .accentColor }
    private var text: Color { palette?.text ?? .primary }
    private var secondary: Color { palette?.secondary ?? .secondary }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("완독했어요")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: bookTitle)
                        .font(.subheadline)
                        .foregroundStyle(secondary)
                }
            }

            if let readingTimeLabel {
                Label {
                    Text(verbatim: readingTimeLabel)
                } icon: {
                    Image(systemName: "clock").accessibilityHidden(true)
                }
                .font(.footnote)
                .foregroundStyle(secondary)
            }

            if let nextBookTitle {
                nextBookButton(title: nextBookTitle)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    secondaryButton(Text("다시 읽기"), action: onRestart)
                    secondaryButton(Text("서재로"), action: onReturnToLibrary)
                    secondaryButton(Text("닫기"), action: onDismiss)
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity)

                VStack(spacing: 8) {
                    secondaryButton(Text("다시 읽기"), action: onRestart)
                    secondaryButton(Text("서재로"), action: onReturnToLibrary)
                    secondaryButton(Text("닫기"), action: onDismiss)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 480)
        .foregroundStyle(text)
        .background {
            if let palette {
                shape.fill(palette.chromeBackground)
            } else {
                shape.fill(.regularMaterial)
            }
        }
        .overlay { shape.strokeBorder(palette?.chromeBorder ?? .primary.opacity(0.12)) }
        .accessibilityAction(.escape, onDismiss)
        .transition(reduceMotion ? .opacity : .offset(y: 16).combined(with: .opacity).animation(.easeOut(duration: 0.22)))
    }

    private func nextBookButton(title: String) -> some View {
        Button(action: onOpenNextBook) {
            HStack(spacing: 12) {
                if let nextBookCover {
                    Image(uiImage: nextBookCover)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 36, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("다음 권 이어 읽기")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(secondary)
                    Text(verbatim: title)
                        .font(.headline)
                        .foregroundStyle(text)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .frame(minHeight: 44)
            .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func secondaryButton(_ title: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            title
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

enum ReaderETALabel {
    static func format(_ eta: ReadingETADuration) -> String {
        if eta.totalMinutes <= 1 { return String(localized: "1분 미만") }
        if eta.hours == 0 { return String(localized: "약 \(eta.minutes)분 남음") }
        if eta.minutes == 0 { return String(localized: "약 \(eta.hours)시간 남음") }
        return String(localized: "약 \(eta.hours)시간 \(eta.minutes)분 남음")
    }
}
