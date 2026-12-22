import DesignSystem
import Foundation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ReaderGoToSheet: View {
    let pageCount: Int
    let onCancel: () -> Void
    let onSubmit: (Int) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        let page = ReaderJumpTargetParser.page(from: input, total: pageCount)
        let invalid = page == nil && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                Text("이동할 페이지")
                    .font(ReadingTypography.heading)
                    .accessibilityAddTraits(.isHeader)
                TextField(text: $input, prompt: Text(verbatim: range)) { Text("이동할 페이지") }
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .focused($inputFocused)
                    .submitLabel(.go)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityHint(Text(verbatim: range))
                    .onSubmit { if let page { onSubmit(page) } }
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
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    if let page { onSubmit(page) }
                } label: {
                    Text("이동")
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .disabled(page == nil)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.medium] : [.height(200)])
        .presentationDragIndicator(.visible)
        .task { inputFocused = true }
    }

    private var range: String { "1–\(pageCount.formatted())" }
}
