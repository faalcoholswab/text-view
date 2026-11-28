import MonetizationKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AISettingsView: View {
    var body: some View {
        Form {
            AITranslationSettingsSection()
            Section {
                NavigationLink {
                    AIModelSettingsView()
                } label: {
                    Label("Core ML 모델 관리 (고급)", systemImage: "cpu")
                }
            }
        }
        .navigationTitle("AI 번역 및 모델")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct AIComicSettingsSection: View {
    @Bindable private var preferences = AIPreferencesStore.shared
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    /// Turning these on is Pro; either can always be turned off.
    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Section {
            Toggle(isOn: pro.toggle($preferences.value.panelZoomEnabled, .comicPanelZoom)) {
                ProLockedLabel("한 컷씩 확대", locked: !preferences.value.panelZoomEnabled && pro.isLocked(.comicPanelZoom))
            }
            .proUpgradeSheet($upgrade)
            Toggle(isOn: pro.toggle($preferences.value.superResolutionEnabled, .onDeviceAI)) {
                ProLockedLabel("AI 선명화", locked: !preferences.value.superResolutionEnabled && pro.isLocked(.onDeviceAI))
            }
            if preferences.value.superResolutionEnabled {
                Text(ComicSuperResolutionService.shared.status.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("만화 AI")
        } footer: {
            Text("한 컷씩 확대를 켜면 쪽 전체를 넘기지 않고 읽기 순서대로 다음 컷을 보여 줘요. 선명화는 화면보다 작은 저해상도 쪽에만 쓰고, 기기가 뜨겁거나 저전력 모드일 때는 쉬어요.")
        }
    }
}

@MainActor
private struct AITranslationSettingsSection: View {
    @Bindable private var preferences = AIPreferencesStore.shared

    var body: some View {
        Section {
            Picker("번역할 언어", selection: $preferences.value.translationTargetLanguage) {
                ForEach(AITranslationLanguage.all) { Text($0.name).tag($0.code) }
            }
            Picker("보기 방식", selection: $preferences.value.translationLayout) {
                ForEach(AITranslationLayout.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent("번역 엔진", value: BookTranslationEngine.preferred.title)
        } header: {
            Text("책 번역")
        } footer: {
            Text(BookTranslationEngine.preferred.detail)
        }
    }
}

@MainActor
struct AIModelSettingsView: View {
    private var store: OnDemandMLModelStore { .shared }
    /// Separate from the kind: SwiftUI clears the presentation before the completion runs.
    @State private var showsImporter = false
    @State private var importKind: OnDemandMLModelKind?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    /// Imported models stay listed and deletable; importing a new one is Pro.
    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    var body: some View {
        Form {
            installedModels
            ForEach(OnDemandMLModelKind.allCases) { kind in
                Section {
                    importButton(kind)
                } footer: {
                    Text(kind.importHint)
                }
            }
        }
        .navigationTitle("Core ML 모델 관리 (고급)")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showsImporter, allowedContentTypes: OnDemandMLModelStore.importTypes, allowsMultipleSelection: false
        ) { result in
            let kind = importKind
            importKind = nil
            guard let kind, case let .success(urls) = result, let url = urls.first else { return }
            Task { await store.importModel(from: url, kind: kind) }
        } onCancellation: {
            importKind = nil
        }
        .proUpgradeSheet($upgrade)
    }

    private var installedModels: some View {
        Section {
            if store.models.isEmpty {
                Text("가져온 모델이 없어요.")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.models) { model in
                AIModelRow(model: model)
            }
            .onDelete { offsets in
                for model in offsets.map({ store.models[$0] }) { store.delete(model) }
            }
            if let error = store.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Core ML 모델")
        } footer: {
            Text("파일 앱에서 .mlmodel, .mlpackage, .mlmodelc를 가져와요. 기기에서 변환해 이 앱 안에만 두고 iCloud 백업에는 넣지 않아요. 왼쪽으로 밀어 지울 수 있어요.")
        }
    }

    private func importButton(_ kind: OnDemandMLModelKind) -> some View {
        Button {
            pro.run(.onDeviceAI) {
                importKind = kind
                showsImporter = true
            }
        } label: {
            HStack {
                Label("\(kind.title) 모델 가져오기", systemImage: "square.and.arrow.down")
                if pro.isLocked(.onDeviceAI) { ProBadge() }
                if store.importingKind == kind {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(store.importingKind != nil)
    }
}

private struct AIModelRow: View {
    let model: OnDemandMLModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(model.displayName)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = [model.kind.title, ByteCountFormatter.string(fromByteCount: model.byteCount, countStyle: .file)]
        if let scale = model.scale, let width = model.tileWidth, let height = model.tileHeight {
            parts.append(String(localized: "\(scale)× · 타일 \(width)×\(height)"))
        }
        return parts.joined(separator: " · ")
    }
}
