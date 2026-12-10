import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ReaderGoToSheet: View {
    let kinds: [ReaderJumpTargetKind]
    let onCancel: () -> Void
    let onSubmit: (ReaderJumpTargetResult) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        let target = ReaderJumpTargetParser.parse(input, allowing: kinds)
        let invalid = target == nil && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                Text("이동할 위치")
                    .font(ReadingTypography.heading)
                    .accessibilityAddTraits(.isHeader)
                TextField(placeholder, text: $input)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .focused($inputFocused)
                    .submitLabel(.go)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityLabel(Text(placeholder))
                    .onSubmit { if let target { onSubmit(target) } }
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    ForEach(kinds, id: \.self) { kind in
                        hint(for: kind)
                    }
                    if invalid {
                        Text("위 형식과 범위에 맞게 입력해 주세요.")
                            .foregroundStyle(.red)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.item)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button(role: .cancel, action: onCancel) {
                    Text("취소")
                        .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    if let target { onSubmit(target) }
                } label: {
                    Text("이동")
                        .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(target == nil)
            }
            .frame(maxWidth: 560, minHeight: ReadingSpacing.minTouchTarget)
            .padding(.horizontal, ReadingSpacing.gutter)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.medium] : [.height(220)])
        .presentationDragIndicator(.visible)
        .task { inputFocused = true }
    }

    private var placeholder: LocalizedStringKey {
        let allowsPercent = kinds.contains(.percent)
        switch kinds.first {
        case .page: return allowsPercent ? "쪽 번호 또는 진행률(%)" : "쪽 번호"
        case .chapter: return allowsPercent ? "장 번호 또는 진행률(%)" : "장 번호"
        case .percent, nil: return "진행률(%)"
        }
    }

    private func hint(for kind: ReaderJumpTargetKind) -> Text {
        switch kind {
        case let .page(total): Text("쪽 번호: 1–\(total)")
        case let .chapter(total): Text("장 번호: 1–\(total)")
        case .percent:
            if kinds.count == 1 {
                Text("읽기 진행률: 0–100 (예: 25)")
            } else {
                Text("읽기 진행률: 0%–100% (예: 25%)")
            }
        }
    }
}
