import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import RemoteKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct SettingsView: View {
    let library: LibrarySession
    let settings: ViewerSettingsStore
    let remoteServers: RemoteServerStore
    let readingStats: ReadingStatsStore
    let canReplayOnboarding: Bool
    let replayOnboarding: () -> Void
    let openRemoteLibrary: () -> Void
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @Environment(CloudSyncCoordinator.self) private var cloudSync: CloudSyncCoordinator?
    @Environment(ProAccessStore.self) private var injectedProAccess: ProAccessStore?
    @State private var storage = SettingsCacheState()
    @AppStorage(ReaderLaunchRestore.enabledKey) private var restoresLastBook = ReaderLaunchRestore.enabledByDefault

    private var proAccess: ProAccessStore? { injectedProAccess ?? ProAccessStore.current }

    var body: some View {
        List {
            if proAccess?.showsProUI == true {
                ProSettingsSection()
            }
            readingDefaults
            controls
            libraryData
            recordsHelpAndInfo
        }
        .task { await remoteServers.loadIfNeeded() }
        .task { await storage.refresh() }
    }

    private var readingDefaults: some View {
        let value = settings.value
        return Section("화면 · 읽기 기본값") {
            AppAppearancePicker()
            NavigationLink {
                SettingsFormPage(title: "테마") {
                    ReaderSettingsPreviewSection(store: settings)
                    ReaderThemeSection(store: settings, showsSavedPresets: true, showsPresetManagement: true)
                }
            } label: {
                SettingsRowLabel("테마", systemImage: "paintpalette", value: themeSummary(value))
            }
            NavigationLink {
                SettingsFormPage(title: "텍스트 · 전자책") {
                    ReaderSettingsPreviewSection(store: settings)
                    ReaderTypographyFields(store: settings, part: .font)
                    ReaderTypographyFields(store: settings, part: .textLines)
                    ReaderTypographyFields(store: settings, part: .paragraphs)
                    ReaderTypographyFields(store: settings, part: .margins)
                    TextWritingDirectionSection(store: settings)
                    EPUBRenderModeSection(store: settings)
                    ReaderTextCleanupSection(store: settings)
                    ReaderTypographyFields(store: settings, part: .advanced)
                    ReaderTypographyFields(store: settings, part: .reset)
                }
            } label: {
                SettingsRowLabel("텍스트 · 전자책", systemImage: "textformat.size", value: typographySummary(value.text))
            }
            NavigationLink {
                SettingsFormPage(title: "만화") {
                    ComicLayoutSection(store: settings)
                    AIComicSettingsSection()
                }
            } label: {
                SettingsRowLabel(
                    "만화", systemImage: "book.pages",
                    value: "\(value.comic.readingDirection.localizedName) · \(value.comic.fitMode.localizedName)"
                )
            }
            NavigationLink {
                SettingsFormPage(title: "PDF") {
                    PDFLayoutSection(store: settings)
                }
            } label: {
                SettingsRowLabel(
                    "PDF", systemImage: "doc.richtext",
                    value: "\(value.pdf.displayMode.localizedName) · \(value.pdf.fitMode.localizedName)"
                )
            }
        }
    }

    private var controls: some View {
        let reader = settings.value.reader
        let mode = settings.value.readingMode == .paged ? String(localized: "페이지 넘김") : String(localized: "세로 스크롤")
        let aids = [
            reader.keepScreenAwake ? String(localized: "화면 꺼짐 방지") : nil,
            reader.readingGuideEnabled ? String(localized: "읽기 가이드") : nil,
            reader.showStatusFooter && reader.hasStatusFooterContent ? String(localized: "하단 상태 표시") : nil,
        ].compactMap { $0 }
        return Section("조작 · 읽기 도구") {
            NavigationLink {
                SettingsFormPage(title: "넘김과 탭 영역") {
                    ReaderPageTurnSection(store: settings)
                    ReaderTapZoneSection(store: settings)
                }
            } label: {
                SettingsRowLabel(
                    "넘김과 탭 영역", systemImage: "hand.tap",
                    value: "\(mode) · \(reader.pageTransition.localizedName) · \(reader.tapZoneLayout.localizedName)"
                )
            }
            NavigationLink {
                SettingsFormPage(title: "읽기 보조와 표시") {
                    ReaderReadingAidSection(store: settings)
                    ReaderStatusFooterSection(store: settings)
                    ReaderMenuSection(store: settings)
                }
            } label: {
                SettingsRowLabel(
                    "읽기 보조와 표시", systemImage: "eye",
                    value: aids.isEmpty ? String(localized: "모두 꺼짐") : aids.joined(separator: " · ")
                )
            }
            Toggle(isOn: $restoresLastBook) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("다시 열면 읽던 책 열기")
                        Text("앱을 완전히 닫았다가 열면 마지막에 보던 책을 바로 열어요. 비밀 서재의 책이나 앱 잠금을 켠 때는 열지 않아요.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "book.closed")
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            speech
            NavigationLink {
                HardwareInputSettingsView(store: settings)
            } label: {
                SettingsRowLabel(
                    "하드웨어 입력과 리모컨", systemImage: "gamecontroller",
                    value: HardwareInputSettingsView.summary(settings.value.hardwareInput)
                )
            }
            NavigationLink {
                AISettingsView()
            } label: {
                SettingsRowLabel("AI 번역 및 모델", systemImage: "sparkles", value: BookTranslationEngine.preferred.title)
            }
        }
    }

    private var speech: some View {
        let reader = settings.value.reader
        let parts = [
            reader.speechDimScreen ? String(localized: "화면 어둡게") : nil,
            reader.speechKeepsScreenAwake ? String(localized: "화면 켜짐 유지") : nil,
            reader.speechPauseOnHeadphoneDisconnect ? String(localized: "이어폰 끊기면 멈춤") : nil,
            reader.speechSkipSymbols ? String(localized: "기호 건너뛰기") : nil,
        ].compactMap { $0 }
        return NavigationLink {
            SettingsFormPage(title: "낭독 (TTS)") {
                ReaderSpeechVoiceSection()
                ReaderSpeechSection(store: settings)
                ReaderSpeechPlaybackSection(store: settings)
            }
        } label: {
            SettingsRowLabel(
                "낭독 (TTS)", systemImage: "speaker.wave.2",
                value: parts.isEmpty ? String(localized: "기본 낭독") : parts.joined(separator: " · ")
            )
        }
    }

    private var libraryData: some View {
        let nasCount = remoteServers.webDAVServers.count
        return Section("데이터 · 동기화 · 보안") {
            if cloudSync?.availability.isPermanentlyUnavailableForBuild != true {
                NavigationLink {
                    CloudSyncSettingsView(coordinator: cloudSync)
                } label: {
                    SettingsRowLabel(
                        "iCloud 동기화", systemImage: "icloud",
                        value: CloudSyncSettingsView.summary(cloudSync)
                    )
                }
            }
            NavigationLink {
                LibraryBackupSettingsView(
                    library: library, settings: settings, remoteServers: remoteServers, readingStats: readingStats,
                    openRemoteLibrary: openRemoteLibrary
                )
            } label: {
                SettingsRowLabel(
                    "백업과 복원", systemImage: "arrow.triangle.2.circlepath",
                    value: library.backupPublicationRecoveryPending
                        ? String(localized: "복원 정리 대기 중")
                        : (nasCount == 0 ? String(localized: "파일") : String(localized: "파일 · NAS(WebDAV) \(nasCount)대"))
                )
            }
            NavigationLink {
                SettingsStorageView(library: library, storage: storage)
            } label: {
                SettingsRowLabel(
                    "저장공간 및 캐시", systemImage: "internaldrive",
                    value: library.status.failure != nil ? library.status.label : storage.cacheSummary
                )
            }
            NavigationLink {
                SecuritySettingsView()
            } label: {
                SettingsRowLabel(
                    "보안 및 개인정보", systemImage: "lock.shield",
                    value: privacyLock?.isEnabled == true ? String(localized: "앱 잠금 켬") : String(localized: "앱 잠금 끔")
                )
            }
        }
    }

    private var recordsHelpAndInfo: some View {
        Section {
            NavigationLink {
                ReadingStatsDetailView(store: readingStats)
            } label: {
                SettingsRowLabel("읽기 기록과 목표", systemImage: "chart.bar", value: String(localized: "읽은 시간과 완독 기록"))
            }
            NavigationLink {
                helpPage
            } label: {
                Label("시작 안내 및 도움말", systemImage: "questionmark.circle")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            NavigationLink {
                legalPage
            } label: {
                Label("법적 고지", systemImage: "doc.plaintext")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
        } header: {
            Text("기록 · 도움말 · 정보")
        } footer: {
            Text(AppVersionInfo.footer)
        }
    }

    private var helpPage: some View {
        SettingsFormPage(title: "시작 안내 및 도움말") {
            Button(action: replayOnboarding) {
                Label("처음 안내 다시 보기", systemImage: "sparkle.magnifyingglass")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .disabled(!canReplayOnboarding)
            SampleBooksInstallButton(library: library)
            NavigationLink {
                SupportedFormatsView(proAccess: proAccess)
            } label: {
                SettingsRowLabel(
                    "읽을 수 있는 형식", systemImage: "doc.text",
                    value: SupportedFormatsView.summary(showsProUI: proAccess?.showsProUI == true)
                )
            }
        }
    }

    private var legalPage: some View {
        SettingsFormPage(title: "법적 고지") {
            NavigationLink {
                PrivacyPolicyView()
            } label: {
                Label("개인정보 처리방침", systemImage: "hand.raised")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            Link(destination: ProPaywallView.termsOfUse) {
                Label("이용 약관 (EULA)", systemImage: "arrow.up.right.square")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .accessibilityHint("Apple 표준 최종 사용자 사용권 계약을 Safari에서 열어요.")
            NavigationLink {
                OpenSourceLicensesView()
            } label: {
                Label("오픈소스 라이선스", systemImage: "doc.plaintext")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
        }
    }

    private func themeSummary(_ value: ViewerSettings) -> String {
        let slot: ReaderThemeSlot = value.showsDarkChoice(systemIsDark: SystemAppearance.shared.isDark) ? .dark : .light
        return value.userPresets.first { $0.applies(to: slot, in: value) && $0.matches(value) }?.name
            ?? value[keyPath: slot.theme].localizedName
    }

    private func typographySummary(_ text: ViewerSettings.Text) -> String {
        let size = text.fontSize.formatted(.number.precision(.fractionLength(0...1)))
        let lineHeight = text.lineHeightMultiple.formatted(.number.precision(.fractionLength(1)))
        let margin = text.horizontalMargin.formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "\(size)pt · 줄 \(lineHeight)배 · 여백 \(margin)pt · \(text.alignment.localizedName)")
    }
}

@MainActor
private struct SettingsFormPage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form { content() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct SettingsRowLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let value: String

    init(_ title: LocalizedStringKey, systemImage: String, value: String) {
        self.title = title
        self.systemImage = systemImage
        self.value = value
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(verbatim: value)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        } icon: {
            Image(systemName: systemImage)
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
    }
}

@MainActor
private struct SupportedFormatsView: View {
    let proAccess: ProAccessStore?

    static func summary(showsProUI: Bool) -> String {
        let formats = BookFormat.allCases
        guard showsProUI else {
            let count = formats.flatMap { extensions(for: $0, tier: nil) }.count
            return String(localized: "새로 가져오기: \(count)개 형식")
        }
        let free = formats.flatMap { extensions(for: $0, tier: .free) }.count
        let pro = formats.flatMap { extensions(for: $0, tier: .pro) }.count
        return String(localized: "새로 가져오기: 무료 \(free)개 · Pro \(pro)개")
    }

    var body: some View {
        Form {
            if proAccess?.showsProUI == true {
                Section("무료로 가져오기") { formatRows(.free) }
                Section {
                    formatRows(.pro)
                } header: {
                    Text("Pro로 가져오기")
                } footer: {
                    Text("이미 서재에 있는 책은 새로 가져올 때 Pro가 필요한 형식이어도 계속 읽을 수 있어요.")
                }
            } else {
                Section { formatRows(nil) }
            }
            Section {
                Text("DRM으로 보호된 EPUB·MOBI, 암호가 걸린 파일, 솔리드 방식으로 묶은 옛 RAR(RAR4) 만화는 읽을 수 없어요.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("읽을 수 있는 형식")
        .navigationBarTitleDisplayMode(.inline)
    }
    private func formatRows(_ tier: ProTier?) -> some View {
        ForEach(BookFormat.allCases, id: \.self) { format in
            let extensions = Self.extensions(for: format, tier: tier)
            if !extensions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(format.localizedDisplayName)
                    Text(verbatim: extensions.map { ".\($0)" }.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private static func extensions(for format: BookFormat, tier: ProTier?) -> [String] {
        format.fileExtensions.filter { ext in
            guard BookFormat.importableExtensions.contains(ext) else { return false }
            guard let tier else { return true }
            return (ProPolicy.tier(forImportExtension: ext) ?? .free) == tier
        }
    }
}

@MainActor
struct LibraryBackupSettingsView: View {
    private enum Kind: String, Hashable { case metadata, archive }

    private enum RestoreSource: Sendable {
        case metadata(LibraryBackupSnapshot)
        case archive(FullBackupPreview)

        var snapshot: LibraryBackupSnapshot {
            switch self {
            case let .metadata(snapshot): return snapshot
            case let .archive(preview): return preview.snapshot
            }
        }

        var containsVaultBooks: Bool { snapshot.books.contains(where: \.isSecretVault) }
    }

    private struct ArchiveExport: Identifiable {
        let workspace: BackupWorkspace
        let url: URL
        let skipped: Int
        let includesVault: Bool
        var id: URL { url }
    }

    private struct EstimateKey: Equatable {
        let version: Int
        let includeVault: Bool
        let canWrite: Bool
        let retry: Int
    }

    private enum EstimateState {
        case idle, loading, loaded(UInt64), failed
    }

    let library: LibrarySession
    let settings: ViewerSettingsStore
    let remoteServers: RemoteServerStore
    let readingStats: ReadingStatsStore
    let openRemoteLibrary: () -> Void
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @State private var kind: Kind = .metadata
    @State private var includeVault = false
    @State private var showVaultUnlock = false
    @State private var showLockSettings = false
    @State private var estimate: (key: EstimateKey, state: EstimateState)?
    @State private var estimateRetry = 0
    @State private var showExport = false
    @State private var jsonExportIncludesVault = false
    @State private var archiveExport: ArchiveExport?
    @State private var restorePicker = DocumentPickerPresentation()
    @State private var backupDocument: LibraryBackupDocument?
    @State private var work: Task<Void, Never>?
    @State private var workLabel = ""
    @State private var progress: BackupProgress?
    @State private var progressPhase: UUID?
    @State private var progressCoalescer: BackupProgressCoalescer?
    @State private var cancelling = false
    @State private var activeExportIncludesVault = false
    @State private var activeRestoreUsesVaultAuthorization = false
    @State private var backupNoticeTitle = String(localized: "서재 백업")
    @State private var backupNotice: String?
    @State private var backupNoticeUsesVaultAuthorization = false
    @State private var pendingBackup: RestoreSource?
    @State private var pendingArchiveAlternateUnchecked = false
    @State private var chooseRestoreScope = false
    @State private var selectedNASServerID: UUID?
    @State private var confirmNASUpload = false
    @State private var confirmFilesArchive = false

    private var effectiveIncludeVault: Bool {
        includeVault && library.isVaultUnlocked
    }

    private var estimateKey: EstimateKey {
        EstimateKey(version: library.catalogVersion, includeVault: effectiveIncludeVault,
                    canWrite: library.canWrite, retry: estimateRetry)
    }

    private var estimateState: EstimateState {
        guard let estimate, estimate.key == estimateKey else { return .idle }
        return estimate.state
    }

    private var unavailable: Bool {
        work != nil || restorePicker.isActive || archiveExport != nil
            || !library.canWrite || library.backupPublicationRecoveryPending
    }

    private var selectedNASServer: RemoteServer? {
        let servers = remoteServers.webDAVServers
        if let selectedNASServerID, let match = servers.first(where: { $0.id == selectedNASServerID }) {
            return match
        }
        return servers.first
    }

    var body: some View {
        let key = estimateKey
        Form {
            if library.backupPublicationRecoveryPending { recoveryBanner }
            if library.backupPreferencesPending { preferencesBanner }
            formatChooser
            if work != nil { activity }
            backup
            nasBackup
        }
        .navigationTitle("백업과 복원")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await remoteServers.loadIfNeeded()
        }
        .task(id: key) {
            await loadEstimate(for: key)
        }
        .onChange(of: library.isVaultUnlocked) { _, unlocked in
            guard !unlocked else { return }
            includeVault = false
            confirmFilesArchive = false
            confirmNASUpload = false
            if activeExportIncludesVault || activeRestoreUsesVaultAuthorization {
                cancelling = true
                work?.cancel()
            }
            if backupNoticeUsesVaultAuthorization {
                backupNotice = nil
                backupNoticeUsesVaultAuthorization = false
            }
            if jsonExportIncludesVault {
                showExport = false
                backupDocument = nil
                jsonExportIncludesVault = false
            }
            if archiveExport?.includesVault == true {
                archiveExport = nil
            }
        }
        .sheet(isPresented: $showVaultUnlock) {
            VaultUnlockView(onAuthenticated: {
                guard let privacyLock else { return }
                library.unlockVault(using: privacyLock)
                if library.isVaultUnlocked { includeVault = true }
            }, openLockSettings: {
                showLockSettings = true
            })
        }
        .navigationDestination(isPresented: $showLockSettings) {
            PrivacyLockSettingsView()
        }
        .fileExporter(
            isPresented: $showExport, document: backupDocument,
            contentType: .json, defaultFilename: "TextView-백업"
        ) { result in
            backupDocument = nil
            jsonExportIncludesVault = false
            switch result {
            case .success:
                showNotice(String(localized: "백업을 저장했어요."))
            case let .failure(error):
                if !Self.isCancellation(error) {
                    showNotice(String(localized: "백업 파일을 저장하지 못했어요."))
                }
            }
        }
        .sheet(item: $archiveExport) { export in
            BackupFilesExporter(url: export.url) { saved in
                archiveExport = nil
                if saved { showNotice(savedMessage(String(localized: "전체 백업을 저장했어요."), skipped: export.skipped)) }
            }
            .interactiveDismissDisabled()
        }
        .documentPickerSheet(
            restorePicker, contentTypes: [.json, .textViewBackup], allowsMultipleSelection: false,
            onDeliver: { _, files in prepareRestore(from: files) }
        )
        .confirmationDialog("전체 백업을 만들까요?", isPresented: $confirmFilesArchive, titleVisibility: .visible) {
            Button("전체 백업 만들기") { makeBackup(kind: .archive, server: nil) }
            Button("취소", role: .cancel) {}
        } message: {
            Text(filesArchiveConfirmationText)
        }
        .confirmationDialog(
            "NAS에 백업할까요?", isPresented: $confirmNASUpload,
            titleVisibility: .visible
        ) {
            Button("덮어쓰고 백업") {
                if let server = selectedNASServer { makeBackup(kind: kind, server: server) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text(nasConfirmationText)
        }
        .confirmationDialog(
            "복원할 항목을 선택하세요", isPresented: $chooseRestoreScope,
            titleVisibility: .visible, presenting: pendingBackup
        ) { source in
            Button("서재만 복원") { applyRestore(source, includeSettings: false) }
            Button("서재와 읽기 설정 복원") { applyRestore(source, includeSettings: true) }
            Button("취소", role: .cancel) { pendingBackup = nil }
        } message: { source in
            Text(restoreConfirmationText(source))
        }
        .alert(backupNoticeTitle, isPresented: Binding(
            get: { backupNotice != nil },
            set: { if !$0 { backupNotice = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(backupNotice ?? "")
        }
    }

    private var formatChooser: some View {
        Section("백업 형식") {
            Picker("백업 형식", selection: $kind) {
                Text("기록만 (JSON)").tag(Kind.metadata)
                Text("전체 백업 (.tvbackup)").tag(Kind.archive)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .disabled(unavailable)
            if kind == .metadata {
                detail(String(localized: "읽기 기록, 책갈피, 밑줄·메모, 서재 분류와 설정을 저장해요. 책 파일은 포함되지 않아요."))
            } else {
                Text(estimateText)
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.text)
                if case .failed = estimateState {
                    Button {
                        estimateRetry += 1
                    } label: {
                        Text("다시 시도")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .disabled(!library.canWrite)
                }
                detail(String(localized: "기록과 책 파일을 함께 저장해요. 열 수 없는 파일은 건너뛰고 기록만 남겨요."))
            }
            Toggle(isOn: Binding(
                get: { effectiveIncludeVault },
                set: { want in
                    if !want {
                        includeVault = false
                    } else if library.isVaultUnlocked {
                        includeVault = true
                    } else {
                        showVaultUnlock = true
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    Text("비밀 서재 포함")
                    Text("기본 백업에는 비밀 서재의 책과 기록을 포함하지 않아요. 포함하려면 인증이 필요해요.")
                        .font(ReadingTypography.label)
                        .foregroundStyle(ReadingColor.muted)
                }
            }
            .disabled(unavailable)
        }
    }

    private var recoveryBanner: some View {
        Section {
            Label(
                library.backupPublicationRecoveryError
                    ?? String(localized: "이전 복원 작업의 임시 파일을 아직 정리하지 못했어요."),
                systemImage: "exclamationmark.triangle"
            )
            .font(ReadingTypography.label)
            .foregroundStyle(ReadingColor.text)
            .fixedSize(horizontal: false, vertical: true)
            Button("복원 정리 다시 시도") {
                Task { await library.retryBackupPublicationRecovery() }
            }
            .frame(minHeight: 44)
            .disabled(work != nil)
        }
    }

    private var preferencesBanner: some View {
        Section {
            Label(
                "복원한 설정이나 읽기 통계를 아직 저장하지 못했어요. 여유 공간을 확인한 뒤 다시 시도해 주세요.",
                systemImage: "exclamationmark.triangle"
            )
            .font(ReadingTypography.label)
            .foregroundStyle(ReadingColor.text)
            .fixedSize(horizontal: false, vertical: true)
            Button("설정·통계 다시 적용") {
                Task { await library.retryPendingBackupPreferences() }
            }
            .frame(minHeight: 44)
            .disabled(work != nil)
        }
    }

    private var activity: some View {
        Section {
            if let progress, let fraction = progress.fraction {
                ProgressView(value: fraction) { Text(workLabel) } currentValueLabel: {
                    Text("\(Self.bytes(progress.completed)) / \(Self.bytes(progress.total ?? 0))")
                        .monospacedDigit()
                }
            } else {
                ProgressView(workLabel)
            }
            Button(cancelling ? "취소하는 중…" : "작업 취소", role: .cancel) {
                cancelling = true
                work?.cancel()
            }
            .disabled(cancelling)
            .frame(minHeight: 44)
        }
    }

    private var backup: some View {
        Section {
            exportButton
                .disabled(unavailable)
            importButton
                .disabled(unavailable)
        } header: {
            Text("파일 앱")
        } footer: {
            Text("JSON과 전체 백업 파일 모두 복원할 수 있어요. JSON으로 복원하려면 책을 먼저 서재에 가져와 주세요.")
        }
    }

    private var nasBackup: some View {
        Section {
            if remoteServers.webDAVServers.isEmpty {
                Button(action: openRemoteLibrary) {
                    Label("원격 서재로 이동", systemImage: "externaldrive.connected.to.line.below")
                }
                .disabled(unavailable)
            } else {
                Picker(
                    "백업 서버",
                    selection: Binding(
                        get: { selectedNASServer?.id },
                        set: { selectedNASServerID = $0 }
                    )
                ) {
                    ForEach(remoteServers.webDAVServers) { server in
                        Text(server.name).tag(Optional(server.id))
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .disabled(unavailable)

                nasUploadButton.disabled(unavailable || selectedNASServer == nil)
                nasDownloadButton.disabled(unavailable || selectedNASServer == nil)
            }
        } header: {
            Text("NAS 백업 (WebDAV)")
        } footer: {
            if remoteServers.webDAVServers.isEmpty {
                Text("등록된 WebDAV 서버가 없어요. 원격 서재 탭에서 WebDAV 서버를 추가하면 NAS 백업을 사용할 수 있어요.")
            } else {
                Text("선택한 형식의 백업을 서버에 저장하거나 불러와요. 서버 비밀번호는 포함되지 않아요.")
            }
        }
    }

    private var nasUploadButton: some View {
        Button {
            confirmNASUpload = true
        } label: {
            Label("NAS에 백업", systemImage: "arrow.up.circle")
                .frame(minHeight: 44)
        }
    }

    private var nasDownloadButton: some View {
        Button(action: downloadNASBackup) {
            Label("NAS에서 복원", systemImage: "arrow.down.circle")
                .frame(minHeight: 44)
        }
    }

    private var exportButton: some View {
        Button {
            if kind == .archive { confirmFilesArchive = true }
            else { makeBackup(kind: .metadata, server: nil) }
        } label: {
            Label("백업 내보내기", systemImage: "square.and.arrow.up")
                .frame(minHeight: 44)
        }
    }

    private var importButton: some View {
        Button {
            restorePicker.present()
        } label: {
            Label("백업 복원", systemImage: "arrow.clockwise")
                .frame(minHeight: 44)
        }
        .disabled(restorePicker.isActive)
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(ReadingTypography.body)
            .foregroundStyle(ReadingColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func loadEstimate(for key: EstimateKey) async {
        guard key == estimateKey, !Task.isCancelled else { return }
        estimate = (key, .loading)
        do {
            let store = try await library.store()
            let bytes = try await store.fullBackupEstimatedBytes(includeVault: key.includeVault)
            guard key == estimateKey, !Task.isCancelled else { return }
            estimate = (key, .loaded(bytes))
        } catch {
            guard key == estimateKey, !Task.isCancelled else { return }
            estimate = (key, .failed)
        }
    }

    private var estimateText: String {
        switch estimateState {
        case .idle, .loading: return String(localized: "책 파일 용량을 확인하는 중이에요.")
        case .loaded(let bytes): return String(localized: "예상 용량: 약 \(Self.bytes(bytes)) (압축 전 책 파일 기준)")
        case .failed: return String(localized: "책 파일 용량을 확인하지 못했어요.")
        }
    }

    private var filesArchiveConfirmationText: String {
        if effectiveIncludeVault {
            return String(localized: "\(estimateText)\n비밀 서재의 책도 암호화 없이 포함돼요. 신뢰할 수 있는 위치에만 저장해 주세요.")
        }
        return String(localized: "\(estimateText)\n비밀 서재의 책과 기록은 백업에 포함되지 않아요.")
    }

    private var nasConfirmationText: String {
        let name = kind == .archive ? RemoteBackupService.archiveName : "text-view-backup.json"
        let replace = String(localized: "‘\(selectedNASServer?.name ?? "WebDAV")’의 \(name) 파일을 덮어써요.")
        var parts = [replace]
        if kind == .archive {
            parts.append(String(localized: "읽을 수 없는 책 파일이 있으면 완전한 백업을 덮어쓰지 않고 \(RemoteBackupService.incompleteArchiveName) 파일로 따로 저장해요."))
            parts.append(estimateText)
        }
        if effectiveIncludeVault {
            parts.append(String(localized: "비밀 서재의 책과 기록도 암호화 없이 포함돼요."))
        } else {
            parts.append(String(localized: "비밀 서재의 책과 기록은 백업에 포함되지 않아요."))
        }
        return parts.joined(separator: "\n")
    }

    private func restoreConfirmationText(_ source: RestoreSource) -> String {
        var parts = [String(localized: "이 기기의 최신 읽기 위치는 유지돼요.")]
        let includesVault = library.currentVaultAuthorization != nil
        let containsVault = source.containsVaultBooks
        switch source {
        case .metadata:
            parts.append(String(localized: "서재에서 일치하는 책에 기록을 복원해요."))
        case .archive:
            let count = source.snapshot.books.filter {
                $0.archiveFilePath != nil && (includesVault || !$0.isSecretVault)
            }.count
            parts.append(String(localized: "백업에 책 파일 \(count)개가 있어요. 기존 책 파일은 덮어쓰지 않아요."))
            let missing = source.snapshot.books.filter {
                $0.archiveFilePath == nil && (includesVault || !$0.isSecretVault)
            }.count
            if missing > 0 {
                parts.append(String(localized: "이 백업은 일부 책 파일이 빠진 백업이에요. 파일 없이 기록만 담긴 책이 \(missing)권 있어요."))
            }
            if pendingArchiveAlternateUnchecked {
                parts.append(String(localized: "NAS의 \(RemoteBackupService.incompleteArchiveName) 파일을 확인하지 못했어요. 더 최근 백업이 있을 수 있어요."))
            }
        }
        if containsVault {
            if includesVault {
                parts.append(String(localized: "비밀 서재가 열려 있어 비밀 서재 책과 기록도 함께 복원해요."))
            } else {
                parts.append(String(localized: "백업에 비밀 서재 책이 포함되어 있어요. 비밀 서재가 잠겨 있어 일반 서재 항목만 복원해요."))
            }
        }
        if source.snapshot.readingStats != nil,
           includesVault || (!containsVault && source.snapshot.readingStatsProvenance == .publicOnly) {
            parts.append(String(localized: "현재 읽기 통계는 백업 값으로 바뀌어요."))
        }
        parts.append(String(localized: "읽기 설정을 선택하면 테마 프리셋과 인코딩도 복원해요."))
        return parts.joined(separator: "\n")
    }

    private func makeBackup(kind: Kind, server: RemoteServer?) {
        let defaults = settings.defaultValue
        let bookSettings = settings.uncommittedLayers
        let includesVault = effectiveIncludeVault
        let vaultAuthorization = includesVault ? library.currentVaultAuthorization : nil
        activeExportIncludesVault = includesVault
        run(String(localized: "백업을 만드는 중…"), remote: server != nil) {
            if includesVault {
                guard let vaultAuthorization else { throw LibraryOrganizationError.vaultLocked }
                try vaultAuthorization.check()
            }
            let history = try await readingStats.backupSnapshot(
                includeVault: includesVault, excludingVaultBookIDs: library.vaultBookIDsForReadingStats
            )
            let statsProvenance: ReadingStatsBackupProvenance? = includesVault ? nil : .publicOnly
            let actor = try await library.store()
            if includesVault {
                guard let vaultAuthorization, library.isVaultUnlocked else { throw LibraryOrganizationError.vaultLocked }
                try vaultAuthorization.check()
            }
            switch kind {
            case .metadata:
                let snapshot = try await actor.backup(
                    settings: defaults, readingStats: history, includeVault: includesVault,
                    readingStatsProvenance: statsProvenance, authorization: vaultAuthorization,
                    uncommittedViewerSettings: bookSettings
                )
                if let server {
                    workLabel = String(localized: "NAS에 기록 백업을 올리는 중…")
                    try vaultAuthorization?.check()
                    if includesVault && !library.isVaultUnlocked { throw LibraryOrganizationError.vaultLocked }
                    try await RemoteBackupService.upload(snapshot, to: server, servers: remoteServers)
                    showNotice(String(localized: "‘\(server.name)’에 기록 백업을 저장했어요."))
                } else {
                    let document = try await ImportContentValidator.offWriter {
                        try LibraryBackupDocument(data: snapshot.encodedJSON())
                    }
                    try Task.checkCancellation()
                    try vaultAuthorization?.check()
                    if includesVault && !library.isVaultUnlocked { throw LibraryOrganizationError.vaultLocked }
                    backupDocument = document
                    jsonExportIncludesVault = includesVault
                    showExport = true
                }
            case .archive:
                let plan = try await actor.fullBackupPlan(
                    settings: defaults, readingStats: history, includeVault: includesVault,
                    readingStatsProvenance: statsProvenance, authorization: vaultAuthorization,
                    uncommittedViewerSettings: bookSettings
                )
                let archive = try await FullLibraryBackup.create(plan, progress: reportProgress())
                let skipped = archive.skipped
                try Task.checkCancellation()
                try vaultAuthorization?.check()
                if includesVault && !library.isVaultUnlocked { throw LibraryOrganizationError.vaultLocked }
                if let server {
                    workLabel = String(localized: "NAS에 전체 백업을 올리는 중…")
                    let name = try await RemoteBackupService.uploadArchive(
                        archive, to: server, servers: remoteServers,
                        progress: reportProgress()
                    )
                    if skipped > 0 {
                        showNotice(String(localized: "읽을 수 없거나 내용이 바뀐 책 파일 \(skipped)개를 건너뛰어, ‘\(server.name)’의 마지막 완전한 전체 백업은 그대로 두고 \(name) 파일로 따로 저장했어요. NAS에서 복원하면 완전한 백업을 먼저 불러와요."))
                    } else {
                        showNotice(String(localized: "‘\(server.name)’에 전체 백업을 저장했어요."))
                    }
                } else {
                    let workspace = archive.workspace
                    var url = workspace.archive
                    if skipped > 0 {
                        let renamed = workspace.directory.appendingPathComponent("TextView-백업-일부.tvbackup")
                        try FileManager.default.moveItem(at: workspace.archive, to: renamed)
                        url = renamed
                    }
                    archiveExport = ArchiveExport(
                        workspace: workspace, url: url, skipped: skipped, includesVault: includesVault
                    )
                }
            }
        }
    }

    private func prepareRestore(from files: [DeliveredFile]) {
        guard work == nil, library.canWrite, let file = files.first else {
            files.forEach(FileImportService.discardDelivery)
            return
        }
        files.dropFirst().forEach(FileImportService.discardDelivery)
        run(String(localized: "백업 파일을 확인하는 중…")) {
            let source: RestoreSource
            if (file.displayName as NSString).pathExtension.lowercased() == "tvbackup" {
                source = .archive(try await FullLibraryBackup.stageLocal(file))
            } else {
                source = .metadata(try await ImportContentValidator.offWriter {
                    defer { FileImportService.discardDelivery(file) }
                    return try LibraryBackupDocument.read(file.file)
                })
            }
            try Task.checkCancellation()
            pendingBackup = source
            pendingArchiveAlternateUnchecked = false
            chooseRestoreScope = true
        }
    }

    private func applyRestore(_ source: RestoreSource, includeSettings: Bool) {
        guard work == nil, library.canWrite else { return }
        let authorization = library.currentVaultAuthorization
        pendingBackup = nil
        activeRestoreUsesVaultAuthorization = authorization != nil
        run(String(localized: "서재를 복원하는 중…")) {
            try Task.checkCancellation()
            try authorization?.check()
            let snapshot = source.snapshot
            var result: BackupRestoreSummary
            switch source {
            case .metadata:
                workLabel = String(localized: "서재의 책 파일을 확인하는 중…")
                let sources = try await library.store().restoreContentCheckSources(snapshot, authorization: authorization)
                let localFiles = try await FullLibraryBackup.verifyLocalCopies(sources, authorization: authorization)
                workLabel = String(localized: "서재를 복원하는 중…")
                result = try await library.write(refresh: .both) {
                    try await $0.restore(
                        snapshot, includeSettings: includeSettings, localFiles: localFiles, authorization: authorization
                    )
                }
            case let .archive(preview):
                workLabel = String(localized: "책 파일을 풀고 확인하는 중…")
                let prepared = try await FullLibraryBackup.prepare(
                    preview, authorization: authorization, progress: reportProgress()
                )
                workLabel = String(localized: "복원한 책을 서재에 저장하는 중…")
                progressPhase = nil
                progressCoalescer?.stop()
                progressCoalescer = nil
                progress = nil
                let sources = try await library.store().restoreContentCheckSources(
                    prepared.snapshot, authorization: authorization
                )
                let localFiles = try await FullLibraryBackup.verifyLocalCopies(sources, authorization: authorization)
                result = try await library.write(refresh: .both) {
                    try await $0.commitFullBackup(
                        prepared, includeSettings: includeSettings, localFiles: localFiles, authorization: authorization
                    )
                }
            }
            if result.annotations > 0 { library.notifyAnnotationChange() }
            if result.installed > 0 { await library.refreshInventory() }
            try await library.applyPendingBackupPreferences()
            // A commit already admitted may finish after relock; don't show its vault counts.
            if let authorization, (try? authorization.check()) == nil { return }
            showNotice(
                Self.restoreSummary(result), title: String(localized: "복원 결과"),
                usesVaultAuthorization: authorization != nil
            )
        }
    }

    private func downloadNASBackup() {
        guard let server = selectedNASServer else { return }
        let selection = kind
        run(String(localized: "NAS에서 백업을 불러오는 중…"), remote: true) {
            let source: RestoreSource
            var alternateUnchecked = false
            switch selection {
            case .metadata:
                source = .metadata(try await RemoteBackupService.download(from: server, servers: remoteServers))
            case .archive:
                let downloaded = try await RemoteBackupService.downloadArchive(
                    from: server, servers: remoteServers, progress: reportProgress()
                )
                source = .archive(downloaded.preview)
                alternateUnchecked = downloaded.alternateUnchecked
            }
            try Task.checkCancellation()
            pendingBackup = source
            pendingArchiveAlternateUnchecked = alternateUnchecked
            chooseRestoreScope = true
        }
    }

    private func reportProgress() -> BackupProgressHandler {
        progressCoalescer?.stop()
        let phase = UUID()
        progressPhase = phase
        progress = nil
        let coalescer = BackupProgressCoalescer { value in
            guard progressPhase == phase else { return }
            progress = value
        }
        progressCoalescer = coalescer
        return { value in
            coalescer.emit(value)
        }
    }

    private func run(_ label: String, remote: Bool = false, operation: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        workLabel = label
        work = Task {
            defer {
                progressCoalescer?.stop()
                progressCoalescer = nil
                progressPhase = nil
                progress = nil
                cancelling = false
                activeExportIncludesVault = false
                activeRestoreUsesVaultAuthorization = false
                work = nil
            }
            do {
                try await operation()
            } catch LibraryBackupSnapshot.BackupError.unsupportedVersion(let version) {
                showNotice(String(localized: "이 앱에서 지원하지 않는 백업 버전이에요. (버전 \(version))"))
            } catch LibraryBackupSnapshot.BackupError.malformed {
                showNotice(String(localized: "올바른 Text View 백업 파일이 아니에요."))
            } catch LibraryOrganizationError.vaultLocked where activeRestoreUsesVaultAuthorization {
                showNotice(String(localized: "작업을 취소했어요."))
            } catch {
                if Self.isCancellation(error) {
                    showNotice(String(localized: "작업을 취소했어요."))
                } else if remote && error is RemoteLibraryError {
                    showNotice(RemoteErrorText.message(for: error), title: RemoteErrorText.title(for: error))
                } else {
                    showNotice((error as? LocalizedError)?.errorDescription ?? String(localized: "백업 작업을 완료하지 못했어요."))
                }
            }
        }
    }

    private func showNotice(
        _ message: String, title: String = String(localized: "서재 백업"), usesVaultAuthorization: Bool = false
    ) {
        backupNoticeTitle = title
        backupNoticeUsesVaultAuthorization = usesVaultAuthorization
        backupNotice = message
    }

    private func savedMessage(_ message: String, skipped: Int) -> String {
        guard skipped > 0 else { return message }
        return String(localized: "\(message)\n읽을 수 없거나 내용이 바뀐 책 파일 \(skipped)개는 건너뛰고 기록만 저장했어요.")
    }

    private static func restoreSummary(_ result: BackupRestoreSummary) -> String {
        var lines = [
            String(localized: "설치한 책 \(result.installed)권 · 기록을 복원한 책 \(result.matched)권"),
            String(localized: "읽던 위치 \(result.positions)개 · 책갈피 \(result.bookmarks)개 · 밑줄·메모 \(result.annotations)개"),
            String(localized: "폴더 \(result.folders)개 · 태그 \(result.tags)개 · 컬렉션 \(result.collections)개"),
            String(localized: "읽기 통계 \(result.readingStatsEntries)일분"),
            String(localized: "일치하는 책 없음 \(result.unmatched)권")
        ]
        if result.skippedFiles > 0 { lines.append(String(localized: "백업에 파일이 없는 책 \(result.skippedFiles)권")) }
        if result.unverifiedPositions > 0 {
            lines.append(String(localized: "내용이 같은 파일인지 확인할 수 없어 읽던 위치·책갈피·밑줄을 복원하지 않은 책 \(result.unverifiedPositions)권"))
        }
        if result.skippedCompletions > 0 {
            lines.append(String(localized: "일치하는 책을 찾지 못해 복원하지 않은 완독 기록 \(result.skippedCompletions)권 (이 기기의 완독 기록은 그대로 둬요)"))
        }
        if result.vaultConflicts > 0 {
            lines.append(String(localized: "비밀 서재와 식별자가 겹쳐 건너뛴 책 \(result.vaultConflicts)권"))
        }
        if result.skippedAnnotations + result.annotationConflicts > 0 {
            lines.append(String(localized: "건너뛴 밑줄·메모 \(result.skippedAnnotations + result.annotationConflicts)개"))
        }
        if result.unmatchedCollectionBooks > 0 {
            lines.append(String(localized: "컬렉션에서 연결하지 못한 책 \(result.unmatchedCollectionBooks)건"))
        }
        if result.textRecoveryPending > 0 {
            lines.append(String(localized: "변환을 마치지 못한 TXT \(result.textRecoveryPending)권은 건너뛰었어요. 문서를 열어 변환을 마친 뒤 다시 복원해 주세요."))
        }
        return lines.joined(separator: "\n")
    }

    private static func bytes(_ amount: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: amount), countStyle: .file)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let cocoa = error as NSError
        return (cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSUserCancelledError)
            || (cocoa.domain == NSURLErrorDomain && cocoa.code == NSURLErrorCancelled)
    }
}
