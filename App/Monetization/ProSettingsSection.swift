import DesignSystem
import MonetizationKit
import SwiftUI

/// One Settings row for membership status and the full paywall.
@MainActor
struct ProSettingsSection: View {
    @Environment(ProAccessStore.self) private var injected: ProAccessStore?
    @State private var showsPaywall = false

    init() {}

    var body: some View {
        if let store = injected ?? ProAccessStore.current {
            if store.isFreePreviewEnabled {
                Section {
                    ProFreePreviewToggle(store: store)
                } header: {
                    Text(verbatim: "Text View Pro")
                }
            } else {
                content(store)
            }
        }
    }

    @ViewBuilder
    private func content(_ store: ProAccessStore) -> some View {
        Section {
            Button {
                showsPaywall = true
            } label: {
                statusRow(store)
            }
            .accessibilityHint("평생 소장과 연간 패스, Pro 기능을 살펴봐요.")
            .sheet(isPresented: $showsPaywall) {
                NavigationStack { ProPaywallView() }
            }
            .alert(
                Text(verbatim: "Text View Pro"),
                // A purchase or restore can finish after the app lock closed; its notice waits.
                isPresented: Binding(
                    get: { store.presentableNotice != nil && !showsPaywall },
                    set: { if !$0 { store.notice = nil } }
                ),
                presenting: store.presentableNotice
            ) { _ in
                Button("확인", role: .cancel) {}
            } message: { notice in
                Text(notice.message)
            }
            if store.isStoreUnconfirmed {
                ProVerifyStoreInstallButton(store: store)
            }
        }
    }

    private func statusRow(_ store: ProAccessStore) -> some View {
        let status = store.status
        return HStack(spacing: ReadingSpacing.item) {
            Image(systemName: store.isProActive ? "checkmark.seal.fill" : "seal")
                .foregroundStyle(store.isProActive ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Text View Pro")
                    .foregroundStyle(.primary)
                Text(ProStatusText.title(status))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !store.state.isResolved {
                ProgressView()
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct ProFreePreviewToggle: View {
    let store: ProAccessStore

    var body: some View {
        Toggle(isOn: Binding(
            get: { store.isFreePreviewEnabled },
            set: { store.setFreePreviewEnabled($0) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("무료 모드 미리보기")
                Text("무료 버전처럼 Pro 기능을 잠가 업그레이드 안내 화면을 확인해요.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
