import DesignSystem
import Foundation
import ReaderCore
import SwiftUI

extension LibraryView {
    @MainActor
    struct RenameBookSheet: View {
        let book: Book
        let library: LibrarySession

        @Environment(\.dismiss) private var dismiss
        @FocusState private var isFieldFocused: Bool
        @State private var draftTitle: String
        @State private var validationMessage: String?
        @State private var isSaving = false

        init(book: Book, library: LibrarySession) {
            self.book = book
            self.library = library
            _draftTitle = State(initialValue: book.title)
        }

        private var trimmedTitle: String {
            draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var isTitleEmpty: Bool {
            trimmedTitle.isEmpty
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        HStack(spacing: ReadingSpacing.tight) {
                            TextField("책 제목", text: $draftTitle)
                                .focused($isFieldFocused)
                                .submitLabel(.done)
                                .onSubmit { submit() }
                                .disabled(isSaving)
                                .accessibilityLabel("책 제목")
                                .accessibilityHint("서재에 표시할 새 제목을 입력해요.")
                            if !draftTitle.isEmpty && !isSaving {
                                Button {
                                    draftTitle = ""
                                    validationMessage = String(localized: "제목은 비워 둘 수 없어요.")
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(ReadingColor.muted)
                                        .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("입력 내용 지우기")
                            }
                        }
                    } header: {
                        Text("제목")
                    } footer: {
                        if let validationMessage {
                            Text(validationMessage)
                                .foregroundStyle(.red)
                        } else if isTitleEmpty {
                            Text("제목은 비워 둘 수 없어요.")
                                .foregroundStyle(.red)
                        } else {
                            Text("앞뒤 공백은 저장할 때 자동으로 정리돼요.")
                                .foregroundStyle(ReadingColor.muted)
                        }
                    }
                }
                .navigationTitle("제목 수정")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("취소") { dismiss() }
                            .disabled(isSaving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if isSaving {
                            ProgressView()
                                .accessibilityLabel("저장하는 중")
                        } else {
                            Button("저장") { submit() }
                                .fontWeight(.semibold)
                                .disabled(isTitleEmpty)
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(isSaving)
            .onChange(of: draftTitle) { _, _ in
                if !isTitleEmpty { validationMessage = nil }
            }
            .task {
                isFieldFocused = true
            }
        }

        private func submit() {
            let trimmed = trimmedTitle
            guard !trimmed.isEmpty else {
                validationMessage = String(localized: "제목은 비워 둘 수 없어요.")
                return
            }
            guard !isSaving else { return }
            if trimmed == book.title {
                dismiss()
                return
            }
            isSaving = true
            validationMessage = nil
            Task {
                defer { isSaving = false }
                do {
                    _ = try await library.write(refresh: .catalog) { try await $0.renameBook(book.id, title: trimmed) }
                    dismiss()
                } catch let error as LocalizedError {
                    validationMessage = error.errorDescription ?? String(localized: "제목을 저장하지 못했어요. 다시 시도해 주세요.")
                } catch {
                    validationMessage = String(localized: "제목을 저장하지 못했어요. 다시 시도해 주세요.")
                }
            }
        }
    }
}
