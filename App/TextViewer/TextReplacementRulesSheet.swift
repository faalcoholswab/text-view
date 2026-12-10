import Foundation
import ReaderCore
import SwiftUI
import TextEngine

@MainActor
struct TextReplacementRulesSheet: View {
    fileprivate typealias Rule = ViewerSettings.TextDisplayReplacementRule

    @Binding var rules: [ViewerSettings.TextDisplayReplacementRule]
    @Environment(\.dismiss) private var dismiss
    @State private var sample = ""
    @State private var preview = ""
    @State private var editingRule: Draft?

    private struct Draft: Identifiable {
        let rule: Rule
        let isNew: Bool
        var id: UUID { rule.id }
    }

    private struct PreviewInput: Hashable, Sendable {
        let text: String
        let rules: [TextDisplayTransform.ReplacementRule]
    }

    private var limit: Int { ViewerSettings.TextCleanup.maxReplacementRules }

    var body: some View {
        let input = PreviewInput(text: sample, rules: rules.map(\.displayTransformRule))
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("치환 전").font(.subheadline.weight(.semibold))
                        TextField("치환 전", text: $sample, prompt: Text("미리 볼 문장을 입력하세요."), axis: .vertical)
                            .lineLimit(3...6)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("치환 후").font(.subheadline.weight(.semibold))
                        if preview.isEmpty {
                            if sample.isEmpty {
                                Text("입력한 문장의 치환 결과가 여기에 표시됩니다.").foregroundStyle(.secondary)
                            } else {
                                Text("치환 결과가 비어 있습니다.").foregroundStyle(.secondary)
                            }
                        } else {
                            Text(verbatim: preview).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("미리보기")
                }

                Section {
                    ForEach($rules, id: \.id) { $rule in
                        HStack(spacing: 12) {
                            Button {
                                editingRule = Draft(rule: rule, isNew: false)
                            } label: {
                                ruleLabel(rule)
                            }
                            .buttonStyle(.borderless)
                            Toggle("규칙 사용", isOn: $rule.isEnabled)
                                .labelsHidden()
                                .accessibilityHint(Text(verbatim: rule.pattern))
                        }
                    }
                    .onDelete { rules.remove(atOffsets: $0) }
                    .onMove { rules.move(fromOffsets: $0, toOffset: $1) }

                    Button {
                        let rule = Rule(id: UUID(), pattern: "", replacement: "", isRegex: false,
                                        caseSensitive: true, isEnabled: true)
                        editingRule = Draft(rule: rule, isNew: true)
                    } label: {
                        Label("규칙 추가", systemImage: "plus")
                    }
                    .disabled(rules.count >= limit)
                } header: {
                    Text("치환 규칙")
                } footer: {
                    Text("규칙은 위에서부터 적용됩니다. 화면에만 반영되며 원본 .txt 파일은 변경되지 않습니다.")
                    if rules.count >= limit {
                        Text("치환 규칙을 최대 \(limit)개까지 추가할 수 있습니다.")
                    }
                }
            }
            .navigationTitle("치환 규칙")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    EditButton().disabled(rules.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
            }
            .sheet(item: $editingRule) { draft in
                TextReplacementRuleEditor(rule: draft.rule, isNew: draft.isNew) { rule in
                    if draft.isNew {
                        if rules.count < limit { rules.append(rule) }
                    } else if let index = rules.firstIndex(where: { $0.id == rule.id }) {
                        rules[index] = rule
                    }
                }
            }
            .task(id: input) {
                let work = Task.detached(priority: .userInitiated) {
                    TextDisplayTransform.apply(to: input.text, options: .init(replacementRules: input.rules)).text
                }
                let result = await withTaskCancellationHandler {
                    await work.value
                } onCancel: {
                    work.cancel()
                }
                if !Task.isCancelled { preview = result }
            }
        }
    }

    private func ruleLabel(_ rule: Rule) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: rule.pattern).lineLimit(1)
                Image(systemName: "arrow.right").accessibilityHidden(true)
                if rule.replacement.isEmpty {
                    Text("삭제")
                } else {
                    Text(verbatim: rule.replacement).lineLimit(1)
                }
            }
            .font(.subheadline.monospaced())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary, in: Capsule())

            if rule.isRegex || rule.caseSensitive {
                HStack(spacing: 8) {
                    if rule.isRegex { Text("정규식") }
                    if rule.caseSensitive { Text("대소문자") }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

@MainActor
private struct TextReplacementRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: TextReplacementRulesSheet.Rule
    let isNew: Bool
    let save: (TextReplacementRulesSheet.Rule) -> Void

    private var validationMessage: String? {
        switch TextDisplayTransform.validate(rule.displayTransformRule) {
        case .failure(.emptyPattern):
            return String(localized: "찾을 텍스트를 입력하세요.")
        case .failure(.patternTooLong(let max)):
            return String(localized: "찾을 텍스트는 \(max)자 이하여야 합니다.")
        case .failure(.patternUTF16TooLong(let max)):
            return String(localized: "찾을 텍스트가 너무 길어요 (UTF-16 \(max)단위 이하).")
        case .failure(.replacementTooLong(let max)):
            return String(localized: "바꿀 텍스트가 너무 길어요 (UTF-16 \(max)단위 이하).")
        case .failure(.invalidRegex):
            return String(localized: "정규식 문법을 확인하세요.")
        case .failure(.nestedQuantifierRisk):
            return String(localized: "반복이 겹치는 정규식은 사용할 수 없습니다.")
        case .success:
            let max = TextDisplayTransform.maxReplacementLength
            return rule.replacement.dropFirst(max).isEmpty
                ? nil : String(localized: "바꿀 텍스트는 \(max)자 이하여야 합니다.")
        }
    }

    var body: some View {
        let validation = validationMessage
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("찾을 텍스트").font(.subheadline.weight(.semibold))
                        TextField("찾을 텍스트", text: $rule.pattern, axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("바꿀 텍스트").font(.subheadline.weight(.semibold))
                        TextField("바꿀 텍스트", text: $rule.replacement,
                                  prompt: Text("비워 두면 일치하는 텍스트를 지웁니다."), axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                } footer: {
                    if let validation {
                        Label {
                            Text(verbatim: validation)
                        } icon: {
                            Image(systemName: "exclamationmark.circle")
                        }
                        .foregroundStyle(.red)
                    }
                }
                Section {
                    Toggle("정규식", isOn: $rule.isRegex)
                    Toggle("대소문자 구분", isOn: $rule.caseSensitive)
                    Toggle("규칙 사용", isOn: $rule.isEnabled)
                }
            }
            .navigationTitle(isNew ? Text("규칙 추가") : Text("규칙 편집"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        save(rule)
                        dismiss()
                    }
                    .disabled(validation != nil)
                }
            }
        }
    }
}

private extension ViewerSettings.TextDisplayReplacementRule {
    var displayTransformRule: TextDisplayTransform.ReplacementRule {
        .init(pattern: pattern, replacement: replacement, isRegex: isRegex,
              caseSensitive: caseSensitive, isEnabled: isEnabled)
    }
}
