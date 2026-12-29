import DesignSystem
import SwiftUI

@MainActor
struct ReaderSearchHistoryChips: View {
    let entries: [String]
    let onSelect: (String) -> Void
    let onRemove: (String) -> Void
    let onClear: () -> Void
    @State private var confirmsClear = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        title
                        clearButton
                    }
                } else {
                    HStack(spacing: ReadingSpacing.compact) {
                        title
                        Spacer(minLength: ReadingSpacing.compact)
                        clearButton
                    }
                }

                ScrollView(.horizontal) {
                    HStack(spacing: ReadingSpacing.compact) {
                        ForEach(entries, id: \.self) { query in
                            chip(query)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private var title: some View {
        Label {
            Text("최근 검색")
        } icon: {
            Image(systemName: "clock.arrow.circlepath")
                .accessibilityHidden(true)
        }
        .font(ReadingTypography.label.weight(.semibold))
        .foregroundStyle(ReadingColor.text)
        .accessibilityAddTraits(.isHeader)
    }

    private var clearButton: some View {
        Button {
            confirmsClear = true
        } label: {
            Text("모두 지우기")
                .font(ReadingTypography.label)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .confirmationDialog("최근 검색을 모두 지울까요?", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("모두 지우기", role: .destructive, action: onClear)
            Button("취소", role: .cancel) {}
        } message: {
            Text("일반 서재의 모든 책에 적용돼요.")
        }
    }

    private func chip(_ query: String) -> some View {
        Button {
            onSelect(query)
        } label: {
            Text(verbatim: query)
                .font(ReadingTypography.label)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 192)
                .clipped()
                .padding(.horizontal, ReadingSpacing.item)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .foregroundStyle(ReadingColor.text)
                .background(ReadingColor.panel, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                onRemove(query)
            } label: {
                Label("검색 기록에서 삭제", systemImage: "xmark")
            }
        }
        .accessibilityAction(named: Text("검색 기록에서 삭제")) {
            onRemove(query)
        }
    }
}
