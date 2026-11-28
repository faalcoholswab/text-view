import DesignSystem
import SwiftUI

@MainActor
struct OnboardingView: View {
    let library: LibrarySession
    let isImporting: Bool
    let pickFiles: () -> Void
    let finish: () -> Void
    @Environment(PrivacyLockManager.self) private var privacyLock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var step = Step.welcome
    @State private var wifi: WiFiTransferViewModel?

    private enum Step: Int { case welcome = 1, firstBook, tips }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("\(step.rawValue) / 3단계")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    page
                }
                .frame(maxWidth: 480, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("처음 안내")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("건너뛰기") { dismiss() }
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
            }
        }
        .sheet(item: $wifi) { model in
            WiFiTransferView(model: model, offersProUpsell: false)
        }
        .onChange(of: privacyLock.isLocked) { _, locked in
            if locked {
                wifi?.stop()
                wifi = nil
            }
        }
    }

    @ViewBuilder
    private var page: some View {
        switch step {
        case .welcome: welcome
        case .firstBook: firstBook
        case .tips: tips
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("내 책을 위한 조용한 서재", icon: "book")
            Text("광고 0% · 트래커 0%")
                .font(.headline)
            Text("30초면 시작할 수 있어요. 첫 책을 추가하고 나에게 맞는 읽기 방식을 찾아보세요.")
            primary("시작하기") { step = .firstBook }
        }
    }

    private var firstBook: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("첫 책을 추가해 보세요", icon: "books.vertical")
            Text("내 파일을 가져오거나 내장된 한국어·영어·일본어 샘플을 읽어 보세요.")
            VStack(alignment: .leading, spacing: 8) {
                Button(action: pickFiles) {
                    actionLabel(isImporting ? "파일을 가져오는 중…" : "파일 앱에서 가져오기", icon: "folder")
                }
                .disabled(!canImport || isImporting)
                Button {
                    guard canImport else { return }
                    wifi = WiFiTransferViewModel(library: library)
                } label: {
                    actionLabel("Wi-Fi로 전송하기", icon: "wifi")
                }
                .disabled(!canImport)
                SampleBooksInstallButton(library: library)
            }
            .buttonStyle(.bordered)
            if !library.canWrite {
                Text("서재를 열 수 있을 때 책을 추가할 수 있어요.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            primary("읽기 팁 보기") { step = .tips }
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("더 편하게 읽는 방법", icon: "textformat")
            Text("책을 읽다가 화면 가운데를 탭하면 읽기 메뉴를 열 수 있어요.")
            Text("읽기 설정에서 테마와 글꼴을 바꿔 보세요. 일본어 EPUB은 세로쓰기로, 텍스트와 EPUB은 낭독으로 즐길 수 있어요.")
            primary("서재로 이동", action: finish)
        }
    }

    private var canImport: Bool { library.canWrite && scenePhase == .active && !privacyLock.isLocked }

    private func heading(_ title: LocalizedStringKey, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
        }
        .buttonStyle(.borderedProminent)
    }

    private func actionLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
    }
}
