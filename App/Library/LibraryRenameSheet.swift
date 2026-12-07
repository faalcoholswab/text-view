import Foundation
import ReaderCore
import SwiftUI

extension LibraryView {
    @MainActor
    struct RenameBookSheet: View {
        let book: Book
        let library: LibrarySession

        @Environment(\.dismiss) private var dismiss
        @Environment(\.locale) private var locale
        @FocusState private var isFieldFocused: Bool
        @State private var draftTitle: String
        @State private var draftAuthor: String
        @State private var draftSeriesTitle: String
        @State private var draftSeriesIndex: String
        private let initialSeriesIndexText: String
        @State private var saveError: String?
        @State private var isSaving = false

        init(book: Book, library: LibrarySession) {
            self.book = book
            self.library = library
            _draftTitle = State(initialValue: book.title)
            _draftAuthor = State(initialValue: book.author ?? "")
            _draftSeriesTitle = State(initialValue: book.seriesTitle ?? "")
            let seriesIndexText = book.seriesIndex.map { $0.formatted(.number.grouping(.never)) } ?? ""
            initialSeriesIndexText = seriesIndexText
            _draftSeriesIndex = State(initialValue: seriesIndexText)
        }

        private func nonempty(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        private var seriesIndexText: String? { nonempty(draftSeriesIndex) }

        private var seriesIndex: Double? {
            guard let text = seriesIndexText else { return nil }
            let normalized = text
                .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
                .replacingOccurrences(of: ",", with: ".")
            guard let value = Double(normalized) ?? (try? Double(text, format: .number.grouping(.never).locale(locale))),
                  value.isFinite, value >= 0 else { return nil }
            return value
        }

        private var isIndexInvalid: Bool { seriesIndexText != nil && seriesIndex == nil }

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        LabeledContent("제목") {
                            TextField("", text: $draftTitle)
                                .accessibilityLabel("책 제목")
                                .focused($isFieldFocused)
                        }
                        LabeledContent("작가") {
                            TextField("", text: $draftAuthor)
                                .accessibilityLabel("작가")
                        }
                    } footer: {
                        if nonempty(draftTitle) == nil {
                            Text("제목은 비워 둘 수 없어요.")
                                .foregroundStyle(.red)
                        }
                    }
                    Section {
                        LabeledContent("시리즈 제목") {
                            TextField("", text: $draftSeriesTitle)
                                .accessibilityLabel("시리즈 제목")
                        }
                        LabeledContent("권 번호") {
                            TextField("", text: $draftSeriesIndex)
                                .keyboardType(.decimalPad)
                                .accessibilityLabel("권 번호")
                        }
                    } footer: {
                        if isIndexInvalid {
                            Text("권 번호는 0 이상의 숫자로 입력해 주세요.")
                                .foregroundStyle(.red)
                        }
                    }
                    if let saveError {
                        Text(saveError)
                            .foregroundStyle(.red)
                    }
                }
                .multilineTextAlignment(.trailing)
                .disabled(isSaving)
                .navigationTitle("정보 편집")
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
                                .disabled(nonempty(draftTitle) == nil || isIndexInvalid)
                        }
                    }
                }
            }
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(isSaving)
            .task {
                isFieldFocused = true
            }
        }

        private func submit() {
            guard !isSaving, let title = nonempty(draftTitle), !isIndexInvalid else { return }
            let author = nonempty(draftAuthor)
            let seriesTitle = nonempty(draftSeriesTitle)
            let seriesIndex = seriesIndexText == nonempty(initialSeriesIndexText) ? book.seriesIndex : self.seriesIndex
            if title == book.title, author == book.author, seriesTitle == book.seriesTitle, seriesIndex == book.seriesIndex {
                dismiss()
                return
            }
            isSaving = true
            saveError = nil
            Task {
                defer { isSaving = false }
                do {
                    try await library.updateBookMetadata(
                        id: book.id, title: title, author: author, seriesTitle: seriesTitle, seriesIndex: seriesIndex,
                        scope: book.isSecretVault ? .vaultUnlocked : .library
                    )
                    dismiss()
                } catch let error as LocalizedError {
                    saveError = error.errorDescription ?? String(localized: "책 정보를 저장하지 못했어요. 다시 시도해 주세요.")
                } catch {
                    saveError = String(localized: "책 정보를 저장하지 못했어요. 다시 시도해 주세요.")
                }
            }
        }
    }
}
