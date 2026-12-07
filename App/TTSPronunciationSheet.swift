import Foundation
import ReaderCore
import SwiftUI
import TextEngine

@MainActor
struct TTSPronunciationSheet: View {
    @Binding var speech: ViewerSettings.Speech
    @Environment(\.dismiss) private var dismiss
    @State private var previewInput = String(localized: "검성(劍聖)이 말했다.")
    @State private var ruleDraft: ViewerSettings.TTSPronunciationRule?

    var body: some View {
        let preview = spokenPreview
        NavigationStack {
            Form {
                Section {
                    Toggle("소괄호 생략 ( ) （ ）", isOn: $speech.skipParentheses)
                    Toggle("대·중괄호 생략 [ ] { }", isOn: $speech.skipSquareBrackets)
                    Toggle("특수 괄호 생략 【 】 《 》 〈 〉", isOn: $speech.skipCJKBrackets)
                } header: {
                    Text("괄호 속 내용")
                } footer: {
                    Text("예: 검성(劍聖) → 검성")
                }

                Section("미리 보기") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("원문")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("원문", text: $previewInput, axis: .vertical)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("실제 읽히는 문장")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if preview.isEmpty {
                            Text("읽을 내용 없음").foregroundStyle(.secondary)
                        } else {
                            Text(verbatim: preview)
                                .textSelection(.enabled)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }

                Section {
                    ForEach($speech.pronunciationRules) { $rule in
                        HStack {
                            Toggle(isOn: $rule.isEnabled) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: rule.source)
                                    if rule.spoken.isEmpty {
                                        Text("읽지 않음").foregroundStyle(.secondary)
                                    } else {
                                        Text(verbatim: rule.spoken).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Button { ruleDraft = rule } label: {
                                Image(systemName: "pencil")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("발음 규칙 편집")
                            .accessibilityValue(Text(verbatim: rule.source))
                        }
                    }
                    .onDelete { speech.pronunciationRules.remove(atOffsets: $0) }

                    Button { ruleDraft = .init() } label: {
                        Label("발음 규칙 추가", systemImage: "plus")
                            .frame(minHeight: 44)
                    }
                    .disabled(speech.pronunciationRules.count >= ViewerSettings.Speech.maxPronunciationRules)
                } header: {
                    Text("발음 규칙")
                } footer: {
                    Text("발음 규칙은 최대 \(ViewerSettings.Speech.maxPronunciationRules)개까지 추가할 수 있어요.")
                }
            }
            .navigationTitle("발음 설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
            }
            .sheet(item: $ruleDraft) { draft in
                let isEditing = speech.pronunciationRules.contains { $0.id == draft.id }
                TTSPronunciationRuleEditor(rule: draft, isEditing: isEditing, onSave: save) {
                    speech.pronunciationRules.removeAll { $0.id == draft.id }
                }
            }
        }
    }

    private var spokenPreview: String {
        let options = TTSSpeechPreprocessor.Options(
            skipParentheses: speech.skipParentheses,
            skipSquareBrackets: speech.skipSquareBrackets,
            skipCJKBrackets: speech.skipCJKBrackets,
            pronunciationRules: speech.pronunciationRules.map {
                .init(source: $0.source, spoken: $0.spoken, caseSensitive: $0.caseSensitive, isEnabled: $0.isEnabled)
            }
        )
        return TTSSpeechPreprocessor.process(previewInput, options: options).spokenText
    }

    private func save(_ rule: ViewerSettings.TTSPronunciationRule) {
        if let index = speech.pronunciationRules.firstIndex(where: { $0.id == rule.id }) {
            speech.pronunciationRules[index] = rule
        } else {
            speech.pronunciationRules.append(rule)
        }
    }
}

@MainActor
private struct TTSPronunciationRuleEditor: View {
    @State var rule: ViewerSettings.TTSPronunciationRule
    let isEditing: Bool
    let onSave: (ViewerSettings.TTSPronunciationRule) -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("원문").font(.subheadline).accessibilityHidden(true)
                        TextField("원문", text: $rule.source)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("읽을 발음").font(.subheadline).accessibilityHidden(true)
                        TextField("읽을 발음", text: $rule.spoken)
                    }
                    Toggle("대소문자 구분", isOn: $rule.caseSensitive)
                } footer: {
                    if isTooLong {
                        Text("원문 또는 발음을 짧게 입력하세요.")
                    } else {
                        Text("발음을 비워 두면 원문을 읽지 않아요.")
                    }
                }

                if isEditing {
                    Section {
                        Button("삭제", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isEditing ? Text("발음 규칙 편집") : Text("발음 규칙 추가"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        onSave(rule)
                        dismiss()
                    }
                    .disabled(isTooLong || rule.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var isTooLong: Bool {
        rule.source.utf16.count > TTSSpeechPreprocessor.maxSourceLength
            || rule.spoken.utf16.count > TTSSpeechPreprocessor.maxSpokenLength
    }
}
