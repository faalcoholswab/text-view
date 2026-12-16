import DesignSystem
import Foundation
import MonetizationKit
import ReaderAIKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ComicViewerView: View {
    let library: LibrarySession
    let settings: ViewerSettingsStore
    let model: ComicViewerViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var chrome = ReaderChromeController()
    @State private var sheet: Sheet?
    @State private var sheetVisible = false
    @State private var opensFullSettings = false
    @State private var bookmarks: [Bookmark] = []
    @State private var pendingBookmark: ReaderBookmarkIntent?
    @State private var brightnessPercent: Int?
    @StateObject private var toast = ReaderToastController()
    @State private var isScrubbing = false
    @State private var keyFocusRevision = 0
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true) }
    private var aiProAccess: ProAccessStore? { proAccess ?? ProAccessStore.current }
    private var aiPro: ProGate { ProGate(store: aiProAccess, upgrade: $upgrade) }

    private enum Sheet: String, Identifiable {
        case bookmarks, quickSettings, settings, goTo
        var id: String { rawValue }
    }

    private struct Viewport: Equatable {
        let size: CGSize
        let scale: CGFloat
        let comic: ViewerSettings.Comic
        let allowsSpreads: Bool
    }

    init(model: ComicViewerViewModel, library: LibrarySession, settings: ViewerSettingsStore) {
        self.model = model
        self.library = library
        self.settings = settings
    }

    var body: some View {
        observedReader
            .sheet(item: $sheet, onDismiss: handleSheetDismiss, content: sheetContent)
            .alert("읽기 기록", isPresented: sessionNoticePresented) {
                Button("확인", role: .cancel) {}
            } message: {
                Text(model.sessionNotice ?? "")
            }
            .obstructsReading(when: readerObstructed)
            .readerInputs(commandHandler, settings: settings)
            .proUpgradeSheet($upgrade)
            .onChange(of: upgrade) { previous, current in
                if previous != nil && current == nil { keyFocusRevision += 1 }
            }
    }

    private var baseReader: some View {
        let palette = settings.value.palette
        return reader(palette, comic: settings.value.comic, behavior: settings.value.reader)
            .readerKeyboardShortcuts(keyboardShortcuts)
            .overlay(alignment: .top) { heatOverlay(palette) }
            .background { metadataBackground }
            .readerChrome(chrome, autoHide: settings.value.reader.autoHideChrome, blocked: chromeBlocked)
            .readerKeepsScreenAwake(settings.value.reader.keepScreenAwake)
    }

    private var lifecycleReader: some View {
        let aiProAccess = self.aiProAccess
        let taskID: ObjectIdentifier? = aiProAccess.map { ObjectIdentifier($0) }
        return baseReader
            .task(id: taskID) {
                if !Task.isCancelled { model.start(proAccess: aiProAccess) }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                model.setBackground(phase == .background)
            }
            .onChange(of: model.loadError) { _, error in
                if error != nil { chrome.show() }
            }
            .onChange(of: model.hasVisibleDecodeFailure) { _, failed in
                if failed { chrome.show() }
            }
            .onChange(of: model.sessionNotice) { _, notice in
                if notice != nil { pendingBookmark = nil }
            }
    }

    private var observedReader: some View {
        lifecycleReader
            .onChange(of: canAdjustBrightness) { _, enabled in
                if !enabled { brightnessPercent = nil }
            }
            .onChange(of: ReaderPowerPolicy.shared.assessment) { previous, current in
                if previous.reduced != current.reduced || previous.critical != current.critical {
                    model.panelPowerDidChange()
                }
            }
            .onChange(of: autoScrollSuspended, initial: true) { _, suspended in
                model.autoScroll.setSuspended(suspended)
            }
            .onChange(of: settings.value.autoScroll.pointsPerSecond) { _, speed in
                model.autoScroll.setSpeed(speed)
            }
            .onDisappear { model.close() }
    }

    @ViewBuilder
    private func heatOverlay(_ palette: ReaderPalette) -> some View {
        if model.panelInferenceDeferredForHeat {
            ReaderStatusFooter(
                text: String(localized: "기기가 식을 때까지 새 컷을 찾지 않아요."),
                palette: palette, backed: true
            )
            .padding(.top, ReadingSpacing.tight)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var metadataBackground: some View {
        if let bookID = model.bookmarkBookID {
            Color.clear.readerBookmarks(library: library, bookID: bookID, publish: updateBookmarks)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            if let book = library.publicGrid.rows.first(where: { $0.id == bookID })?.book
                ?? library.vaultCatalog.first(where: { $0.id == bookID })?.book {
                Color.clear.readerEndOfBookDetails(book) { model.go(to: 0) }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }

    private func handleSheetDismiss() {
        sheetVisible = false
        keyFocusRevision += 1
        if opensFullSettings {
            opensFullSettings = false
            sheet = .settings
        }
    }

    private var sessionNoticePresented: Binding<Bool> {
        Binding(
            get: { model.sessionNotice != nil && sheet == nil && !sheetVisible },
            set: { if !$0 { model.sessionNotice = nil } }
        )
    }

    @ViewBuilder
    private func sheetContent(_ presentation: Sheet) -> some View {
        Group {
            switch presentation {
            case .bookmarks:
                if let bookID = model.bookmarkBookID {
                    BookmarkList(library: library, bookID: bookID) { bookmark in
                        sheet = nil
                        model.rememberJump(to: bookmark.pageIndex)
                        model.go(to: bookmark.pageIndex)
                    } remove: { model.deleteBookmark($0) }
                    .navigationTitle("책갈피")
                    .readerSheetChrome { sheet = nil }
                }
            case .settings:
                ComicSettingsForm(store: settings)
                    .navigationTitle("보기 설정")
                    .readerSheetChrome { sheet = nil }
            case .quickSettings:
                ReaderQuickSettingsSheet(
                    settings: Binding(get: { settings.value }, set: { settings.value = $0 }),
                    mode: .comic, onOpenAllSettings: {
                        opensFullSettings = true
                        sheet = nil
                    }, onInteraction: { chrome.noteInteraction() }
                )
            case .goTo:
                ReaderGoToSheet(kinds: [.page(total: model.pageCount)], onCancel: { sheet = nil }) { target in
                    guard case let .index(page) = target else { return }
                    sheet = nil
                    chrome.noteInteraction()
                    model.jump(toPage: page)
                }
            }
        }
        .onAppear { sheetVisible = true }
    }

    private var commandHandler: ReaderCommandHandler {
        ReaderCommandHandler(
            turn: { step in readerInputEnabled && advance(step) },
            toggleAutoScroll: {
                guard model.layout == .vertical, readerInputEnabled else { return false }
                if model.autoScroll.isActive {
                    model.autoScroll.stop()
                    return true
                }
                guard !autoScrollSuspended, model.canStartAutoScroll, !ReaderPowerPolicy.shared.critical,
                      pro.allows(.smoothAutoScroll) else { return false }
                model.startAutoScroll(pointsPerSecond: settings.value.autoScroll.pointsPerSecond)
                return true
            },
            toggleTTS: { false },
            addBookmark: {
                let intent = ReaderBookmarkIntent(position: bookmarkPosition, bookmarks: bookmarks)
                guard !intent.isRemoval else { return false }
                return toggleBookmark(intent)
            },
            rightToLeft: { (model.layout ?? settings.value.comic.readingDirection) == .rightToLeft },
            status: {
                ReaderCommandStatusInputs(
                    title: model.title,
                    progress: model.pageCount > 0 ? Double(model.currentPage + 1) / Double(model.pageCount) : nil,
                    isSecretVault: model.bookmarkBookID.map { library.treatsAsSecretVault(bookID: $0) } ?? false,
                    isSpeaking: false, isSpeechActive: false, isAutoScrolling: model.autoScroll.isActive
                )
            }
        )
    }

    private var readerObstructed: Bool {
        chrome.isMoreMenuPresented || hasOtherPresentation
    }

    private var hasOtherPresentation: Bool {
        sheet != nil || sheetVisible || model.sessionNotice != nil || upgrade != nil
    }

    private var readerInputEnabled: Bool {
        !readerObstructed && !isScrubbing && model.canNavigate
    }

    private var keyboardShortcuts: ReaderKeyboardShortcuts {
        guard readerInputEnabled else { return .init() }
        return ReaderKeyboardShortcuts(
            toggleBookmark: canToggleBookmark ? {
                _ = toggleBookmark(ReaderBookmarkIntent(position: bookmarkPosition, bookmarks: bookmarks))
            } : nil,
            openNavigation: model.bookmarkBookID != nil ? {
                noteQuickAction()
                sheet = .bookmarks
            } : nil,
            dismissOverlay: chrome.isVisible && !chrome.isPinned ? { chrome.hide() } : nil
        )
    }

    private var canAdjustBrightness: Bool {
        settings.value.comfort.edgeBrightnessSwipeEnabled && readerInputEnabled
            && !model.isPanLocked && !model.autoScroll.isActive
    }

    private var autoScrollSuspended: Bool {
        chrome.isMoreMenuPresented || autoScrollStartBlocked
    }

    private var autoScrollStartBlocked: Bool {
        scenePhase != .active || hasOtherPresentation || isScrubbing || !model.canNavigate
            || model.isPanLocked || model.hasVisibleDecodeFailure
    }

    private var chromeBlocked: Bool {
        readerObstructed || model.isLoading || model.loadError != nil || isScrubbing
            || model.hasVisibleDecodeFailure
    }

    private func reader(
        _ palette: ReaderPalette, comic: ViewerSettings.Comic, behavior: ViewerSettings.ReaderBehavior
    ) -> some View {
        ZStack {
            content(palette, comic: comic)
                .overlay { ReaderComfortOverlay(comfort: settings.value.comfort) }
                .readerKeyCommands(
                    enabled: readerInputEnabled, focusRevision: keyFocusRevision,
                    direction: model.layout ?? comic.readingDirection
                ) { step in advance(step) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: [.top, .bottom])
            chromeLayer(
                palette, direction: model.layout ?? comic.readingDirection,
                showsStatusFooter: behavior.showStatusFooter && model.pageCount > 0
            )
        }
        .overlay(alignment: .top) {
            if canAdjustBrightness, let brightnessPercent {
                let percent = (Double(abs(brightnessPercent)) / 100).formatted(.percent)
                let isExtraDim = settings.value.comfort.extraDimOpacity > 0
                ReaderFloatingMetricHUD(
                    systemImage: isExtraDim ? "moon" : "sun.max",
                    label: isExtraDim ? String(localized: "야간 어둡게 \(percent)") : percent
                )
                .padding(ReadingSpacing.gutter)
                .transition(FluidMotion.materialize(anchor: .top, reduceMotion: reduceMotion))
            }
        }
        .animation(FluidMotion.motion(FluidMotion.snappy, reduceMotion: reduceMotion), value: brightnessPercent != nil)
        .overlay(alignment: .bottom) {
            if model.autoScroll.isActive {
                SmoothAutoScrollControlBar(controller: model.autoScroll, palette: palette) { speed in
                    settings.value.autoScroll.pointsPerSecond = speed
                }
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.bottom, ReadingSpacing.compact)
            }
        }
        .overlay { ReaderToastOverlay(controller: toast) }
        .background(palette.background.ignoresSafeArea())
        .tint(palette.accent)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    private func chromeLayer(
        _ palette: ReaderPalette, direction: ComicReadingDirection, showsStatusFooter: Bool
    ) -> some View {
        let showsTopBar = chrome.isVisible && !model.autoScroll.isActive
        return ComicPositionChrome(
            model: model, palette: palette, direction: direction, visible: showsTopBar,
            showsStatusFooter: showsStatusFooter && !model.autoScroll.isActive,
            showsJumpReturn: settings.value.comfort.showsJumpReturn && !isScrubbing,
            onTapPosition: { sheet = .goTo },
            onSelectHistory: { index in
                chrome.noteInteraction()
                model.selectJumpHistory(index)
            },
            onClearHistory: {
                chrome.noteInteraction()
                model.clearJumpHistory()
            },
            go: go,
            returnFromJump: { [chrome] in
                chrome.noteInteraction()
                model.returnFromJump()
            },
            scrubbingChanged: { isScrubbing = $0 }
        )
            .overlay(alignment: .top) {
                VStack(alignment: .trailing, spacing: 0) {
                    topBar(palette).readerTopBarVisibility(showsTopBar)
                    if showsTopBar { bookmarkCorner(palette, showsUnmarkedIcon: true) }
                }
                .overlay(alignment: .topTrailing) {
                    if !showsTopBar { bookmarkCorner(palette, showsUnmarkedIcon: false) }
                }
            }
    }

    private func topBar(_ palette: ReaderPalette) -> some View {
        ReaderTopBar(title: model.title, palette: palette, close: {
            model.close()
            dismiss()
        }) {
            if model.bookmarkBookID != nil && !settings.value.comfort.showsCornerBookmark && horizontalSizeClass != .compact {
                bookmarkToggle
            }
            Button {
                noteQuickAction()
                sheet = .quickSettings
            } label: {
                ReaderTopBarIcon(title: "보기 설정", systemImage: "slider.horizontal.3")
            }
            .accessibilityHint("읽기 동작, 넘기는 방향, 쪽 맞춤, 테마를 바꿔요.")
            ReaderMoreMenu(palette: palette, chrome: chrome, actions: moreMenuActions)
        }
    }

    private var bookmarkToggle: ReaderBookmarkToggle {
        ReaderBookmarkToggle(position: bookmarkPosition, bookmarks: bookmarks, isEnabled: canToggleBookmark) {
            toggleBookmark($0)
        }
    }

    private var bookmarkPosition: UInt64 { UInt64(clamping: model.currentPage) }

    private var canToggleBookmark: Bool {
        !hasOtherPresentation && !isScrubbing && model.canNavigate
            && library.canWrite && model.bookmarkBookID != nil && pendingBookmark == nil
    }

    private func bookmarkCorner(_ palette: ReaderPalette, showsUnmarkedIcon: Bool) -> some View {
        let intent = ReaderBookmarkIntent(position: bookmarkPosition, bookmarks: bookmarks)
        return ReaderBookmarkCornerTarget(
            isEnabled: settings.value.comfort.showsCornerBookmark && model.bookmarkBookID != nil
                && !model.autoScroll.isActive && readerInputEnabled,
            isBookmarked: intent.isRemoval, showsUnmarkedIcon: showsUnmarkedIcon, accentColor: palette.accent
        ) {
            toggleBookmark(intent)
        }
        .disabled(!canToggleBookmark)
    }

    @discardableResult
    private func toggleBookmark(_ intent: ReaderBookmarkIntent) -> Bool {
        guard canToggleBookmark, !chrome.isMoreMenuPresented,
              let action = intent.revalidated(currentPosition: bookmarkPosition, bookmarks: bookmarks) else { return false }
        pendingBookmark = action
        chrome.noteInteraction()
        switch action {
        case .add: model.addBookmark()
        case let .remove(bookmarkID): model.deleteBookmark(bookmarkID)
        }
        return true
    }

    private func updateBookmarks(_ values: [Bookmark]) {
        bookmarks = values
        guard let pendingBookmark else { return }
        switch pendingBookmark {
        case let .add(position):
            guard values.contains(where: { $0.byteOffset == position }) else { return }
            if !voiceOverEnabled {
                toast.show(String(localized: "책갈피 추가됨"), systemImage: "bookmark.fill")
            }
        case let .remove(id):
            guard !values.contains(where: { $0.id == id }) else { return }
            toast.show(String(localized: "책갈피 삭제됨"), systemImage: "bookmark")
        }
        self.pendingBookmark = nil
        ReaderHaptics.play(.bookmarkToggled, enabled: settings.value.comfort.hapticsEnabled)
    }

    private func noteQuickAction() {
        chrome.noteInteraction()
        ReaderHaptics.play(.quickAction, enabled: settings.value.comfort.hapticsEnabled)
    }

    private var moreMenuActions: [ReaderMenuAction] {
        var actions: [ReaderMenuAction] = []
        if model.bookmarkBookID != nil {
            if !settings.value.comfort.showsCornerBookmark && horizontalSizeClass == .compact {
                actions.append(bookmarkToggle.menuAction)
            }
            actions.append(ReaderMenuAction(
                title: String(localized: "책갈피 목록"), systemImage: "list.bullet",
                hint: String(localized: "저장한 책갈피를 보고 그 쪽으로 이동해요.")
            ) {
                noteQuickAction()
                sheet = .bookmarks
            })
        }
        if model.layout != .vertical {
            actions.append(ComicPanelZoomAction(model: model, pro: aiPro, interacted: noteQuickAction).menuAction)
        }
        actions.append(superResolutionAction)
        if model.layout == .vertical {
            actions.append(ReaderMenuAction(
                title: String(localized: "자동 스크롤 시작"), systemImage: "arrow.down.to.line",
                isEnabled: !autoScrollStartBlocked && model.canStartAutoScroll && !ReaderPowerPolicy.shared.critical
            ) {
                chrome.noteInteraction()
                guard !model.autoScroll.isActive, !autoScrollSuspended, model.canStartAutoScroll,
                      !ReaderPowerPolicy.shared.critical else { return }
                pro.run(.smoothAutoScroll) {
                    ReaderHaptics.play(.quickAction, enabled: settings.value.comfort.hapticsEnabled)
                    model.autoScroll.setSuspended(false)
                    model.startAutoScroll(pointsPerSecond: settings.value.autoScroll.pointsPerSecond)
                }
            })
        }
        return actions
    }

    private var superResolutionAction: ReaderMenuAction {
        let preferences = AIPreferencesStore.shared
        let enable = !model.isSuperResolutionEnabled
        return ReaderMenuAction(
            title: enable ? String(localized: "AI 선명화 켜기") : String(localized: "AI 선명화 끄기"),
            systemImage: "sparkles", isLocked: enable && aiPro.isLocked(.onDeviceAI)
        ) {
            noteQuickAction()
            guard enable else {
                preferences.value.superResolutionEnabled = false
                return
            }
            guard !model.isSuperResolutionEnabled else { return }
            aiPro.run(.onDeviceAI) { preferences.value.superResolutionEnabled = true }
        }
    }

    private func go(_ page: Int) {
        chrome.noteInteraction()
        let slides = settings.value.reader.pageTransition == .slide && !reduceMotion
            && model.slotDistance(to: page) == 1
        withAnimation(slides ? FluidMotion.snappy : nil) { model.go(to: page) }
    }

    private func advance(_ step: Int) -> Bool {
        if model.stepPanel(forward: step > 0) {
            chrome.noteInteraction()
            return true
        }
        guard let target = model.page(atOffset: step) else {
            model.clearPanelFocus()
            return false
        }
        model.notePageTurn()
        go(target)
        return true
    }

    private func toggleChrome() {
        guard readerInputEnabled else { return }
        chrome.toggle()
    }

    private func handleTap(
        _ location: CGPoint, viewport: CGSize, direction: ComicReadingDirection, allowsPageTurn: Bool
    ) {
        guard readerInputEnabled else { return }
        let behavior = settings.value.reader
        let reversed = (direction == .rightToLeft) != behavior.reverseTapZones
        let zone = ReaderTapZone.classify(location, in: viewport, reversed: reversed, layout: behavior.tapZoneLayout)
        switch zone {
        case .toggleChrome:
            toggleChrome()
        case .previous, .next:
            guard allowsPageTurn else { return }
            _ = advance(zone == .next ? 1 : -1)
        }
    }

    @ViewBuilder
    private func content(_ palette: ReaderPalette, comic: ViewerSettings.Comic) -> some View {
        if let error = model.loadError {
            VStack(spacing: ReadingSpacing.item) {
                EmptyState(title: "만화를 열 수 없어요", message: LocalizedStringKey(error), systemImage: "photo.on.rectangle.angled")
                Button("다시 시도", action: model.retry)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityHint("만화 파일을 다시 열어요.")
            }
            .foregroundStyle(palette.text)
            .padding(ReadingSpacing.gutter)
            .frame(maxHeight: .infinity)
        } else if model.pageCount == 0 {
            ProgressView("만화를 여는 중…")
                .foregroundStyle(palette.text)
                .frame(maxHeight: .infinity)
        } else {
            GeometryReader { proxy in
                ZStack {
                    if let layout = model.layout {
                        ComicPager(
                            model: model, viewport: proxy.size, direction: layout, fitMode: comic.fitMode,
                            revision: model.pagerRevision, brightness: ComicBrightnessAttachment(
                                enabled: canAdjustBrightness,
                                extraDimOpacity: Binding(
                                    get: { settings.value.comfort.extraDimOpacity },
                                    set: { settings.value.comfort.extraDimOpacity = $0 }
                                ),
                                onPercentChange: { brightnessPercent = $0 }
                            ),
                            go: go, toggleChrome: toggleChrome,
                            tapped: { location, allowsPageTurn in
                                handleTap(location, viewport: proxy.size, direction: layout, allowsPageTurn: allowsPageTurn)
                            }
                        )
                        .id(model.pagerRevision)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .onChange(
                    of: Viewport(size: proxy.size, scale: displayScale, comic: comic, allowsSpreads: pro.allows(.twoPageSpread)),
                    initial: true
                ) { _, viewport in
                    model.updateViewport(viewport.size, scale: viewport.scale, comic: viewport.comic, allowsSpreads: viewport.allowsSpreads)
                }
            }
            .clipped()
        }
    }
}

@MainActor
private struct ComicPositionChrome: View {
    let model: ComicViewerViewModel
    let palette: ReaderPalette
    let direction: ComicReadingDirection
    let visible: Bool
    let showsStatusFooter: Bool
    let showsJumpReturn: Bool
    let onTapPosition: () -> Void
    let onSelectHistory: (Int) -> Void
    let onClearHistory: () -> Void
    let go: (Int) -> Void
    let returnFromJump: () -> Void
    let scrubbingChanged: (Bool) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay(alignment: .bottom) {
                if visible, model.pageCount > 0, model.slotCount > 0 {
                    PageReaderScrubberControls(
                        page: model.currentSlot, pageCount: model.slotCount, enabled: model.canNavigate,
                        rightToLeft: direction == .rightToLeft, palette: palette,
                        go: { slot in
                            let page = model.anchorPage(forSlot: slot)
                            model.rememberJump(to: page)
                            go(page)
                        },
                        step: { slot in
                            let page = model.anchorPage(forSlot: slot)
                            model.notePageTurn()
                            go(page)
                        },
                        scrubbingChanged: scrubbingChanged,
                        span: { slot in model.pageSpan(forSlot: slot) },
                        onTapPosition: onTapPosition
                    )
                    .padding(.vertical, ReadingSpacing.tight)
                    .readerHUDSurface(palette, edge: .bottom)
                    .readerJumpReturn(
                        model.jumpReturnDirection, enabled: showsJumpReturn, palette: palette,
                        historyLabels: model.jumpReturn.pageHistoryLabels, onSelectHistory: onSelectHistory,
                        onClearHistory: onClearHistory, action: returnFromJump
                    )
                    .onDisappear { scrubbingChanged(false) }
                    .transition(FluidMotion.edgeTransition(.bottom, reduceMotion: reduceMotion))
                } else if !visible, showsStatusFooter {
                    statusFooter.transition(.opacity)
                }
            }
    }

    private var statusFooter: some View {
        GeometryReader { proxy in
            let safeBottom = proxy.safeAreaInsets.bottom
            ReaderStatusFooter(text: model.statusFooterText, palette: palette, backed: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .offset(
                    y: safeBottom - ReaderStatusFooter.bottomGap(
                        safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize
                    )
                )
        }
        .allowsHitTesting(false)
    }
}

@MainActor
private struct ComicPager: View {
    let model: ComicViewerViewModel
    let viewport: CGSize
    let direction: ComicReadingDirection
    let fitMode: ComicFitMode
    let revision: Int
    let brightness: ComicBrightnessAttachment
    let go: (Int) -> Void
    let toggleChrome: () -> Void
    let tapped: (CGPoint, Bool) -> Void
    @State private var zoomedPages: Set<Int> = []

    static let scrollSpace = "comicScroll"

    var body: some View {
        let position = Binding<Int?>(get: { model.scrollID }, set: { model.didReportPosition($0) })
        switch direction {
        case .vertical:
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(0..<model.pageCount, id: \.self) { index in screen(index, pages: [index], paged: false) }
                }
                .scrollTargetLayout()
                .frame(width: viewport.width)
                .frame(minHeight: viewport.height, alignment: .top)
                .background { verticalBlankArea }
                .background { SmoothAutoScrollAttachment(controller: model.autoScroll) }
                .background { brightness }
            }
            .coordinateSpace(.named(Self.scrollSpace))
            .scrollPosition(id: position, anchor: .top)
            .scrollDisabled(model.isPanLocked)
        case .leftToRight, .rightToLeft:
            let slots = model.plan.slots
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        if direction == .rightToLeft {
                            horizontalScreens(slots.reversed())
                        } else {
                            horizontalScreens(slots)
                        }
                    }
                    .scrollTargetLayout()
                    .background { brightness }
                }
                .coordinateSpace(.named(Self.scrollSpace))
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: position)
                .scrollIndicators(.hidden)
                .scrollDisabled(model.isPanLocked)
                .onChange(of: model.scrollRequest) { _, request in
                    guard let request, model.isActive(request) else { return }
                    proxy.scrollTo(request.anchor, anchor: .leading)
                }
            }
        }
    }

    private func horizontalScreens<Slots: RandomAccessCollection>(_ slots: Slots) -> some View
    where Slots.Element == ComicSpreadSlot {
        ForEach(slots, id: \.anchorPage) { slot in
            screen(slot.anchorPage, pages: slot.pages, paged: true)
        }
    }

    private var verticalBlankArea: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(Self.taps(doubleTap: {}, singleTap: { tapped($0, allowsPageTurn) }))
            .accessibilityHidden(true)
    }

    private var allowsPageTurn: Bool {
        !model.containsVisiblePage(in: zoomedPages)
    }

    static func taps(doubleTap: @escaping () -> Void, singleTap: @escaping (CGPoint) -> Void) -> some Gesture {
        TapGesture(count: 2)
            .exclusively(before: SpatialTapGesture(coordinateSpace: NamedCoordinateSpace.named(scrollSpace)))
            .onEnded { result in
                switch result {
                case .first: doubleTap()
                case let .second(tap): singleTap(tap.location)
                }
            }
    }

    private func screen(_ index: Int, pages: [Int], paged: Bool) -> some View {
        let finalPage = model.pageCount - 1
        let tracksFinalPage = pages.contains(finalPage)
        return ComicPageView(
            index: index,
            items: pages.map {
                ComicPageItem(index: $0, image: model.displayImage(at: $0), pixelSize: model.displayPixelSize(at: $0))
            },
            viewport: viewport, fitMode: fitMode, paged: paged, isCurrent: index == model.currentUnit,
            startsAtTrailing: direction == .rightToLeft,
            trackedPage: tracksFinalPage ? finalPage : nil,
            trackedPageFrame: { [revision] frame in
                model.finalPageFrame(frame, screenPages: pages, revision: revision)
            },
            lockChanged: { model.setPanLocked($0, page: index) },
            edgeSwipe: { towardLeft in
                if let target = model.page(towardLeft: towardLeft, direction: direction) {
                    model.notePageTurn()
                    go(target)
                }
            },
            toggleChrome: toggleChrome,
            tapped: { location, unzoomed in tapped(location, unzoomed && allowsPageTurn) },
            panelZoom: paged ? model.panelZoomRect(forScreen: index) : nil,
            clearPanelFocus: { model.clearPanelFocus() },
            zoomChanged: { zoomed in
                guard zoomed != zoomedPages.contains(index) else { return }
                if zoomed { zoomedPages.insert(index) } else { zoomedPages.remove(index) }
            }
        )
        .background {
            PageFrameProbe(index: index, viewport: viewport) { [revision] index, frame in
                model.pageFrame(index, frame: frame, revision: revision)
            }
        }
        .onDisappear { [revision] in model.pageFrame(index, frame: nil, revision: revision) }
    }
}

@MainActor
private struct ComicBrightnessAttachment: UIViewRepresentable {
    let enabled: Bool
    let extraDimOpacity: Binding<Double>
    let onPercentChange: (Int?) -> Void

    func makeUIView(context: Context) -> Probe { Probe(configuration: self) }
    func updateUIView(_ view: Probe, context: Context) { view.update(self) }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.disconnect() }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        private var configuration: ComicBrightnessAttachment
        private var session: (screen: UIScreen, brightness: Double, extraDim: Double)?
        private lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(adjustBrightness(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.isEnabled = configuration.enabled
            return pan
        }()

        init(configuration: ComicBrightnessAttachment) {
            self.configuration = configuration
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            var ancestor = window == nil ? nil : superview
            while let candidate = ancestor, !(candidate is UIScrollView) { ancestor = candidate.superview }
            guard pan.view !== ancestor else { return }
            disconnect()
            ancestor?.addGestureRecognizer(pan)
        }

        func update(_ configuration: ComicBrightnessAttachment) {
            self.configuration = configuration
            if !configuration.enabled { session = nil }
            pan.isEnabled = configuration.enabled
        }

        func disconnect() {
            session = nil
            pan.view?.removeGestureRecognizer(pan)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let surface = pan.view, let screen = surface.window?.windowScene?.screen else { return false }
            let translation = pan.translation(in: surface)
            let velocity = pan.velocity(in: surface)
            let startX = pan.location(in: surface).x - translation.x - surface.bounds.minX
            guard abs(velocity.y) > abs(velocity.x),
                  EdgeSwipeBrightnessMath.isInLeftEdgeZone(x: Double(startX), width: Double(surface.bounds.width)) else {
                return false
            }
            session = (screen, Double(screen.brightness), configuration.extraDimOpacity.wrappedValue)
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer === (pan.view as? UIScrollView)?.panGestureRecognizer
        }

        @objc private func adjustBrightness(_ gesture: UIPanGestureRecognizer) {
            guard let session, let surface = gesture.view else { return }
            switch gesture.state {
            case .began, .changed:
                let result = EdgeSwipeBrightnessMath.adjustedBrightness(
                    startBrightness: session.brightness, startExtraDim: session.extraDim,
                    verticalDelta: Double(gesture.translation(in: surface).y), containerHeight: Double(surface.bounds.height)
                )
                if session.screen.brightness != CGFloat(result.brightness) {
                    session.screen.brightness = CGFloat(result.brightness)
                }
                if configuration.extraDimOpacity.wrappedValue != result.extraDim {
                    configuration.extraDimOpacity.wrappedValue = result.extraDim
                }
                configuration.onPercentChange(result.displayPercent)
            case .ended, .cancelled, .failed:
                self.session = nil
                configuration.onPercentChange(nil)
            default:
                break
            }
        }
    }
}

private struct ComicPageItem {
    let index: Int
    let image: ComicPageImage?
    let pixelSize: CGSize?
}

// iOS 17 lazy-stack appearance callbacks also fire for off-screen overscan.
@MainActor
private struct PageFrameProbe: View {
    let index: Int
    let viewport: CGSize
    let report: (Int, CGRect?) -> Void

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .named(ComicPager.scrollSpace))
            let visible = frame.maxX > 0.5 && frame.minX < viewport.width - 0.5
                && frame.maxY > 0.5 && frame.minY < viewport.height - 0.5
            let measured: CGRect? = visible
                ? CGRect(x: frame.minX.rounded(), y: frame.minY.rounded(),
                         width: frame.width.rounded(), height: frame.height.rounded())
                : nil
            Color.clear
                .onChange(of: measured, initial: true) { _, value in report(index, value) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
private struct ComicPageView: View {
    let index: Int
    let items: [ComicPageItem]
    let viewport: CGSize
    let fitMode: ComicFitMode
    let paged: Bool
    let isCurrent: Bool
    let startsAtTrailing: Bool
    let trackedPage: Int?
    let trackedPageFrame: (CGRect?) -> Void
    let lockChanged: (Bool) -> Void
    let edgeSwipe: (Bool) -> Void
    let toggleChrome: () -> Void
    let tapped: (CGPoint, Bool) -> Void
    let panelZoom: AIRect?
    let clearPanelFocus: () -> Void
    let zoomChanged: (Bool) -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    @State private var offset: CGSize?
    @State private var dragStart: CGSize?
    @State private var overshoot: CGSize = .zero
    @State private var settledEdgeOvershoot: CGFloat?
    @GestureState private var panActive = false
    @GestureState private var pinchActive = false

    private static let maxZoom: CGFloat = 4
    private static let doubleTapZoom: CGFloat = 2.5
    private static let edgeTurnDistance: CGFloat = 60
    private var isZoomed: Bool { isReady && zoom > 1.01 }

    var body: some View {
        let base = baseSize
        let frame = paged ? viewport : base
        let content = CGSize(width: base.width * zoom, height: base.height * zoom)
        let ready = isReady
        let pannable = ready && (content.width > frame.width + 0.5 || content.height > frame.height + 0.5)
        positionedPage(content: content, frame: frame, ready: ready)
        .frame(width: frame.width, height: frame.height)
        .comicPanelZoom(ready ? panelZoom : nil, imageFrame: panelImageFrame(content: content, frame: frame), viewport: frame)
        .clipped()
        .contentShape(Rectangle())
        .gesture(pan(content: content, frame: frame), including: pannable ? .all : .subviews)
        .simultaneousGesture(pinchAndTaps(base: base, frame: frame))
        .accessibilityElement(children: .combine)
        .accessibilityActions {
            Button("읽기 메뉴 보기 또는 숨기기", action: toggleChrome)
            if ready {
                Button(isZoomed ? "원래 크기로 보기" : "확대하기") {
                    toggleZoom(base: base, frame: frame)
                }
            }
        }
        .onAppear { zoomChanged(isZoomed) }
        .onDisappear { zoomChanged(false) }
        .onChange(of: isZoomed) { _, value in zoomChanged(value) }
        .onChange(of: ready) { _, ready in
            if !ready { resetZoom() }
        }
        .onChange(of: pannable, initial: true) { _, value in
            if isCurrent { lockChanged(value) }
        }
        .onChange(of: isCurrent) { _, current in
            if current {
                lockChanged(pannable)
            } else {
                resetZoom()
            }
        }
        .onChange(of: base) { _, _ in resetZoom() }
        .onChange(of: panelZoom) { _, panel in
            if panel != nil { resetZoom() }
        }
    }

    private func positionedPage(content: CGSize, frame: CGSize, ready: Bool) -> some View {
        let widths = itemWidths(total: content.width)
        return ZStack {
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.index) { position, item in
                    itemView(item)
                        .frame(width: widths[position], height: content.height)
                        .background {
                            if item.index == trackedPage, case .ready? = item.image {
                                GeometryReader { proxy in
                                    let frame = proxy.frame(in: .named(ComicPager.scrollSpace))
                                    Color.clear
                                        .onChange(of: frame, initial: true) { _, value in trackedPageFrame(value) }
                                }
                                .onDisappear { trackedPageFrame(nil) }
                            }
                        }
                }
            }
            .frame(width: content.width, height: content.height)
            .offset(ready ? renderedOffset(content: content, frame: frame) : .zero)
        }
        .onChange(of: panActive) { _, active in
            guard !active, overshoot != .zero || dragStart != nil else { return }
            settledEdgeOvershoot = overshoot.width
            settlePan()
        }
        .onChange(of: pinchActive) { _, active in
            guard !active, isReady, zoom != zoomBase else { return }
            let base = baseSize
            settleZoom(base: base, frame: paged ? viewport : base)
        }
    }

    private func panelImageFrame(content: CGSize, frame: CGSize) -> CGRect {
        let offset = resolvedOffset(content: content, frame: frame)
        return CGRect(
            x: (frame.width - content.width) / 2 + offset.width, y: (frame.height - content.height) / 2 + offset.height,
            width: content.width, height: content.height
        )
    }

    private func pinchAndTaps(base: CGSize, frame: CGSize) -> some Gesture {
        let taps = ComicPager.taps(
            doubleTap: { if isReady { toggleZoom(base: base, frame: frame) } },
            singleTap: { tapped($0, !isZoomed) }
        )
        return magnify(base: base, frame: frame).exclusively(before: taps)
    }

    @ViewBuilder
    private func itemView(_ item: ComicPageItem) -> some View {
        switch item.image {
        case let .ready(page)?:
            Image(uiImage: page.image)
                .resizable()
                .interpolation(.high)
                .accessibilityLabel(Text("\(item.index + 1)쪽"))
                .accessibilityValue(isZoomed ? "확대됨" : "")
        case .failed?, .remoteUnavailable?:
            VStack(spacing: ReadingSpacing.item) {
                Image(systemName: "exclamationmark.triangle")
                    .font(ReadingTypography.symbol)
                    .accessibilityHidden(true)
                Text("\(item.index + 1)쪽을 표시할 수 없어요")
                    .font(ReadingTypography.body)
                Text("이미지가 손상되었거나 너무 커요.")
                    .font(ReadingTypography.label)
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(ReadingSpacing.gutter)
            .accessibilityElement(children: .combine)
        case nil:
            ProgressView()
                .accessibilityLabel(Text("\(item.index + 1)쪽을 불러오는 중이에요"))
        }
    }

    private var isReady: Bool {
        items.contains { item in
            if case .ready? = item.image { return true }
            return false
        }
    }

    private var aspects: [CGFloat]? {
        let known = items.map { item -> CGFloat? in
            guard let size = item.pixelSize, size.width > 0, size.height > 0 else { return nil }
            return size.width / size.height
        }
        let shapes = known.compactMap { $0 }
        guard !shapes.isEmpty else { return nil }
        let fallback = shapes.reduce(0, +) / CGFloat(shapes.count)
        return known.map { $0 ?? fallback }
    }

    private func itemWidths(total: CGFloat) -> [CGFloat] {
        guard let aspects else {
            return Array(repeating: total / CGFloat(max(items.count, 1)), count: items.count)
        }
        let sum = aspects.reduce(0, +)
        return aspects.map { total * $0 / sum }
    }

    private var nativeSize: CGSize? {
        guard let aspects else { return nil }
        let heights = items.compactMap { item -> CGFloat? in
            guard let size = item.pixelSize, size.width > 0, size.height > 0 else { return nil }
            return size.height
        }
        guard let height = heights.max() else { return nil }
        let width = aspects.reduce(0) { $0 + $1 * height }
        return CGSize(width: width / displayScale, height: height / displayScale)
    }

    private var baseSize: CGSize {
        guard let native = nativeSize, viewport.width > 0, viewport.height > 0 else {
            return paged ? viewport : CGSize(width: viewport.width, height: max(viewport.height * 0.8, 1))
        }
        let scale: CGFloat
        switch fitMode {
        case .fitScreen: scale = min(viewport.width / native.width, viewport.height / native.height)
        case .fitWidth: scale = viewport.width / native.width
        case .original: scale = paged ? 1 : min(1, viewport.width / native.width)
        }
        return CGSize(width: max(native.width * scale, 1), height: max(native.height * scale, 1))
    }

    private func limits(content: CGSize, frame: CGSize) -> CGSize {
        CGSize(width: max(0, (content.width - frame.width) / 2), height: max(0, (content.height - frame.height) / 2))
    }

    private func clamp(_ value: CGSize, content: CGSize, frame: CGSize) -> CGSize {
        let limit = limits(content: content, frame: frame)
        return CGSize(
            width: min(max(value.width, -limit.width), limit.width),
            height: min(max(value.height, -limit.height), limit.height)
        )
    }

    private func resolvedOffset(content: CGSize, frame: CGSize) -> CGSize {
        if let offset { return clamp(offset, content: content, frame: frame) }
        let limit = limits(content: content, frame: frame)
        return CGSize(width: startsAtTrailing ? -limit.width : limit.width, height: limit.height)
    }

    private func renderedOffset(content: CGSize, frame: CGSize) -> CGSize {
        let current = resolvedOffset(content: content, frame: frame)
        guard !reduceMotion else { return current }
        return current + CGSize(
            width: CGFloat(FluidMotion.rubberBand(offset: Double(overshoot.width), dimension: Double(frame.width))),
            height: CGFloat(FluidMotion.rubberBand(offset: Double(overshoot.height), dimension: Double(frame.height)))
        )
    }

    private func pan(content: CGSize, frame: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($panActive) { _, active, _ in active = true }
            .onChanged { value in
                let start = dragStart ?? resolvedOffset(content: content, frame: frame)
                let raw = start + value.translation
                let next = clamp(raw, content: content, frame: frame)
                withAnimation(FluidMotion.motion(FluidMotion.interactive, reduceMotion: reduceMotion)) {
                    if dragStart == nil {
                        dragStart = start
                        settledEdgeOvershoot = nil
                    }
                    offset = next
                    overshoot = CGSize(width: raw.width - next.width, height: raw.height - next.height)
                }
            }
            .onEnded { value in endPan(value, content: content, frame: frame) }
    }

    private func endPan(_ value: DragGesture.Value, content: CGSize, frame: CGSize) {
        let velocity = value.velocity
        let edge = settledEdgeOvershoot ?? overshoot.width
        settledEdgeOvershoot = nil
        let current = resolvedOffset(content: content, frame: frame)
        let momentum = reduceMotion ? CGSize.zero : CGSize(
            width: CGFloat(FluidMotion.project(velocity: Double(velocity.width))),
            height: CGFloat(FluidMotion.project(velocity: Double(velocity.height)))
        )
        settlePan(at: clamp(current + momentum, content: content, frame: frame))
        if paged, abs(value.translation.width) > abs(value.translation.height),
           FluidMotion.shouldCommitGesture(
               translation: Double(edge), velocity: Double(velocity.width), threshold: Double(Self.edgeTurnDistance),
               minimumTranslation: 20, decelerationRate: FluidMotion.fastDecelerationRate
           ) {
            edgeSwipe(edge > 0)
        }
    }

    private func settlePan(at target: CGSize? = nil) {
        withAnimation(FluidMotion.motion(FluidMotion.smooth, reduceMotion: reduceMotion)) {
            if let target { offset = target }
            dragStart = nil
            overshoot = .zero
        }
    }

    private func magnify(base: CGSize, frame: CGSize) -> some Gesture {
        MagnifyGesture()
            .updating($pinchActive) { _, active, _ in active = true }
            .onChanged { value in
                guard isReady else { return }
                let raw = max(zoomBase * value.magnification, 1)
                let next = reduceMotion ? min(raw, Self.maxZoom) : CGFloat(FluidMotion.rubberBandClamp(
                    Double(raw), lower: 1, upper: Double(Self.maxZoom), dimension: 1
                ))
                if next > 1.01, panelZoom != nil { clearPanelFocus() }
                rescale(to: next, base: base, frame: frame)
            }
            .onEnded { _ in
                guard isReady else { return }
                settleZoom(base: base, frame: frame)
            }
    }

    private func settleZoom(base: CGSize, frame: CGSize) {
        let animation = FluidMotion.motion(FluidMotion.smooth, reduceMotion: reduceMotion)
        if zoom < 1.01 {
            withAnimation(animation) { resetZoom() }
        } else if zoom > Self.maxZoom {
            withAnimation(animation) { rescale(to: Self.maxZoom, base: base, frame: frame) }
            zoomBase = Self.maxZoom
        } else {
            zoomBase = zoom
        }
    }

    private func toggleZoom(base: CGSize, frame: CGSize) {
        withAnimation(FluidMotion.motion(FluidMotion.smooth, reduceMotion: reduceMotion)) {
            if isZoomed {
                resetZoom()
            } else {
                if panelZoom != nil { clearPanelFocus() }
                rescale(to: Self.doubleTapZoom, base: base, frame: frame)
                zoomBase = zoom
            }
        }
    }

    private func rescale(to next: CGFloat, base: CGSize, frame: CGSize) {
        let content = CGSize(width: base.width * zoom, height: base.height * zoom)
        let current = resolvedOffset(content: content, frame: frame)
        let ratio = next / zoom
        if zoom != next { zoom = next }
        let scaled = CGSize(width: current.width * ratio, height: current.height * ratio)
        if offset != scaled { offset = scaled }
    }

    private func resetZoom() {
        zoom = 1
        zoomBase = 1
        offset = nil
        dragStart = nil
        overshoot = .zero
        settledEdgeOvershoot = nil
    }
}

private func + (lhs: CGSize, rhs: CGSize) -> CGSize {
    CGSize(width: lhs.width + rhs.width, height: lhs.height + rhs.height)
}

@MainActor
private struct ComicSettingsForm: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Form {
            ViewerSettingsFields(store: store, format: .comicArchive)
            Section {
                EmptyView()
            } footer: {
                Text("두 손가락으로 벌려 확대하고, 두 번 탭하면 확대·원래 크기를 바꿀 수 있어요. 확대한 쪽은 끌어서 움직이고, 가장자리에서 더 끌면 다음 쪽으로 넘어가요.")
            }
        }
    }
}

extension ComicReadingDirection {
    var koreanName: String {
        switch self {
        case .leftToRight: return String(localized: "왼쪽에서 오른쪽으로")
        case .rightToLeft: return String(localized: "오른쪽부터 읽기")
        case .vertical: return String(localized: "세로 스크롤 (웹툰)")
        }
    }
}

extension ComicFitMode {
    var koreanName: String {
        switch self {
        case .fitWidth: return String(localized: "폭 맞춤")
        case .fitScreen: return String(localized: "화면 맞춤")
        case .original: return String(localized: "원본 크기")
        }
    }
}
