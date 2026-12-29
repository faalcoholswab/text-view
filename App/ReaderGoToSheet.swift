import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ReaderGoToSheet: View {
    let pageCount: Int
    var positionLabel: String? = nil
    var estimated = false
    var canNavigate = true
    let onCancel: () -> Void
    let onSubmit: (Int) -> Void

    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        let page = ReaderJumpTargetParser.page(from: input, total: pageCount)
        let invalid = pageCount > 0 && page == nil && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                Text("이동할 페이지")
                    .font(ReadingTypography.heading)
                    .accessibilityAddTraits(.isHeader)
                if let positionLabel {
                    Text("현재 위치 \(positionLabel)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if pageCount == 0 {
                    Label("전체 쪽수가 표시되면 이동할 수 있어요.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if estimated {
                    Label("예상 쪽수예요. 계산이 끝나면 달라질 수 있어요.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextField(text: $input, prompt: Text(verbatim: range)) { Text("이동할 페이지") }
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .focused($inputFocused)
                    .submitLabel(.go)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityHint(Text(verbatim: range))
                    .onSubmit { if canNavigate, let page { onSubmit(page) } }
                if invalid {
                    Text("\(range) 사이의 숫자를 입력해 주세요.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.compact)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button(role: .cancel, action: onCancel) {
                    Text("취소")
                        .padding(.horizontal, 8)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    if canNavigate, let page { onSubmit(page) }
                } label: {
                    Text("이동")
                        .padding(.horizontal, 12)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(page == nil || !canNavigate)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task { inputFocused = true }
    }

    private var range: String {
        pageCount > 0 ? "1–\(pageCount.formatted())" : String(localized: "이동할 페이지")
    }
}
