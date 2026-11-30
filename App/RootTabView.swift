import Combine
import DesignSystem
import Foundation
import MonetizationKit
import Observation
import ReaderCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
struct RootTabView: View {
    let library: LibrarySession
    let settings: ViewerSettingsStore
    let remoteServers: RemoteServerStore
    let incoming: IncomingDocuments
    let readingStats: ReadingStatsStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(PrivacyLockManager.self) private var privacyLock
    @State private var tab: Tab = .library
    @State private var importPicker = DocumentPickerPresentation()
    @State private var choosesImportMode = false
    @State private var relinkPicker = DocumentPickerPresentation()
    @State private var relinkRequest: (requestID: UUID, bookID: UUID)?
    @State private var unavailableOriginalID: UUID?
    @State private var openingLinkedID: UUID?
    @State private var importCount = 0
    @State private var importProgress: (completed: Int, total: Int)?
    @State private var importConfirmation: ImportConfirmation?
    @State private var notice: String?
    @State private var reading: ReaderPresentation?
    @State private var presentedBookID: UUID?
    @State private var remoteReaderPresented = false
    @State private var visibleReaderID: UUID?
    /// A book to open once the current reader has closed and its writes are saved.
    @State private var queuedBook: (book: Book, annotation: BookAnnotation?, publicOnly: Bool)?
    @State private var savingReaderSwitch = false
    @State private var openingFresh = false
    @State private var foregroundInventoryPending = false
    @State private var foregroundInventoryRunning = false
    @State private var showsOnboarding = false
    @State private var onboardingFilesIntent: OnboardingFilesIntent?
    @State private var importUpgrade: ImportUpgrade?
    private let ecosystemPublisher = EcosystemSnapshotPublisher.shared
    private let readerLaunch = ReaderLaunchCoordinator.shared
    private let launchRestore = ReaderLaunchRestore()
    /// The last open book is reopened at most once per launch, in the first scene that can.
    @MainActor private static var launchRestoreHandled = false
    @State private var shortcutTTS: ShortcutTTS?
    @State private var webBookmark: WebBookmark?
    @State private var confirmsDiscardPausedShares = false

    private enum OnboardingFilesIntent { case dismissingGuide, ready }

    /// The upgrade sheet offered by an import notice, owned by this scene. Set only by the notice's
    /// button; it becomes visible once that alert has gone away, on the same host (`readerID`:
    /// the reader cover that showed it, nil for the library), and clears when the sheet is gone.
    private struct ImportUpgrade {
        let feature: ProFeature
        let readerID: UUID?
        var isVisible = false
    }

    private struct ShortcutTTS: Equatable {
        let id: UUID
        let bookID: UUID
    }

    private enum ShortcutSpeechState: Equatable { case waiting, ready, failed }

    private struct ShortcutSpeechTrigger: Equatable {
        let request: ShortcutTTS
        let state: ShortcutSpeechState
    }

    private struct WebBookmark {
        let book: Book
        let url: URL
    }

    private var accessibleWebBookmark: WebBookmark? {
        guard scenePhase == .active, !privacyLock.isLocked, let webBookmark,
              library.canPresent(webBookmark.book) else { return nil }
        return webBookmark
    }

    private enum Tab: Hashable { case library, recent, remote, settings }

    private struct ImportConfirmation: Identifiable {
        let id = UUID()
        let count: Int
    }

    @MainActor
    private enum ReaderModel {
        case text(TextViewerViewModel)
        case comic(ComicViewerViewModel)
        case pdf(PDFViewerViewModel)
        case epub(EPUBViewerViewModel)

        var speechController: TTSReaderController? {
            switch self {
            case let .text(model): return model.speech
            case let .epub(model): return model.speech
            case .comic, .pdf: return nil
            }
        }

        var shortcutSpeechState: ShortcutSpeechState {
            switch self {
            case let .text(model):
                if model.loadError != nil { return .failed }
                return model.canNavigate || model.speech.isActive ? .ready : .waiting
            case let .epub(model):
                if model.speech.isActive { return .ready }
                if model.loadError != nil { return .failed }
                if case .failed = model.chapterStatus { return .failed }
                return model.canNavigate && model.chapterStatus == .shown ? .ready : .waiting
            case .comic, .pdf: return .failed
            }
        }

        func flushProgress() {
            switch self {
            case let .text(model): model.flushProgress()
            case let .comic(model): model.flushProgress()
            case let .pdf(model): model.flushProgress()
            case let .epub(model): model.flushProgress()
            }
        }

        func samplePositionForBookSwitch() async {
            if case let .epub(model) = self { await model.samplePositionForBookSwitch() }
        }

        @discardableResult
        func flushProgressForBookSwitch() -> Bool {
            switch self {
            case let .text(model): return model.flushProgress()
            case let .comic(model): return model.flushProgress()
            case let .pdf(model): return model.session.flushProgress()
            case let .epub(model): return model.session.flushProgress()
            }
        }

        func close(afterSavingPosition: Bool = false) {
            switch self {
            case let .text(model): model.close()
            case let .comic(model): model.close()
            case let .pdf(model): model.close()
            case let .epub(model): model.close(afterSavingPosition: afterSavingPosition)
            }
        }
    }

    private struct ReaderPresentation: Identifiable {
        let id = UUID()
        let model: ReaderModel
        let obstruction: ReaderObstruction
        let isSecretVault: Bool
        let annotation: BookAnnotation?
        let bookNavigation: ReaderBookNavigationState?
        var libraryTextSearchTarget: LibraryTextSearchTarget? = nil
    }

    var body: some View {
        let tabs = withLaunchRestore(withSpotlightOpening(tabContent))
        return withOnboarding(withPresentations(withWatchObservers(withShortcutObservers(withEcosystemObservers(withLifecycleObservers(tabs))))))
    }

    private var tabContent: some View {
        TabView(selection: $tab) {
            NavigationStack {
                LibraryView(
                    library: library, isPickingFiles: importPicker.isActive, isImporting: importCount > 0,
                    importProgress: importProgress, addedCount: importConfirmation?.count,
                    pickFiles: pickFiles,
                    open: { self.openBook($0.book) },
                    openAnnotation: { selection, annotation in
                        self.openBook(selection.book, at: annotation)
                    },
                    openTextMatch: { try await openLibraryTextMatch($0, authorization: $1) }
                )
            }
            .tabItem { Label("서재", systemImage: "books.vertical") }
            .tag(Tab.library)

            NavigationStack {
                RecentView(library: library, readingStats: readingStats, open: { self.openBook($0.book) })
            }
            .tabItem { Label("최근", systemImage: "clock") }
            .tag(Tab.recent)

            NavigationStack {
                RemoteLibraryView(servers: remoteServers, library: library)
            }
            .environment(\.openRemoteStream, OpenRemoteStreamAction { request in
                self.presentRemoteStream(request)
            })
            .tabItem { Label("원격 서재", systemImage: "externaldrive.connected.to.line.below") }
            .tag(Tab.remote)

            NavigationStack {
                SettingsView(
                    library: library, settings: settings, remoteServers: remoteServers, readingStats: readingStats,
                    canReplayOnboarding: canPresentOnboarding, replayOnboarding: replayOnboarding,
                    openRemoteLibrary: { tab = .remote }
                )
                .navigationTitle("설정")
            }
            .tabItem { Label("설정", systemImage: "gearshape") }
            .tag(Tab.settings)
        }
        .environment(library)
        .background {
            ReadingInteractionObserver(onInteraction: readingStats.noteInteraction)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    private func withLifecycleObservers<Content: View>(_ content: Content) -> some View {
        content
            .task { await readingStats.loadIfNeeded() }
            .task(id: importConfirmation?.id) {
                guard let id = importConfirmation?.id else { return }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                if importConfirmation?.id == id { importConfirmation = nil }
            }
            .onChange(of: scenePhase) { _, phase in
                updateReadingActivity()
                if phase == .active {
                    foregroundInventoryPending = true
                    if library.status == .unavailable {
                        Task { await library.retryOpen() }
                    } else if library.backupPublicationRecoveryPending {
                        Task { await library.retryBackupPublicationRecovery() }
                    } else {
                        refreshForegroundInventoryIfNeeded()
                        Task { await library.refreshCatalogIfNeeded() }
                    }
                    if library.backupPreferencesPending {
                        Task { await library.retryPendingBackupPreferences() }
                    }
                    if library.canWrite {
                        Task {
                            if let actor = try? await library.store() {
                                await RemoteProgressSyncService.shared.drainPendingPushes(store: actor)
                            }
                        }
                    }
                } else {
                    incoming.cancelSharedInboxScan()
                    relockVault()
                    readingStats.flush(protectInBackground: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                let bookID = presentedBookID
                reading?.model.flushProgress()
                if let bookID, reading?.isSecretVault == false, AppGroupContainer.url != nil {
                    library.assertBackgroundTime(for: bookID)
                    Task {
                        _ = try? await library.readerSelection(bookID)
                        await library.refreshReaderCatalog(for: bookID)
                        publishEcosystemSnapshot()
                    }
                }
                relockVault()
            }
            .onChange(of: privacyLock.isEnabled) { _, enabled in if !enabled { relockVault() } }
            .onChange(of: privacyLock.isLocked) { _, locked in if locked { relockVault() } }
            .onChange(of: readerCanAccrueTime) { _, _ in updateReadingActivity() }
            // Open In URLs are received and staged at the scene root (TextViewApp), which stays mounted
            // while the privacy lock hides this view; queued deliveries are imported once it appears and
            // the library is writable, so a delivery that arrived while it was not stays queued.
            .onChange(of: incoming.revision, initial: true) { _, _ in importIncoming() }
            .onChange(of: library.canWrite) { _, writable in
                if writable {
                    importIncoming()
                    refreshForegroundInventoryIfNeeded()
                    Task {
                        if let actor = try? await library.store() {
                            await RemoteProgressSyncService.shared.drainPendingPushes(store: actor)
                        }
                    }
                }
            }
    }

    private func withEcosystemObservers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                publishEcosystemSnapshot()
                if phase == .active {
                    incoming.beginSharedInboxForeground()
                    drainSharedInbox()
                }
            }
            .onChange(of: library.canWrite) { _, ready in
                if ready {
                    publishEcosystemSnapshot()
                    drainSharedInbox()
                }
            }
            .onChange(of: privacyLock.isLocked) { _, locked in
                if locked { incoming.cancelSharedInboxScan() }
                else { drainSharedInbox() }
            }
            .background {
                RootActivityObservers(readingStats: readingStats, ecosystemPublisher: ecosystemPublisher,
                                      publishEcosystemSnapshot: publishEcosystemSnapshot)
            }
    }

    private func publishEcosystemSnapshot() {
        ecosystemPublisher.refresh(library: library, stats: readingStats)
    }

    private func drainSharedInbox(includePaused: Bool = false) {
        guard scenePhase == .active, !privacyLock.isLocked, library.canWrite else { return }
        incoming.adoptSharedInbox(includePaused: includePaused, privacyLock: privacyLock)
        importIncoming()
    }

    private func withWatchObservers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: scenePhase == .active && !privacyLock.isLocked, initial: true) { _, available in
                WatchCompanionBridge.shared.setReaderAvailable(available)
            }
            .onDisappear { WatchCompanionBridge.shared.setReaderAvailable(false) }
    }

    private func withShortcutObservers<Content: View>(_ content: Content) -> some View {
        content
            .onAppear { readerLaunch.readingStats = readingStats }
            .onChange(of: readerLaunch.pending, initial: true) { _, pending in
                if let pending, shortcutTTS?.id != pending.id { shortcutTTS = nil }
                handleShortcut()
            }
            .onChange(of: scenePhase) { _, _ in handleShortcut() }
            .onChange(of: privacyLock.isLocked) { _, locked in
                if !locked { handleShortcut() }
            }
            .onChange(of: library.canWrite) { _, _ in handleShortcut() }
            .onChange(of: openingFresh || openingLinkedID != nil) { _, _ in handleShortcut() }
            .onChange(of: shortcutSpeechTrigger) { _, trigger in
                if let trigger { startShortcutSpeech(trigger) }
            }
    }

    private func handleShortcut() {
        guard scenePhase == .active, !privacyLock.isLocked, library.canWrite,
              !openingFresh, openingLinkedID == nil, let request = readerLaunch.take() else { return }
        shortcutTTS = nil
        guard let book = library.ecosystemRecentBook else { return }
        if request.action == .startTTS, !book.format.isPageBased {
            shortcutTTS = ShortcutTTS(id: request.id, bookID: book.id)
        }
        if showsOnboarding { showsOnboarding = false }
        openBook(book, publicOnly: true)
    }

    private func withSpotlightOpening<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: LibrarySpotlight.shared.pendingOpen, initial: true) { _, _ in openSpotlightBook() }
            .onChange(of: canOpenSpotlightBook) { _, _ in openSpotlightBook() }
    }

    private var canOpenSpotlightBook: Bool {
        scenePhase == .active && !privacyLock.isEnabled && !privacyLock.isLocked && library.canWrite
            && !openingFresh && openingLinkedID == nil
    }

    private func openSpotlightBook() {
        guard canOpenSpotlightBook, let id = LibrarySpotlight.shared.takeOpenRequest(),
              let book = library.publicBookForSpotlight(id) else { return }
        if showsOnboarding { showsOnboarding = false }
        openBook(book, publicOnly: true)
    }

    /// Reopening the book that was open when the app last went away follows the Spotlight rules:
    /// library books only, never with the app lock on, and never over another reader or opening.
    private var canRestoreLaunchBook: Bool {
        !Self.launchRestoreHandled && canOpenSpotlightBook && !hasPresentedReader
    }

    private func withLaunchRestore<Content: View>(_ content: Content) -> some View {
        content.task(id: canRestoreLaunchBook) {
            guard canRestoreLaunchBook else { return }
            // A file, link, shortcut or search result that launched the app arrives just after the
            // library opens; it comes first.
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, canRestoreLaunchBook else { return }
            restoreLaunchBook()
        }
    }

    private func restoreLaunchBook() {
        Self.launchRestoreHandled = true
        guard let id = launchRestore.takeBookToRestore(), !showsOnboarding, importCount == 0,
              readerLaunch.pending == nil, LibrarySpotlight.shared.pendingOpen == nil,
              !incoming.hasQueuedInteractive, shortcutTTS == nil,
              let book = library.publicBookForSpotlight(id) else { return }
        openBook(book, publicOnly: true)
    }

    private var shortcutSpeechTrigger: ShortcutSpeechTrigger? {
        guard let request = shortcutTTS, presentedBookID == request.bookID, let reading else { return nil }
        guard !reading.isSecretVault,
              library.publicGrid.rows.contains(where: { $0.id == request.bookID }) else {
            return ShortcutSpeechTrigger(request: request, state: .failed)
        }
        if reading.model.shortcutSpeechState == .failed { return ShortcutSpeechTrigger(request: request, state: .failed) }
        let status = ReaderCommandCenter.shared.status
        let canRun = scenePhase == .active && !privacyLock.isLocked && visibleReaderID == reading.id &&
            status.hasActiveReader && !status.isRedacted && !reading.obstruction.isPresented
        return ShortcutSpeechTrigger(request: request, state: canRun ? reading.model.shortcutSpeechState : .waiting)
    }

    private func startShortcutSpeech(_ trigger: ShortcutSpeechTrigger) {
        guard let current = shortcutSpeechTrigger, current == trigger else { return }
        if current.state == .failed {
            shortcutTTS = nil
        } else if current.state == .ready, let speech = reading?.model.speechController {
            let center = ReaderCommandCenter.shared
            if speech.ecosystemPlaybackRequested || center.perform(.toggleTTS, source: .shortcut) == .performed {
                shortcutTTS = nil
            }
        }
    }

    private func cancelShortcutSpeech(for bookID: UUID) {
        if shortcutTTS?.bookID == bookID { shortcutTTS = nil }
    }

    private var canPresentOnboarding: Bool {
        scenePhase == .active && !privacyLock.isLocked && !showsOnboarding &&
            !hasPresentedReader && !openingFresh && openingLinkedID == nil &&
            !importPicker.isActive && !relinkPicker.isActive && !choosesImportMode &&
            importCount == 0 && !confirmsDiscardPausedShares &&
            !incoming.hasQueuedInteractive && readerLaunch.pending == nil &&
            notice == nil && accessibleWebBookmark == nil && unavailableOriginalID == nil &&
            importUpgrade == nil
    }

    private var shouldCheckFirstLaunch: Bool {
        library.canWrite && !library.wasExistingInstallation && tab == .library &&
            !library.backupPublicationRecoveryPending && canPresentOnboarding
    }

    private var canStartFilesImport: Bool { library.canWrite && importCount == 0 }

    private var canPresentOnboardingFiles: Bool {
        scenePhase == .active && !privacyLock.isLocked && canStartFilesImport && hasFreePresentationSlot
    }

    /// The import dialog would be dropped while another alert, dialog, picker or reader is up, or
    /// race a reader that is opening or whose cover is still dismissing (`hasPresentedReader`
    /// stays set until `readerDidDismiss` finishes), or an import upgrade sheet queued or shown.
    private var hasFreePresentationSlot: Bool {
        notice == nil && reading == nil && !choosesImportMode && !importPicker.isActive && !relinkPicker.isActive
            && unavailableOriginalID == nil && !confirmsDiscardPausedShares && accessibleWebBookmark == nil
            && !openingFresh && openingLinkedID == nil && !hasPresentedReader && importUpgrade == nil
    }

    private func withOnboarding<Content: View>(_ content: Content) -> some View {
        content
            .task(id: shouldCheckFirstLaunch) {
                guard shouldCheckFirstLaunch, !FirstLaunchOnboarding.isResolved,
                      let store = try? await library.store(),
                      let empty = try? await store.isEmptyForFirstLaunch(),
                      !Task.isCancelled, shouldCheckFirstLaunch, !FirstLaunchOnboarding.isResolved else { return }
                if !empty {
                    // Existing installations shouldn't see the guide after later deleting all books.
                    FirstLaunchOnboarding.markResolved()
                } else {
                    presentOnboarding()
                }
            }
            .sheet(isPresented: $showsOnboarding, onDismiss: onboardingDidDismiss) {
                OnboardingView(library: library, isImporting: importCount > 0, pickFiles: pickFilesFromOnboarding, finish: {
                    tab = .library
                    showsOnboarding = false
                })
            }
            .onChange(of: privacyLock.isLocked) { _, locked in
                if locked { showsOnboarding = false }
            }
            .onChange(of: canPresentOnboardingFiles) { _, ready in
                if ready { presentOnboardingFilesIfReady() }
            }
    }

    private func presentOnboarding() {
        FirstLaunchOnboarding.markResolved()
        showsOnboarding = true
    }

    private func replayOnboarding() {
        guard canPresentOnboarding else { return }
        presentOnboarding()
    }

    private func pickFilesFromOnboarding() {
        onboardingFilesIntent = .dismissingGuide
        showsOnboarding = false
    }

    private func onboardingDidDismiss() {
        guard onboardingFilesIntent == .dismissingGuide else { return }
        onboardingFilesIntent = .ready
        presentOnboardingFilesIfReady()
    }

    private func presentOnboardingFilesIfReady() {
        guard onboardingFilesIntent == .ready, canPresentOnboardingFiles else { return }
        onboardingFilesIntent = nil
        tab = .library
        pickFiles()
    }

    private func withPresentations<Content: View>(_ content: Content) -> some View {
        content
            // `.item` (not a list of book types) so files with unusual or dynamic types stay selectable;
            // the extension and content are validated per file during import. Every pick is imported,
            // including one answering a request that already timed out: this picker has no target.
            .documentPickerSheet(importPicker, contentTypes: [.item], allowsMultipleSelection: true, onDeliver: { _, files in
                importPicked(files)
            })
            .confirmationDialog("파일 가져오기", isPresented: $choosesImportMode, titleVisibility: .visible) {
                Button("서재에 복사(기본)") { importPicker.present(mode: .copied) }
                Button("원본 파일 연결(용량 절약)") { importPicker.present(mode: .linked) }
                if incoming.hasPausedSharedImports {
                    Button("공유 파일 다시 시도") { drainSharedInbox(includePaused: true) }
                    Button("실패한 공유 파일 삭제…", role: .destructive) { confirmsDiscardPausedShares = true }
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("연결한 파일을 옮기거나 삭제하면 다시 연결해야 할 수 있어요.")
            }
            .documentPickerSheet(relinkPicker, contentTypes: [.item], allowsMultipleSelection: false, onDeliver: { request, files in
                finishRelinking(request, files: files)
            }, onCancel: { request in
                if relinkRequest?.requestID == request { relinkRequest = nil }
            })
            .alert("원본을 찾을 수 없어요", isPresented: Binding(
                get: { unavailableOriginalID != nil },
                set: { if !$0 { unavailableOriginalID = nil } }
            ), presenting: unavailableOriginalID) { id in
                Button("다시 연결") {
                    pickOriginal(for: id)
                }
                Button("취소", role: .cancel) {}
            } message: { _ in
                Text("파일 앱에서 등록했던 원본 파일을 다시 선택해 주세요.")
            }
            .fullScreenCover(item: $reading, onDismiss: readerDidDismiss) { presentation in
                readerWithBookNavigation(presentation)
                    .environment(presentation.obstruction)
                    .environment(settings)
                    .environment(readingStats)
                    .environment(\.initialReaderAnnotation, presentation.annotation)
                    .id(presentation.id)
                    .onAppear {
                        guard reading?.id == presentation.id else { return }
                        visibleReaderID = presentation.id
                        WatchCompanionBridge.shared.bindSpeech(
                            presentation.isSecretVault ? nil : presentation.model.speechController, readerID: presentation.id
                        )
                        readingStats.noteInteraction()
                        updateReadingActivity()
                    }
                    .onChange(of: presentation.isSecretVault ? nil : presentation.model.speechController?.ecosystemPlaybackRequested) { _, _ in
                        WatchCompanionBridge.shared.publishProgress()
                    }
                    .onDisappear {
                        WatchCompanionBridge.shared.unbindSpeech(readerID: presentation.id)
                        guard visibleReaderID == presentation.id else { return }
                        visibleReaderID = nil
                        updateReadingActivity()
                    }
                    .alert(
                        "파일 가져오기",
                        isPresented: Binding(
                            get: { notice != nil },
                            set: { if !$0 { importNoticeDismissed(readerID: presentation.id) } }
                        )
                    ) {
                        if let feature = ProImportUpgrade.feature(for: notice) {
                            Button("Pro 알아보기") { queueImportUpgrade(feature, readerID: presentation.id) }
                        }
                        Button("확인", role: .cancel) {}
                    } message: {
                        Text(notice ?? "")
                    }
                    .proUpgradeSheet(importUpgradeBinding(readerID: presentation.id), onDismiss: importUpgradeDidDismiss)
            }
            .alert(
                "파일 가져오기",
                isPresented: Binding(
                    get: { notice != nil && reading == nil },
                    set: { if !$0 { importNoticeDismissed(readerID: nil) } }
                )
            ) {
                if let feature = ProImportUpgrade.feature(for: notice) {
                    Button("Pro 알아보기") { queueImportUpgrade(feature, readerID: nil) }
                }
                Button("확인", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
            .proUpgradeSheet(importUpgradeBinding(readerID: nil), onDismiss: importUpgradeDidDismiss)
            .alert("실패한 공유 파일을 모두 삭제할까요?", isPresented: $confirmsDiscardPausedShares) {
                Button("삭제", role: .destructive) {
                    Task {
                        if !(await incoming.discardPausedSharedImports()) {
                            notice = String(localized: "공유 파일을 모두 삭제하지 못했어요. 다시 시도해 주세요.")
                        }
                    }
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("자동 재시도가 멈춘 공유 파일만 삭제해요. 서재에 추가한 책은 그대로 남아요.")
            }
            .alert("공유한 웹 링크", isPresented: Binding(
                get: { accessibleWebBookmark != nil },
                set: { if !$0 { webBookmark = nil } }
            ), presenting: accessibleWebBookmark) { bookmark in
                Button("브라우저에서 열기") {
                    guard let current = accessibleWebBookmark, current.book.id == bookmark.book.id,
                          current.url == bookmark.url, SharedInboxFormat.isWebURL(current.url) else { return }
                    openURL(current.url)
                }
                Button("취소", role: .cancel) {}
            } message: { _ in
                Text(accessibleWebBookmark?.url.host ?? "")
            }
    }

    private func pickFiles() {
        guard canStartFilesImport else { return }
        choosesImportMode = true
    }

    /// The notice's upgrade button: queued, not shown, while its alert is still up.
    private func queueImportUpgrade(_ feature: ProFeature, readerID: UUID?) {
        importUpgrade = ImportUpgrade(feature: feature, readerID: readerID)
        // SwiftUI may close the alert before running the button's action.
        if notice == nil { showQueuedImportUpgrade(readerID: readerID) }
    }

    private func importNoticeDismissed(readerID: UUID?) {
        notice = nil
        showQueuedImportUpgrade(readerID: readerID)
    }

    /// Shows the queued sheet on the host whose alert offered it, if that host is still up and the
    /// app is not locked; otherwise the offer is dropped.
    private func showQueuedImportUpgrade(readerID: UUID?) {
        guard var upgrade = importUpgrade, !upgrade.isVisible, upgrade.readerID == readerID else { return }
        // A root offer also yields to a reader that is opening or whose cover is still dismissing,
        // and to the first-launch guide, which share the root presentation slot.
        let rootSlotFree = readerID != nil
            || (!hasPresentedReader && !openingFresh && openingLinkedID == nil && !showsOnboarding)
        guard readerID == reading?.id, rootSlotFree, !privacyLock.isLocked, scenePhase == .active else {
            importUpgrade = nil
            return
        }
        upgrade.isVisible = true
        importUpgrade = upgrade
    }

    private func importUpgradeBinding(readerID: UUID?) -> Binding<ProFeature?> {
        Binding(
            get: {
                guard let importUpgrade, importUpgrade.isVisible, importUpgrade.readerID == readerID else { return nil }
                return importUpgrade.feature
            },
            // Hidden now, but the slot stays reserved until the sheet has fully gone (`onDismiss`).
            set: { if $0 == nil, importUpgrade?.readerID == readerID { importUpgrade?.isVisible = false } }
        )
    }

    private func importUpgradeDidDismiss() {
        if importUpgrade?.isVisible == false { importUpgrade = nil }
    }

    private func pickOriginal(for bookID: UUID) {
        guard let requestID = relinkPicker.present(mode: .linked) else { return }
        relinkRequest = (requestID, bookID)
    }

    private func finishRelinking(_ request: UUID, files: [DeliveredFile]) {
        guard let pending = relinkRequest, pending.requestID == request, let file = files.first else {
            files.forEach(FileImportService.discardDelivery)
            return
        }
        relinkRequest = nil
        Task {
            defer { files.forEach(FileImportService.discardDelivery) }
            do {
                try await library.relinkOriginal(pending.bookID, using: file)
                await presentFresh(pending.bookID)
            } catch is CancellationError {
            } catch {
                notice = FileImportService.failureReport(for: file, error: error)
            }
        }
    }

    /// Imports picked files, already secured in the picker callback, reporting a result per file.
    private func importPicked(_ files: [DeliveredFile]) {
        guard !files.isEmpty else { return }
        tab = .library
        importConfirmation = nil
        if files.count == 1, let file = files.first, let reason = FileImportService.unsupportedReason(for: file) {
            FileImportService.discardDelivery(file)
            notice = "\(file.displayName): \(reason)"
            return
        }
        importCount += 1
        importProgress = (0, files.count)
        Task {
            defer {
                importCount -= 1
                importProgress = nil
            }
            await library.openIfNeeded()
            guard library.canWrite, let store = try? await library.store() else {
                // Kept, not dropped: imported with the Open In queue once the library is writable.
                incoming.adopt(files)
                notice = String(localized: "서재를 열 수 없어 아직 파일을 추가하지 못했어요. 받은 파일은 보관해 두었다가 서재가 열리면 가져와요. 서재 탭에서 다시 열어 보세요.")
                return
            }
            let report = await importFiles(files, into: store, showsProgress: true) { index, _ in
                FileImportService.discardDelivery(files[index])
                return nil
            }
            await library.refreshInventory()
            library.refreshCatalog()
            finishImport(report, openAfter: files.count == 1, confirms: true)
        }
    }

    /// Imports queued Open In deliveries once the library is writable. A delivery stays queued while
    /// the library cannot be opened, and leaves the queue only after its import finished.
    private func importIncoming() {
        if showsOnboarding, incoming.hasQueuedInteractive { showsOnboarding = false }
        guard incoming.hasQueued, !incoming.isImporting else { return }
        incoming.isImporting = true
        if incoming.hasQueuedInteractive { tab = .library }
        importCount += 1
        Task {
            defer {
                importCount -= 1
                incoming.isImporting = false
            }
            await library.openIfNeeded()
            guard library.canWrite, let store = try? await library.store() else {
                notice = String(localized: "서재를 열 수 없어 아직 파일을 추가하지 못했어요. 받은 파일은 보관해 두었다가 서재가 열리면 가져와요. 서재 탭에서 다시 열어 보세요.")
                return
            }
            while incoming.hasQueued {
                let items = incoming.take()
                if items.count == 1, let item = items.first,
                   let reason = FileImportService.unsupportedReason(for: item.file) {
                    _ = await incoming.finish(item, error: FileImportError.unsupported)
                    notice = "\(item.file.displayName): \(reason)"
                    continue
                }
                let report = await importFiles(items.map(\.file), into: store, showsProgress: false) { index, error in
                    await incoming.finish(items[index], error: error)
                }
                if !report.added.isEmpty {
                    await library.refreshInventory()
                    library.refreshCatalog()
                }
                finishImport(report, openAfter: items.count == 1 && items.allSatisfy(\.opensAfterImport),
                             confirms: false)
            }
        }
    }

    private struct ImportReport {
        var added: [Book] = []
        var reused = 0
        var errors: [String] = []
        /// A new book refused for Pro, kept apart from the (truncated) error messages.
        var proFeature: ProFeature?
    }

    /// Imports each file in order; `finished` gets each file's index and outcome once it is done.
    private func importFiles(
        _ files: [DeliveredFile], into store: LibraryStoreActor, showsProgress: Bool,
        finished: (Int, Error?) async -> String?
    ) async -> ImportReport {
        var report = ImportReport()
        for (index, file) in files.enumerated() {
            defer { if showsProgress { importProgress = (index + 1, files.count) } }
            do {
                let outcome = try await FileImportService.importDelivered(file, into: store)
                report.added.append(outcome.book)
                if outcome.reused { report.reused += 1 }
                _ = await finished(index, nil)
            } catch {
                let reason = FileImportService.failureReport(for: file, error: error)
                let handling = (await finished(index, error)).map { "\n\($0)" } ?? ""
                report.errors.append(reason + handling)
                report.proFeature = report.proFeature ?? ProImportUpgrade.feature(of: error)
            }
        }
        return report
    }

    private func finishImport(_ report: ImportReport, openAfter: Bool, confirms: Bool) {
        if !report.errors.isEmpty {
            let examples = report.errors.prefix(5).joined(separator: "\n\n")
            let more = report.errors.count > 5 ? String(localized: "\n\n그 외 \(report.errors.count - 5)개") : ""
            let reusedText = report.reused > 0 ? String(localized: " (이미 서재에 있던 책 \(report.reused)개)") : ""
            notice = String(localized: "추가 \(report.added.count)개\(reusedText) · 실패 \(report.errors.count)개\n\n\(examples)\(more)")
            ProImportUpgrade.offer(report.proFeature, notice: notice)
        } else if openAfter, let book = report.added.first {
            openBook(book)
        } else if confirms, report.added.count > 1 {
            importConfirmation = ImportConfirmation(count: report.added.count)
        }
    }

    /// Resolve a new position only after the previous reader has saved its work.
    private func openBook(_ book: Book, at annotation: BookAnnotation? = nil, publicOnly: Bool = false) {
        guard library.canPresent(book), !publicOnly || !book.isSecretVault else {
            cancelShortcutSpeech(for: book.id)
            return
        }
        let id = book.id
        if !publicOnly || shortcutTTS?.bookID != id { shortcutTTS = nil }
        if annotation == nil, presentedBookID == id, reading != nil { return }
        if let presentation = reading, let current = presentedBookID {
            saveBeforeBookSwitch(from: presentation, bookID: current, to: book, at: annotation, publicOnly: publicOnly)
        } else if hasPresentedReader {
            queueBookAfterDismissingReader(book, at: annotation, publicOnly: publicOnly)
        } else {
            Task { await self.presentFresh(id, at: annotation, publicOnly: publicOnly) }
        }
    }

    private func saveBeforeBookSwitch(
        from presentation: ReaderPresentation, bookID: UUID, to book: Book,
        at annotation: BookAnnotation?, publicOnly: Bool
    ) {
        guard !savingReaderSwitch else { cancelShortcutSpeech(for: book.id); return }
        savingReaderSwitch = true
        Task {
            defer { savingReaderSwitch = false }
            await presentation.model.samplePositionForBookSwitch()
            guard reading?.id == presentation.id else { cancelShortcutSpeech(for: book.id); return }
            presentation.model.flushProgressForBookSwitch()
            save: while true {
                await library.drainReaderWrites(for: bookID)
                guard reading?.id == presentation.id, scenePhase == .active, !privacyLock.isLocked,
                      library.canPresent(book) else { break }
                switch library.readerPositionSaveState(for: bookID) {
                case .pending: continue
                case .failed: break save
                case .saved: break
                }
                // The current reader can report another position while an earlier one is saved.
                if presentation.model.flushProgressForBookSwitch() { continue }
                queueBookAfterDismissingReader(book, at: annotation, publicOnly: publicOnly, positionSaved: true)
                return
            }
            cancelShortcutSpeech(for: book.id)
        }
    }

    private func queueBookAfterDismissingReader(
        _ book: Book, at annotation: BookAnnotation?, publicOnly: Bool, positionSaved: Bool = false
    ) {
        queuedBook = (book, annotation, publicOnly)
        endReadingActivity()
        reading?.model.close(afterSavingPosition: positionSaved)
        reading = nil
    }

    private func presentFresh(_ id: UUID, at annotation: BookAnnotation? = nil, publicOnly: Bool = false) async {
        guard !openingFresh, openingLinkedID == nil else { cancelShortcutSpeech(for: id); return }
        openingFresh = true
        defer { openingFresh = false }
        do {
            let selection = try await library.readerSelection(id, syncRemoteProgress: true)
            // Another book opened meanwhile; do not close it for this one.
            guard !hasPresentedReader, !publicOnly || !selection.book.isSecretVault else {
                cancelShortcutSpeech(for: id)
                return
            }
            presentReader(selection, at: annotation, publicOnly: publicOnly)
        } catch is CancellationError {
            cancelShortcutSpeech(for: id)
        } catch {
            cancelShortcutSpeech(for: id)
            notice = String(localized: "책을 열지 못했어요. 서재에서 다시 열어 보세요.")
        }
    }

    private var hasPresentedReader: Bool { presentedBookID != nil || remoteReaderPresented }

    private func presentRemoteStream(_ request: RemoteStreamRequest) {
        guard !hasPresentedReader, openingLinkedID == nil, !privacyLock.isLocked, scenePhase == .active,
              RemoteStreaming.isStreamable(request.item, on: request.server) else { return }
        shortcutTTS = nil
        let servers = remoteServers
        let model = ComicViewerViewModel(streamTitle: request.item.name) {
            try await RemoteStreaming.open(request, servers: servers)
        }
        remoteReaderPresented = true
        reading = ReaderPresentation(
            model: .comic(model), obstruction: ReaderObstruction(), isSecretVault: false, annotation: nil,
            bookNavigation: nil
        )
    }

    private func presentReader(_ selection: ReadingSelection, at annotation: BookAnnotation?, publicOnly: Bool = false) {
        guard !hasPresentedReader, library.canPresent(selection.book),
              !publicOnly || (!selection.book.isSecretVault && !privacyLock.isLocked && scenePhase == .active),
              !selection.book.isSecretVault || scenePhase == .active else {
            cancelShortcutSpeech(for: selection.id)
            return
        }
        if selection.book.format == .html, selection.book.fileSizeBytes <= UInt64(SharedInboxFormat.maximumWebBookmarkBytes),
           let file = try? BookFileAccess.managedURL(for: selection.book),
           let data = SharedEcosystemStore.readRegularFile(file, maximumBytes: SharedInboxFormat.maximumWebBookmarkBytes),
           let url = SharedInboxManifest.webBookmarkURL(in: data) {
            cancelShortcutSpeech(for: selection.id)
            webBookmark = WebBookmark(book: selection.book, url: url)
            return
        }
        if selection.book.storageMode == .linked && selection.fileAccess == nil {
            let id = selection.id
            guard openingLinkedID == nil else { cancelShortcutSpeech(for: id); return }
            openingLinkedID = id
            Task {
                defer { if openingLinkedID == id { openingLinkedID = nil } }
                do {
                    let access = try await library.openReadingFile(for: selection.book)
                    guard openingLinkedID == id, !hasPresentedReader else {
                        cancelShortcutSpeech(for: id)
                        return
                    }
                    presentReader(ReadingSelection(book: selection.book, progress: selection.progress, fileAccess: access),
                                  at: annotation, publicOnly: publicOnly)
                } catch BookFileAccessError.originalUnavailable {
                    cancelShortcutSpeech(for: id)
                    if openingLinkedID == id { unavailableOriginalID = id }
                } catch is CancellationError {
                    cancelShortcutSpeech(for: id)
                } catch {
                    cancelShortcutSpeech(for: id)
                    if openingLinkedID == id { notice = error.localizedDescription }
                }
            }
        } else {
            let model: ReaderModel
            switch selection.book.format {
            case .plainText:
                let reader = TextViewerViewModel(selection: selection, library: library)
                reader.speech.useSettings(settings)
                model = .text(reader)
            case .comicArchive: model = .comic(ComicViewerViewModel(selection: selection, library: library))
            case .pdf: model = .pdf(PDFViewerViewModel(selection: selection, library: library))
            case .epub, .html, .markdown, .fb2, .docx, .mobi:
                let reader = EPUBViewerViewModel(selection: selection, library: library)
                reader.speech.useSettings(settings)
                model = .epub(reader)
            }
            presentedBookID = selection.id
            settings.beginReading(book: selection.book)
            let stats = readingStats
            let isPrivate = selection.book.isSecretVault
            let navigation = ReaderBookNavigationState(bookID: selection.id)
            library.observeReaderCompletion(for: selection.id, onFinish: { [weak stats] id, date in
                stats?.markFinished(bookID: id, at: date, isPrivate: isPrivate)
            }, onReachEnd: { [weak navigation] in
                navigation?.offersNext = true
            })
            let presentation = ReaderPresentation(
                model: model, obstruction: ReaderObstruction(), isSecretVault: isPrivate,
                annotation: annotation, bookNavigation: navigation
            )
            reading = presentation
            // Remembered for the next launch only once it has stayed open, so a book that closes the
            // app while opening is not reopened every launch.
            let bookID = selection.id
            Task {
                try? await Task.sleep(for: ReaderLaunchRestore.recordDelay)
                guard reading?.id == presentation.id, presentedBookID == bookID else { return }
                launchRestore.readerDidOpen(bookID, isPrivate: isPrivate)
            }
        }
    }

    @ViewBuilder
    private func readerWithBookNavigation(_ presentation: ReaderPresentation) -> some View {
        if let navigation = presentation.bookNavigation {
            let neighbors = library.readerBookNeighbors(for: navigation.bookID, isSecretVault: presentation.isSecretVault)
            let offersNext = navigation.offersNext && neighbors.next != nil && reading?.id == presentation.id
                && scenePhase == .active && !privacyLock.isLocked && !savingReaderSwitch
                && !presentation.obstruction.isPresented && notice == nil
            librarySearchReader(presentation)
                .readerBookNavigation(neighbors: neighbors, offersNext: Binding(
                    get: { offersNext },
                    set: { if !$0 { navigation.offersNext = false } }
                )) { book in
                    openReaderNeighbor(book, from: presentation, bookID: navigation.bookID)
                }
        } else {
            librarySearchReader(presentation)
        }
    }

    private func openReaderNeighbor(_ book: Book, from presentation: ReaderPresentation, bookID: UUID) {
        guard reading?.id == presentation.id, scenePhase == .active, !privacyLock.isLocked else { return }
        let neighbors = library.readerBookNeighbors(for: bookID, isSecretVault: presentation.isSecretVault)
        guard let destination = [neighbors.previous, neighbors.next].compactMap({ $0 }).first(where: { $0.id == book.id }) else {
            return
        }
        openBook(destination)
    }

    private func relockVault() {
        library.lockVault()
        if let webBookmark, webBookmark.book.isSecretVault || !library.canPresent(webBookmark.book) {
            self.webBookmark = nil
        }
        if queuedBook?.book.isSecretVault == true { queuedBook = nil }
        guard reading?.isSecretVault == true else { return }
        endReadingActivity()
        reading?.model.close()
        reading = nil
    }

    @ViewBuilder
    private func readerView(_ model: ReaderModel) -> some View {
        switch model {
        case let .text(model): TextViewerView(model: model, library: library, settings: settings)
        case let .comic(model): ComicViewerView(model: model, library: library, settings: settings)
        case let .pdf(model): PDFViewerView(model: model, library: library, settings: settings)
        case let .epub(model): EPUBViewerView(model: model, library: library, settings: settings)
        }
    }

    private func openLibraryTextMatch(_ match: LibraryTextSearchMatch, authorization: VaultAuthorization?) async throws {
        guard !hasPresentedReader, !openingFresh, openingLinkedID == nil, !privacyLock.isLocked,
              scenePhase == .active, library.librarySearchSourceIsCurrent(match.book) else {
            throw PageReaderError.fileUnavailable
        }
        try LibraryTextSearch.authorize(match.book, using: authorization)
        openingFresh = true
        defer { openingFresh = false }
        let fresh = try await library.readerSelection(match.book.id, syncRemoteProgress: true)
        guard fresh.book.hasSameLibrarySearchSource(as: match.book) else { throw PageReaderError.fileUnavailable }
        try LibraryTextSearch.authorize(fresh.book, using: authorization)
        let access: BookFileAccess.Lease?
        if fresh.book.storageMode == .linked {
            let store = try await library.store()
            guard library.librarySearchSourceIsCurrent(fresh.book) else { throw PageReaderError.fileUnavailable }
            access = try await BookFileAccess.openLocalForSearch(fresh.book, in: store)
        } else {
            access = nil
        }
        let selection = ReadingSelection(book: fresh.book, progress: fresh.progress, fileAccess: access)
        try await LibraryTextSearch.verify(selection, file: match.file)
        try Task.checkCancellation()
        try LibraryTextSearch.authorize(fresh.book, using: authorization)
        guard !hasPresentedReader, !privacyLock.isLocked, scenePhase == .active,
              library.librarySearchSourceIsCurrent(fresh.book) else { throw PageReaderError.fileUnavailable }
        shortcutTTS = nil
        presentReader(selection, at: nil)
        guard presentedBookID == selection.id else { throw PageReaderError.fileUnavailable }
        reading?.libraryTextSearchTarget = match.target
    }

    @ViewBuilder
    private func librarySearchReader(_ presentation: ReaderPresentation) -> some View {
        let view = readerView(presentation.model)
        switch (presentation.model, presentation.libraryTextSearchTarget) {
        case let (.text(model), .text(offset)?):
            view.modifier(LibraryTextSearchArrival(ready: model.canNavigate) { model.jump(to: offset, remembersOrigin: false) })
        case let (.epub(model), .chapter(chapter, target)?):
            view.modifier(LibraryTextSearchArrival(ready: model.canNavigate) { model.go(chapter: chapter, target: target) })
        case let (.pdf(model), .pdf(location)?):
            view.modifier(LibraryTextSearchArrival(ready: model.canNavigate) { model.go(to: location) })
        default:
            view
        }
    }

    private func readerDidDismiss() {
        launchRestore.readerDidClose()
        let closed = presentedBookID
        if let closed { settings.endReading(bookID: closed) }
        if let closed, shortcutTTS?.bookID == closed, queuedBook?.book.id != closed { shortcutTTS = nil }
        // A sheet inside the closed cover went with it, possibly without its own `onDismiss`.
        if importUpgrade?.readerID != nil { importUpgrade = nil }
        endReadingActivity()
        Task {
            if let closed { await library.readerDidClose(closed) }
            readingStats.flush(protectInBackground: true)
            publishEcosystemSnapshot()
            presentedBookID = nil
            remoteReaderPresented = false
            if let next = queuedBook {
                queuedBook = nil
                await self.presentFresh(next.book.id, at: next.annotation, publicOnly: next.publicOnly)
            }
            refreshForegroundInventoryIfNeeded()
        }
    }

    private func refreshForegroundInventoryIfNeeded() {
        guard foregroundInventoryPending, !foregroundInventoryRunning, library.canWrite else { return }
        Task {
            guard foregroundInventoryPending, !foregroundInventoryRunning, scenePhase == .active else { return }
            if let lastScan = library.lastInventoryScan,
               lastScan.duration(to: ContinuousClock().now) < .seconds(30) {
                foregroundInventoryPending = false
                return
            }
            guard !hasPresentedReader else { return }
            foregroundInventoryPending = false
            foregroundInventoryRunning = true
            await library.refreshInventory()
            foregroundInventoryRunning = false
            refreshForegroundInventoryIfNeeded()
        }
    }

    private var readerCanAccrueTime: Bool {
        guard !remoteReaderPresented, let reading, visibleReaderID == reading.id else { return false }
        return scenePhase == .active && !privacyLock.isLocked && !reading.obstruction.isPresented && notice == nil
    }

    private func updateReadingActivity() {
        // Secret vault reading counts here but never leaves the device through iCloud.
        readingStats.setReadingActive(readerCanAccrueTime, isPrivate: reading?.isSecretVault == true)
    }

    private func endReadingActivity() {
        visibleReaderID = nil
        readingStats.setReadingActive(false)
        readingStats.flush(protectInBackground: true)
    }
}

@MainActor
@Observable
final class ReaderObstruction {
    var isPresented = false
}

/// Open In deliveries, staged synchronously when the URL arrives and imported by RootTabView.
/// A delivery is owned here from arrival until its import finished (`finish`), so one that cannot
/// be imported yet (library not writable) stays queued instead of being dropped.
@MainActor
@Observable
final class IncomingDocuments {
    struct Item {
        let id = UUID()
        /// The delivered path for duplicate suppression; nil for deliveries adopted from the picker.
        let key: String?
        let signature: String?
        let file: DeliveredFile
        /// Told once whether the import succeeded, after the delivery was released.
        var completion: (@MainActor (Bool) -> Void)? = nil
        /// False for background deliveries (iCloud Drive downloads) that must not switch tabs or
        /// replace the book being read.
        var opensAfterImport = true
        var sharedDelivery: AppGroupContainer.Delivery? = nil
    }

    private enum Phase {
        case queued, inFlight
        case succeeded(Date)
    }

    private(set) var revision = 0
    private(set) var hasPausedSharedImports = false
    /// Set while RootTabView drains the queue, so two drains never run at once.
    @ObservationIgnored var isImporting = false
    @ObservationIgnored private var queue: [Item] = []
    @ObservationIgnored private var recent: [String: (item: UUID, signature: String?, phase: Phase)] = [:]
    @ObservationIgnored private var sharedInFlight: Set<UUID> = []
    @ObservationIgnored private var sharedAttempted: Set<UUID> = []
    @ObservationIgnored private var sharedInboxTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSharedScan: Bool?
    @ObservationIgnored private var discardingPausedShares = false
    @ObservationIgnored private var pausedSharesEpoch: UInt64 = 0
    @ObservationIgnored private weak var sharedScanPrivacyLock: PrivacyLockManager?

    var hasQueued: Bool { !queue.isEmpty }
    var hasQueuedInteractive: Bool { queue.contains { $0.opensAfterImport } }

    /// Call from `onOpenURL`. Non-file URLs are ignored: the app declares no URL scheme, and a host
    /// such as LiveContainer may forward its own launch URLs. The same file delivered again while
    /// its first delivery is queued or importing, or within 30 seconds after it succeeded (a
    /// duplicate scene/host delivery), is dropped instead of racing the first import, whose Inbox
    /// cleanup would otherwise make the second one fail. After a failure it is accepted again.
    ///
    /// `completion`, if given, is called exactly once: with the import's outcome from `finish`, or
    /// with false right away when the delivery is not queued (not a file, a duplicate, not staged).
    func receive(_ url: URL, opensAfterImport: Bool = true,
                 completion: (@MainActor (Bool) -> Void)? = nil) {
        guard url.isFileURL else {
            completion?(false)
            return
        }
        let now = Date()
        recent = recent.filter { entry in
            guard case let .succeeded(date) = entry.value.phase else { return true }
            return now.timeIntervalSince(date) < 30
        }
        let key = url.standardizedFileURL.path
        let signature = Self.signature(of: url)
        if let previous = recent[key], signature == nil || signature == previous.signature {
            completion?(false)
            return
        }
        guard let file = FileImportService.stageDeliveries([url], origin: .openURL).first else {
            completion?(false)
            return
        }
        let item = Item(key: key, signature: signature, file: file, completion: completion,
                        opensAfterImport: opensAfterImport)
        recent[key] = (item: item.id, signature: signature, phase: .queued)
        queue.append(item)
        revision &+= 1
    }

    /// Queues picked files that could not be imported yet; they are not duplicate-suppressed.
    func adopt(_ files: [DeliveredFile]) {
        guard !files.isEmpty else { return }
        queue.append(contentsOf: files.map { Item(key: nil, signature: nil, file: $0) })
        revision &+= 1
    }

    func beginSharedInboxForeground() { sharedAttempted = sharedInFlight }

    func adoptSharedInbox(includePaused: Bool, privacyLock: PrivacyLockManager) {
        sharedScanPrivacyLock = privacyLock
        pendingSharedScan = (pendingSharedScan ?? false) || includePaused
        startSharedInboxScan()
    }

    func cancelSharedInboxScan() {
        pendingSharedScan = nil
        sharedInboxTask?.cancel()
    }

    private func startSharedInboxScan() {
        guard sharedInboxTask == nil, let includePaused = pendingSharedScan,
              let privacyLock = sharedScanPrivacyLock else { return }
        pendingSharedScan = nil
        let epoch = pausedSharesEpoch
        sharedInboxTask = Task {
            defer {
                sharedInboxTask = nil
                startSharedInboxScan()
            }
            let scan = await AppGroupContainer.scanInbox(
                excluding: sharedInFlight, attempted: sharedAttempted, includePaused: includePaused
            )
            guard !Task.isCancelled, !privacyLock.isLocked, UIApplication.shared.applicationState == .active else {
                await AppGroupContainer.discardStagedInboxFiles(scan)
                return
            }
            for (delivery, file) in scan.staged {
                sharedInFlight.insert(delivery.manifest.id)
                sharedAttempted.insert(delivery.manifest.id)
                queue.append(Item(key: nil, signature: nil, file: file, opensAfterImport: false, sharedDelivery: delivery))
            }
            // A discard that finished meanwhile reported a newer paused set.
            if epoch == pausedSharesEpoch { updatePausedShares(scan.paused) }
            if !scan.staged.isEmpty { revision &+= 1 }
        }
    }

    func discardPausedSharedImports() async -> Bool {
        guard !discardingPausedShares else { return true }
        discardingPausedShares = true
        let result = await AppGroupContainer.discardPausedInboxDeliveries(excluding: sharedInFlight)
        pausedSharesEpoch &+= 1
        updatePausedShares(result.paused)
        discardingPausedShares = false
        return result.success
    }

    private func updatePausedShares(_ ids: Set<UUID>) {
        let paused = !ids.isSubset(of: sharedInFlight)
        if hasPausedSharedImports != paused { hasPausedSharedImports = paused }
    }

    /// Hands the queued deliveries to the importer; each must come back through `finish`.
    func take() -> [Item] {
        let items = queue
        queue = []
        for item in items { update(item, to: .inFlight) }
        return items
    }

    /// Releases a delivery whose import finished. A failure clears its suppression so sharing the
    /// same file again retries it.
    func finish(_ item: Item, error: Error?) async -> String? {
        let succeeded = error == nil
        if item.sharedDelivery == nil { FileImportService.discardDelivery(item.file) }
        if succeeded {
            update(item, to: .succeeded(Date()))
        } else if let key = item.key, recent[key]?.item == item.id {
            recent[key] = nil
        }
        item.completion?(succeeded)
        guard let delivery = item.sharedDelivery else { return nil }
        let result = await AppGroupContainer.finishInboxDelivery(delivery, file: item.file, error: error)
        sharedInFlight.remove(delivery.manifest.id)
        updatePausedShares(result.paused)
        return result.message
    }

    private func update(_ item: Item, to phase: Phase) {
        guard let key = item.key, let entry = recent[key], entry.item == item.id else { return }
        recent[key] = (item: entry.item, signature: entry.signature, phase: phase)
    }

    private static func signature(of url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else { return nil }
        return "\(size)-\(values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)"
    }
}

@MainActor
private struct RootActivityObservers: View {
    let readingStats: ReadingStatsStore
    let ecosystemPublisher: EcosystemSnapshotPublisher
    let publishEcosystemSnapshot: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .onChange(of: readingStats.revision) { _, _ in publishEcosystemSnapshot() }
            .onChange(of: readingStats.dailyGoalMinutes) { _, _ in publishEcosystemSnapshot() }
            .onChange(of: ecosystemPublisher.coverRevision) { _, _ in publishEcosystemSnapshot() }
            .onChange(of: ReaderCommandCenter.shared.status) { _, _ in WatchCompanionBridge.shared.publishProgress() }
    }
}

@MainActor
private struct ReaderObstructionModifier: ViewModifier {
    @Environment(ReaderObstruction.self) private var obstruction: ReaderObstruction?
    let isPresented: Bool

    func body(content: Content) -> some View {
        content.onChange(of: isPresented, initial: true) { _, presented in
            obstruction?.isPresented = presented
        }
    }
}

extension View {
    /// One combined presentation state per viewer, scoped to that reader's cover.
    @MainActor
    func obstructsReading(when isPresented: Bool) -> some View {
        modifier(ReaderObstructionModifier(isPresented: isPresented))
    }
}
