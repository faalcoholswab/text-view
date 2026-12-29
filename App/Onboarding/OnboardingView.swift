import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct OnboardingView: View {
    let library: LibrarySession
    let isImporting: Bool
    let pickFiles: (BookStorageMode) -> Void
    let finish: () -> Void
    @Environment(PrivacyLockManager.self) private var privacyLock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step: Step
    @State private var choosesImportMode = false
    @State private var wifi: WiFiTransferViewModel?

    enum Step: Int { case welcome = 1, firstBook, tips }

    init(
        library: LibrarySession, isImporting: Bool, initialStep: Step = .welcome,
        pickFiles: @escaping (BookStorageMode) -> Void, finish: @escaping () -> Void
    ) {
        self.library = library
        self.isImporting = isImporting
        self.pickFiles = pickFiles
        self.finish = finish
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
                        Text("\(step.rawValue) / 3단계")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                        ProgressView(value: Double(step.rawValue), total: 3)
                            .accessibilityHidden(true)
                    }
                    page
                        .id(step)
                        .transition(.opacity)
                }
                .frame(maxWidth: 480, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                primaryAction
                    .frame(maxWidth: 480)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
            .navigationTitle("처음 안내")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .welcome {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            move(to: step == .tips ? .firstBook : .welcome)
                        } label: {
                            Label("이전", systemImage: "chevron.backward")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("건너뛰기") { dismiss() }
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
            }
        }
        .sheet(item: $wifi) { model in
            WiFiTransferView(model: model)
        }
        .onChange(of: privacyLock.isLocked) { _, locked in
            if locked {
                choosesImportMode = false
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
            heading("내 책을 위한 조용한 서재", icon: "books.vertical")
            Text("30초면 시작할 수 있어요. 첫 책을 추가하고 나에게 맞는 읽기 방식을 찾아보세요.")
            Label("읽던 위치에서 이어 읽기", systemImage: "bookmark")
            Label("글자 크기와 테마 설정", systemImage: "textformat")
            Label("책 안에서 검색", systemImage: "magnifyingglass")
        }
    }

    private var firstBook: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("첫 책을 추가해 보세요", icon: "folder")
            Text("내 파일을 가져오거나 내장된 한국어·영어·일본어 샘플을 읽어 보세요.")
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    choosesImportMode = true
                } label: {
                    actionLabel(isImporting ? "파일을 가져오는 중…" : "파일 앱에서 가져오기", icon: "folder")
                }
                .disabled(!canImport || isImporting)
                .confirmationDialog("파일 가져오기", isPresented: $choosesImportMode, titleVisibility: .visible) {
                    Button("서재에 복사(기본)") { pickFiles(.copied) }
                    Button("원본 파일 연결(용량 절약)") { pickFiles(.linked) }
                    Button("취소", role: .cancel) {}
                } message: {
                    Text("연결한 파일을 옮기거나 삭제하면 다시 연결해야 할 수 있어요.")
                }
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
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("더 편하게 읽는 방법", icon: "textformat")
            Label("책을 읽다가 화면 가운데를 탭하면 읽기 메뉴를 열 수 있어요.", systemImage: "hand.tap")
            Label("읽기 설정에서 테마와 글꼴을 바꿔 보세요. 일본어 EPUB은 세로쓰기로, 텍스트와 EPUB은 읽어 주기로 즐길 수 있어요.", systemImage: "textformat.size")
            Label("‘약’이 붙은 쪽수는 글자 크기나 화면에 따라 달라져요.", systemImage: "book.pages")
        }
    }

    private func move(to next: Step) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { step = next }
    }

    private var canImport: Bool { library.canWrite && scenePhase == .active && !privacyLock.isLocked }

    private func heading(_ title: LocalizedStringKey, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: icon)
                .font(.largeTitle.weight(.medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .frame(width: 68, height: 68)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .font(.largeTitle.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch step {
        case .welcome: primary("시작하기") { move(to: .firstBook) }
        case .firstBook: primary("읽기 팁 보기") { move(to: .tips) }
        case .tips: primary("서재로 이동", action: finish)
        }
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
        }
        .font(.headline)
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 14))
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
