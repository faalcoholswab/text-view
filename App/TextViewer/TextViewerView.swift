import CoreGraphics
import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI
import TextEngine
import UIKit

@MainActor
struct TextViewerView: View {
    let library: LibrarySession
    let settings: ViewerSettingsStore
    let model: TextViewerViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
    @State private var chrome = ReaderChromeController()
    @State private var viewport = TextViewportHandle()
    @State private var hudHeights = TextReaderHUDHeights()
    @State private var textInteraction = false
    @State private var sheet: Sheet?
    @State private var pendingSearchQuery: String?
    @State private var sheetVisible = false
    @State private var keyboardShown = false
    @State private var goToPages: (total: Int, isExact: Bool)?
    @State private var opensFullSettings = false
    @State private var showsReplacementRules = false
    @State private var bookmarks: [Bookmark] = []
    @State private var pendingBookmark: ReaderBookmarkIntent?
    @StateObject private var toast = ReaderToastController()
    @State private var inlineSearch = ReaderInlineSearchState()
    @State private var paceEstimator = ReadingPaceEstimator(unit: .pages)
    @State private var paceAnchor: (page: Int, time: ContinuousClock.Instant)?
    @State private var samplingPageTurn = false
    @GestureState private var pinching = false
    @State private var pinchBaseSize: Double?
    @State private var pendingTap: (point: CGPoint, task: Task<Void, Never>)?
    @State private var keyFocusRevision = 0
    @State private var scrubbing = false
    @State private var annotations = ReaderAnnotations()
    @State private var autoScrollCarryFrom: Int?
    @State private var rsvpSession: RSVPSession?
    @State private var showsTranslation = false
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true) }

    private enum Sheet: String, Identifiable {
        case navigation, quickSettings, settings, search, ttsPronunciation, goTo
        var id: String { rawValue }
    }

    private struct RSVPSession: Identifiable {
        let id = UUID()
        let text: String
        let offset: Int
        let document: TextViewerDocument
    }

    private var isMissingPremiumVoiceAlert: Bool {
        guard let notice = model.notice, let premiumNotice = model.speech.missingPremiumVoiceNotice else { return false }
        return notice == premiumNotice
    }

    private var hasPresentation: Bool {
        chrome.isMoreMenuPresented || hasOtherPresentation
    }
    private var hasOtherPresentation: Bool {
        sheet != nil || sheetVisible || rsvpSession != nil || model.notice != nil || annotations.hasPresentation
            || showsTranslation || upgrade != nil
    }
    private var chromeBlocked: Bool {
        hasPresentation || model.loadError != nil || scrubbing || textInteraction
            || voiceOverEnabled || scenePhase != .active
    }
    private var footerEnabled: Bool {
        settings.value.reader.showStatusFooter && !model.anchors.isEmpty && model.loadError == nil
    }
    private var verticalWriting: Bool { settings.value.text.writingDirection == .vertical }
    private var pagedReading: Bool { TextReaderSettingsObservers.readingMode(settings.value) == .paged }
    private var chapters: [TextChapter] {
        if case let .ready(chapters) = model.contents { return chapters }
        return []
    }
    private var brightnessSwipeEnabled: Bool {
        settings.value.comfort.edgeBrightnessSwipeEnabled && !hasPresentation && !scrubbing && !textInteraction
    }
    private var showsAutoScroll: Bool { !pagedReading || verticalWriting }
    private var autoScrollSuspended: Bool {
        chrome.isMoreMenuPresented || autoScrollStartBlocked
    }
    private var autoScrollStartBlocked: Bool {
        scenePhase != .active || hasOtherPresentation || scrubbing || textInteraction || model.speech.isActive
    }
    private var hasAutoScroll: Bool { model.autoScroll.isActive || autoScrollCarryFrom != nil }
    private var hasAutoScrollTarget: Bool {
        model.autoScroll.isAttached && viewport.autoScrollView === viewport.view
            && viewport.autoScrollID == model.autoScroll.attachmentID
    }

    init(model: TextViewerViewModel, library: LibrarySession, settings: ViewerSettingsStore) {
        self.model = model
        self.library = library
        self.settings = settings
    }

    var body: some View {
        let palette = settings.value.palette
        configuredReader(palette)
            .readerEndOfBookDetails(model.selection.book) { model.jump(to: 0, remembersOrigin: false) }
            .sheet(item: $sheet, onDismiss: dismissSheet) { presentation in
                sheetContent(presentation)
                    .onAppear { sheetVisible = true }
            }
            .fullScreenCover(item: $rsvpSession, onDismiss: { keyFocusRevision += 1 }) { session in
                RSVPReaderOverlay(
                    text: session.text, startingUTF16Offset: session.offset, palette: palette,
                    settings: Binding(get: { settings.value.rsvp }, set: { settings.value.rsvp = $0 })
                ) { exitOffset in
                    model.commitRSVPExit(utf16Offset: exitOffset, in: session.document)
                }
            }
            .alert(
                isMissingPremiumVoiceAlert ? LocalizedStringKey("프리미엄 음성 필요") : LocalizedStringKey("읽기 기록"),
                isPresented: Binding(
                get: { model.notice != nil && sheet == nil && !showsTranslation },
                set: {
                    if !$0 {
                        model.notice = nil
                        model.speech.clearMissingPremiumVoiceNotice()
                    }
                }
            )) {
                if isMissingPremiumVoiceAlert,
                   let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("iOS 설정 열기") {
                        model.speech.clearMissingPremiumVoiceNotice()
                        openURL(url)
                    }
                }
                Button("확인", role: .cancel) {
                    model.speech.clearMissingPremiumVoiceNotice()
                }
            } message: {
                Text(model.notice ?? "")
            }
            .obstructsReading(when: hasPresentation)
            .readerInputs(commandHandler, settings: settings)
            .bookTranslation(isPresented: $showsTranslation) { .text(model) }
            .onChange(of: showsTranslation) { wasPresented, isPresented in
                if wasPresented && !isPresented { keyFocusRevision += 1 }
            }
            .proUpgradeSheet($upgrade)
            .onChange(of: upgrade) { previous, current in
                if previous != nil && current == nil { keyFocusRevision += 1 }
            }
    }

    private func styledReader(_ palette: ReaderPalette) -> some View {
        readerSurface(palette)
            .readerKeyboardShortcuts(keyboardShortcuts, avoidsKeyboard: !pagedReading)
            .background(palette.background.ignoresSafeArea())
            .tint(palette.accent)
            .preferredColorScheme(palette.isDark ? .dark : .light)
            .readerChrome(chrome, autoHide: settings.value.reader.autoHideChrome, blocked: chromeBlocked)
            .readerKeepsScreenAwake(
                settings.value.reader.keepScreenAwake,
                duringSpeech: model.speech.isSpeaking && settings.value.reader.speechKeepsScreenAwake
            )
            .readerBookmarks(library: library, bookID: model.selection.id, publish: updateBookmarks)
            .readerAnnotationActions(annotations, book: model.selection.book, library: library)
            .opensReaderAnnotation(bookID: model.selection.id, when: model.canNavigate, jump: jumpToAnnotation)
            .task {
                if !Task.isCancelled {
                    model.start(
                        mode: TextReaderSettingsObservers.readingMode(settings.value),
                        lineBreakMode: settings.value.text.lineBreakMode,
                        cleanup: TextReaderCleanup(settings.value.textCleanup),
                        detectsChapters: settings.value.text.autoDetectTextChapters,
                        vertical: verticalWriting
                    )
                }
            }
            .modifier(TextReaderSettingsObservers(settings: settings, model: model))
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    paceAnchor = nil
                    samplingPageTurn = false
                    cancelPendingTap()
                } else if let page = model.pagePosition {
                    updatePace(page)
                }
            }
            .onChange(of: model.pagePosition, initial: true) { _, page in updatePace(page) }
            .onChange(of: settings.value.text.fontSize) { _, _ in
                paceEstimator = ReadingPaceEstimator(unit: .pages)
                paceAnchor = nil
                samplingPageTurn = false
            }
            .onChange(of: hasPresentation) { _, presented in
                paceAnchor = nil
                samplingPageTurn = false
                if presented { cancelPendingTap() }
                else if let page = model.pagePosition { updatePace(page) }
            }
            .onChange(of: model.notice) { _, notice in if notice != nil { pendingBookmark = nil } }
    }

    private func configuredReader(_ palette: ReaderPalette) -> some View {
        styledReader(palette)
            .modifier(TextReaderKeyboardObserver(shown: $keyboardShown))
            .onChange(of: model.searchFileURL) { oldURL, _ in
                if oldURL != nil { closeInlineSearch() }
            }
            .onChange(of: settings.value.comfort.doubleTapForPrevious) { _, _ in cancelPendingTap() }
            .onChange(of: ReaderPowerPolicy.shared.reduced) { _, reduced in
                if reduced { model.cancelAdjacentWindowPrefetch() }
            }
            // Vertical page dwell has no display-link tick to notice thermal changes.
            .onChange(of: ReaderPowerPolicy.shared.critical) { _, critical in
                if critical { stopAutoScroll() }
            }
            .onChange(of: model.loadError) { _, error in
                if error != nil { stopAutoScroll(); chrome.show() }
            }
            .onChange(of: autoScrollSuspended, initial: true) { _, suspended in
                model.autoScroll.setSuspended(suspended)
                if !suspended { resumeAutoScrollAfterWindow() }
            }
            .onChange(of: model.autoScroll.attachmentID) { _, _ in resumeAutoScrollAfterWindow() }
            .onChange(of: showsAutoScroll) { _, enabled in if !enabled { stopAutoScroll() } }
            .onChange(of: settings.value.autoScroll.pointsPerSecond) { _, speed in model.autoScroll.setSpeed(speed) }
            .onChange(of: model.displayID) { _, _ in
                textInteraction = false
                cancelPendingTap()
            }
            .onChange(of: voiceOverEnabled) { _, enabled in if enabled { chrome.show() } }
            .onDisappear {
                cancelPendingTap()
                viewport.outgoingPage = nil
                model.close()
            }
    }

    private func dismissSheet() {
        switch model.search.state {
        case .results where inlineSearch.isActive && inlineSearch.query == model.search.query: break
        default: closeInlineSearch()
        }
        pendingSearchQuery = nil
        sheetVisible = false
        keyFocusRevision += 1
        if opensFullSettings {
            opensFullSettings = false
            sheet = .settings
        }
    }

    @ViewBuilder
    private func sheetContent(_ presentation: Sheet) -> some View {
        switch presentation {
        case .navigation:
            navigationSheet.readerSheetChrome { sheet = nil }
        case .search:
            if let url = model.searchFileURL {
                TextSearchSheet(
                    controller: model.search, fileURL: url, encoding: model.detectedEncoding,
                    keepResultsOnSelect: true, onSelectMatchIndex: activateInlineSearch,
                    recordsHistory: !model.selection.book.isSecretVault, initialQuery: pendingSearchQuery
                ) { offset in
                    sheet = nil
                    model.jump(to: offset)
                }
                .readerSheetChrome { sheet = nil }
            }
        case .quickSettings:
            quickSettingsSheet
        case .goTo:
            ReaderGoToSheet(
                kinds: goToPages.map { [.page(total: $0.total), .percent] } ?? [.percent],
                onCancel: { sheet = nil }
            ) { target in
                sheet = nil
                switch target {
                case let .index(page): goTo(page: page)
                case let .fraction(fraction): model.seek(to: fraction)
                }
            }
        case .settings:
            settingsSheet.readerSheetChrome { sheet = nil }
        case .ttsPronunciation:
            TTSPronunciationSheet(speech: Binding(
                get: { settings.value.speech },
                set: { settings.value.speech = $0 }
            ))
        }
    }

    private var quickSettingsSheet: some View {
        ReaderQuickSettingsSheet(
            settings: Binding(get: { settings.value }, set: { settings.value = $0 }),
            mode: .text,
            onOpenAllSettings: {
                opensFullSettings = true
                sheet = nil
            },
            onOpenReplacementRules: { showsReplacementRules = true },
            onInteraction: { playHaptic(.quickAction) }
        )
        .sheet(isPresented: $showsReplacementRules) {
            TextReplacementRulesSheet(rules: Binding(
                get: { settings.value.textCleanup.replacementRules },
                set: { settings.value.textCleanup.replacementRules = $0 }
            ))
        }
    }

    private func activateInlineSearch(at index: Int) {
        guard case let .results(results) = model.search.state else { return }
        playHaptic(.quickAction)
        inlineSearch.activate(query: model.search.query, totalMatches: results.hits.count, selectedIndex: index)
    }

    private func stepInlineSearch(forward: Bool) {
        guard model.canNavigate, case let .results(results) = model.search.state else { return }
        let index = forward ? inlineSearch.stepNext() : inlineSearch.stepPrevious()
        guard let index, results.hits.indices.contains(index) else { return }
        model.jump(to: results.hits[index].location, remembersOrigin: false)
    }

    private func closeInlineSearch() {
        inlineSearch.dismiss(clearQuery: true)
        model.search.reset()
    }

    private var keyboardShortcuts: ReaderKeyboardShortcuts {
        guard !hasPresentation, !scrubbing, !textInteraction else { return .init() }
        return ReaderKeyboardShortcuts(
            openSearch: model.canNavigate && model.searchFileURL != nil ? { sheet = .search } : nil,
            toggleBookmark: canToggleBookmark ? {
                guard let position = bookmarkPosition else { return }
                toggleBookmark(ReaderBookmarkIntent(position: position, bookmarks: bookmarks))
            } : nil,
            openNavigation: { sheet = .navigation },
            increaseFont: { changeFontSize(by: 1) },
            decreaseFont: { changeFontSize(by: -1) },
            resetFont: { changeFontSize(by: nil) },
            dismissOverlay: inlineSearch.isPresented ? { closeInlineSearch() } : (chrome.isVisible && !chrome.isPinned ? { chrome.hide() } : nil)
        )
    }

    private func changeFontSize(by amount: Double?) {
        if let amount {
            settings.value.text.stepFontSize(amount)
        } else {
            settings.value.text.fontSize = ViewerSettings.Text.defaultFontSize
        }
        chrome.noteInteraction()
    }

    private var navigationSheet: some View {
        ReaderNavigationSheet(
            library: library, book: model.selection.book, annotations: annotations,
            jumpToBookmark: { bookmark in
                sheet = nil
                model.jump(to: bookmark.byteOffset)
            },
            removeBookmark: { model.deleteBookmark($0) },
            jumpToAnnotation: { annotation in
                sheet = nil
                jumpToAnnotation(annotation)
            }
        ) {
            TextContentsSheet(
                bookID: model.selection.id, contents: model.contents, byteOffset: model.byteOffset,
                slowRules: model.slowChapterRules, refreshing: model.isRefreshingContents
            ) { offset in
                sheet = nil
                playHaptic(.chapterBoundary)
                model.jump(to: offset)
            }
        }
    }

    private var settingsSheet: some View {
        Form {
            ViewerSettingsFields(store: settings, format: .plainText) {
                Picker("인코딩", selection: Binding(get: { model.encodingID }, set: model.chooseEncoding)) {
                    Text("자동").tag(String?.none)
                    ForEach(TextEncodingKind.allCases, id: \.rawValue) { kind in
                        Text(kind.displayName).tag(Optional(kind.rawValue))
                    }
                }
                .disabled(!model.canSetEncoding)
                if let encoding = model.detectedEncoding, model.encodingID == nil {
                    LabeledContent("감지된 인코딩", value: encoding.displayName)
                    if model.usedEncodingFallback {
                        Text("인코딩을 확실히 판별하지 못했어요. 글자가 깨지면 다른 인코딩을 선택해 주세요.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                TextEncodingConversionRows(model: model)
            }
        }
        .navigationTitle("보기 설정")
    }

    private func openGoTo() {
        if let index = model.exactNavigationIndex {
            goToPages = (total: index.pageCount, isExact: true)
        } else {
            goToPages = model.pagePosition.flatMap { $0.count > 0 ? (total: $0.count, isExact: false) : nil }
        }
        sheet = .goTo
    }

    private func goTo(page: Int) {
        guard let goToPages else { return }
        if goToPages.isExact, model.exactNavigationIndex?.pageCount == goToPages.total {
            model.seek(toPage: page)
        } else {
            model.seek(to: Double(min(page, goToPages.total - 1)) / Double(max(1, goToPages.total - 1)))
        }
    }

    private func jumpToAnnotation(_ annotation: BookAnnotation) {
        if case let .textByteRange(start, _) = annotation.anchor { model.jump(to: start) }
    }

    private var commandHandler: ReaderCommandHandler {
        ReaderCommandHandler(
            turn: { turn($0) },
            toggleAutoScroll: {
                guard showsAutoScroll, !hasPresentation, canToggleAutoScroll,
                      hasAutoScroll || pro.allows(.smoothAutoScroll) else { return false }
                setAutoScrollEnabled(!hasAutoScroll)
                return true
            },
            toggleTTS: {
                guard !hasPresentation, model.speech.isActive || model.canNavigate else { return false }
                stopAutoScroll()
                let view = viewport.view
                model.startReadAloud(from: view?.displayID == model.displayID ? view?.visibleSpeechStart() : nil)
                return true
            },
            addBookmark: {
                guard !hasPresentation, model.canNavigate, !model.anchors.isEmpty else { return false }
                model.addBookmark()
                return true
            },
            rightToLeft: { verticalWriting },
            status: {
                ReaderCommandStatusInputs(
                    title: model.selection.book.title, progress: model.fraction,
                    isSecretVault: model.selection.book.isSecretVault, isSpeaking: model.speech.isSpeaking,
                    isSpeechActive: model.speech.isActive, isAutoScrolling: hasAutoScroll
                )
            }
        )
    }

    private func readerSurface(_ palette: ReaderPalette) -> some View {
        GeometryReader { proxy in
            let safe = proxy.safeAreaInsets
            let footer = footerEnabled
                ? ReaderStatusFooter.bottomGap(safeBottom: safe.bottom, dynamicTypeSize: dynamicTypeSize)
                    + ReaderStatusFooter.height(for: dynamicTypeSize)
                : 0
            let frame = TextReadingFrame(
                top: max(safe.top, 20), bottom: max(safe.bottom, footer), safeTop: safe.top, safeBottom: safe.bottom,
                screen: CGSize(width: proxy.size.width, height: proxy.size.height + safe.top + safe.bottom),
                hudHeightLimit: max(0, proxy.size.height / 2)
            )
            ZStack {
                content(palette, frame: frame)
                    .readerReadingGuide(
                        enabled: settings.value.reader.readingGuideEnabled,
                        dimming: settings.value.reader.readingGuideDimming, palette: palette,
                        onTap: { handleTap($0, in: frame.screen) }
                    )
                    .ttsDimOverlay(active: model.speech.isSpeaking && settings.value.reader.speechDimScreen)
                    .readerKeyCommands(
                        enabled: !hasPresentation && !scrubbing && !textInteraction,
                        focusRevision: keyFocusRevision, direction: verticalWriting ? .rightToLeft : .leftToRight,
                        turn: turn
                    )
                    .padding(.top, frame.top)
                    .padding(.bottom, frame.bottom)
                    .background { tapSurface(in: frame.screen) }
                    .overlay { ReaderComfortOverlay(comfort: settings.value.comfort) }
                    .modifier(ReaderEdgeBrightnessGestureModifier(
                        extraDimOpacity: Binding(
                            get: { settings.value.comfort.extraDimOpacity },
                            set: { settings.value.comfort.extraDimOpacity = $0 }
                        ),
                        enabled: brightnessSwipeEnabled
                    ))
                    .simultaneousGesture(
                        fontPinch, including: settings.value.comfort.pinchFontSizeEnabled ? .all : .none
                    )
                    .overlay {
                        if pinchBaseSize != nil {
                            ReaderFloatingMetricHUD(
                                systemImage: "textformat.size",
                                label: "\(Int(settings.value.text.fontSize)) pt"
                            )
                        }
                    }
                    .onChange(of: pinching) { _, active in if !active { pinchBaseSize = nil } }
                    .ignoresSafeArea(.container, edges: .vertical)
                    .coordinateSpace(.named(ReaderSurfaceCoordinateSpace.name))
                chromeLayer(palette, safeBottom: safe.bottom, speechMaxHeight: frame.hudHeightLimit)
            }
            .onPreferenceChange(TextReaderHUDHeightKey.self) { [heights = $hudHeights] value in
                heights.wrappedValue = value
            }
            .overlay(alignment: .top) {
                ReaderToastOverlay(controller: toast)
                    .frame(height: 3 * ReadingSpacing.minTouchTarget)
            }
        }
        .ignoresSafeArea(.keyboard)
    }

    private func chromeLayer(_ palette: ReaderPalette, safeBottom: CGFloat, speechMaxHeight: CGFloat) -> some View {
        let showsTopBar = chrome.isVisible && !model.autoScroll.isActive
        let hiddenFooterInset = footerEnabled && !chrome.isVisible
            ? ReaderStatusFooter.reservedInset(safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize)
            : 0
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            if !scrubbing && !model.autoScroll.isActive {
                floatingControls(palette)
                    .background { if !chrome.isVisible { hudHeight(for: \.floating) } }
                    .padding(.bottom, hiddenFooterInset)
            }
            bottomHUD(palette, speechMaxHeight: speechMaxHeight)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            topBar(palette)
                .background { if showsTopBar { hudHeight(for: \.top) } }
                .readerTopBarVisibility(showsTopBar)
        }
        .overlay(alignment: .topTrailing) {
            bookmarkCorner(palette)
                .padding(.top, showsTopBar ? hudHeights.top : 0)
        }
        .overlay(alignment: .bottom) {
            if model.autoScroll.isActive {
                SmoothAutoScrollControlBar(controller: model.autoScroll, palette: palette) {
                    settings.value.autoScroll.pointsPerSecond = $0
                }
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.bottom, ReadingSpacing.compact)
            } else if footerEnabled && !chrome.isVisible {
                TextReaderETAStatusFooter(
                    model: model, paged: pagedReading, paceEstimator: paceEstimator, palette: palette
                )
                    .offset(y: safeBottom - ReaderStatusFooter.bottomGap(
                        safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize
                    ))
                    .transition(.opacity)
            }
        }
    }

    private func floatingControls(_ palette: ReaderPalette) -> some View {
        VStack(spacing: ReadingSpacing.compact) {
            if inlineSearch.isPresented {
                ReaderInlineSearchBar(
                    state: inlineSearch, hapticsEnabled: settings.value.comfort.hapticsEnabled,
                    onPrevious: { stepInlineSearch(forward: false) },
                    onNext: { stepInlineSearch(forward: true) },
                    onOpenResults: { sheet = .search },
                    onClose: closeInlineSearch
                )
                .padding(.bottom, ReadingSpacing.compact)
            }
            if !chrome.isVisible && (model.speech.isSpeaking || model.speech.isPaused) {
                TTSMiniPlayerPill(
                    isPaused: model.speech.isPaused, rate: model.speech.rate, sleepDeadline: model.speech.sleepDeadline,
                    palette: palette, hapticsEnabled: settings.value.comfort.hapticsEnabled,
                    onTogglePlayback: {
                        if model.speech.isPaused { model.speech.resume() }
                        else { model.speech.pause() }
                    },
                    onCycleRate: {
                        let next = model.speech.rate + TTSReaderController.rateStep
                        let range = TTSReaderController.rateRange
                        model.speech.setRate(next > range.upperBound ? range.lowerBound : next)
                    },
                    onExpand: { chrome.show() }, onStop: { model.speech.stop() }
                )
                .padding(.bottom, ReadingSpacing.compact)
            }
            if settings.value.comfort.showsJumpReturn, chrome.isVisible, !hasAutoScroll,
               let direction = model.jumpReturnDirection {
                ReaderJumpReturnButton(
                    direction: direction, palette: palette, historyLabels: model.jumpHistoryLabels,
                    onSelectHistory: { index in
                        chrome.noteInteraction()
                        playHaptic(.quickAction)
                        model.selectJumpHistory(index)
                    },
                    onClearHistory: {
                        chrome.noteInteraction()
                        model.clearJumpHistory()
                    }
                ) {
                    chrome.noteInteraction()
                    playHaptic(.quickAction)
                    model.returnFromJump()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, ReadingSpacing.compact)
            }
        }
        .padding(.horizontal, ReadingSpacing.item)
    }

    private func topBar(_ palette: ReaderPalette) -> some View {
        ReaderTopBar(title: model.selection.book.title, palette: palette, close: {
            model.close()
            dismiss()
        }) {
            if !inlineSearch.isPresented || scrubbing || hasAutoScroll {
                Button {
                    sheet = .search
                } label: {
                    ReaderTopBarIcon(title: "본문 검색", systemImage: "magnifyingglass")
                }
                .accessibilityHint("문서 본문에서 낱말을 검색해요.")
                .disabled(!model.canNavigate || model.searchFileURL == nil)
            }
            Button {
                sheet = .navigation
            } label: {
                ReaderTopBarIcon(title: "목차·기록", systemImage: "list.bullet")
            }
            if !settings.value.comfort.showsCornerBookmark && horizontalSizeClass != .compact {
                bookmarkToggle
            }
            if horizontalSizeClass == .regular {
                readAloudButton
            }
            Button {
                playHaptic(.quickAction)
                sheet = .quickSettings
            } label: {
                ReaderTopBarIcon(title: "보기 설정", systemImage: "textformat.size")
            }
            .accessibilityHint("글꼴, 글자 크기, 테마와 표시 방식을 바꿔요.")
            ReaderMoreMenu(palette: palette, chrome: chrome, actions: moreMenuActions)
        }
    }

    private var moreMenuActions: [ReaderMenuAction] {
        var actions: [ReaderMenuAction] = []
        if !settings.value.comfort.showsCornerBookmark && horizontalSizeClass == .compact {
            actions.append(bookmarkToggle.menuAction)
        }
        if horizontalSizeClass != .regular {
            actions.append(readAloudAction)
        }
        if showsAutoScroll && !model.autoScroll.isActive {
            let enable = !hasAutoScroll
            actions.append(ReaderMenuAction(
                title: autoScrollTitle(enable: enable), systemImage: "arrow.down.to.line",
                isEnabled: !enable || canStartAutoScroll
            ) {
                setAutoScrollEnabled(enable)
            })
        }
        actions.append(ReaderMenuAction(
            title: String(localized: "빠르게 읽기"), systemImage: "bolt",
            isEnabled: model.canNavigate && model.document != nil, action: openRSVP
        ))
        actions.append(ReaderMenuAction(
            title: String(localized: "AI 번역"), systemImage: "character.bubble", isEnabled: model.canNavigate,
            hint: String(localized: "지금 읽는 부분을 번역해 원문과 함께 보여 줘요.")
        ) {
            chrome.noteInteraction()
            pro.run(.onDeviceAI) { showsTranslation = true }
        })
        return actions
    }

    private var bookmarkToggle: ReaderBookmarkToggle {
        ReaderBookmarkToggle(position: bookmarkPosition, bookmarks: bookmarks, isEnabled: canToggleBookmark) {
            toggleBookmark($0)
        }
    }

    @ViewBuilder
    private func bookmarkCorner(_ palette: ReaderPalette) -> some View {
        if settings.value.comfort.showsCornerBookmark, let position = bookmarkPosition {
            let intent = ReaderBookmarkIntent(position: position, bookmarks: bookmarks)
            ReaderBookmarkCornerTarget(
                isBookmarked: intent.isRemoval, showsUnmarkedIcon: chrome.isVisible && !model.autoScroll.isActive,
                accentColor: palette.accent
            ) {
                toggleBookmark(intent)
            }
            .disabled(!canToggleBookmark || hasPresentation)
        }
    }

    private func toggleBookmark(_ intent: ReaderBookmarkIntent) {
        guard canToggleBookmark, let action = intent.revalidated(currentPosition: bookmarkPosition, bookmarks: bookmarks)
        else { return }
        pendingBookmark = action
        chrome.noteInteraction()
        playHaptic(.bookmarkToggled)
        switch action {
        case .add: model.addBookmark()
        case let .remove(bookmarkID): model.deleteBookmark(bookmarkID)
        }
    }

    private func updateBookmarks(_ values: [Bookmark]) {
        bookmarks = values
        guard let pendingBookmark else { return }
        switch pendingBookmark {
        case let .add(position):
            guard values.contains(where: { $0.byteOffset == position }) else { return }
            toast.show(String(localized: "책갈피 추가됨"), systemImage: "bookmark.fill")
        case let .remove(bookmarkID):
            guard !values.contains(where: { $0.id == bookmarkID }) else { return }
            toast.show(String(localized: "책갈피 삭제됨"), systemImage: "bookmark")
        }
        self.pendingBookmark = nil
    }

    private func playHaptic(_ event: ReaderHaptics.Event) {
        ReaderHaptics.play(event, enabled: settings.value.comfort.hapticsEnabled)
    }

    private var canToggleBookmark: Bool {
        pendingBookmark == nil && model.canNavigate && model.visibleOffset != nil && !model.anchors.isEmpty
    }

    private var bookmarkPosition: UInt64? {
        model.visibleOffset.map { min($0, model.fileSize) }
    }

    private var readAloudAction: ReaderMenuAction {
        let active = model.speech.isActive
        let intent = ReaderSpeechIntent(isActive: active, isPaused: model.speech.isPaused)
        return ReaderMenuAction(
            title: String(localized: "읽어 주기"),
            systemImage: active ? "speaker.wave.2.fill" : "speaker.wave.2",
            isEnabled: active || model.canNavigate,
            hint: active
                ? String(localized: "읽어 주기를 일시 정지하거나 다시 시작해요.")
                : String(localized: "현재 읽는 위치부터 소리 내어 읽어요."),
            speechIntent: intent
        ) {
            guard intent.canPerform(isActive: model.speech.isActive, isPaused: model.speech.isPaused),
                  intent != .start || model.canNavigate else { return }
            chrome.noteInteraction()
            playHaptic(.quickAction)
            stopAutoScroll()
            switch intent {
            case .start:
                let view = viewport.view
                model.startReadAloud(from: view?.displayID == model.displayID ? view?.visibleSpeechStart() : nil)
            case .pause: model.speech.pause()
            case .resume: model.speech.resume()
            }
        }
    }

    private var readAloudButton: some View {
        let item = readAloudAction
        return Button(action: item.action) {
            ReaderTopBarIcon(title: "읽어 주기", systemImage: item.systemImage)
        }
        .accessibilityHint(item.hint ?? "")
        .disabled(!item.isEnabled)
    }

    @ViewBuilder
    private func bottomHUD(_ palette: ReaderPalette, speechMaxHeight: CGFloat) -> some View {
        if chrome.isVisible && ((!model.chunks.isEmpty && !hasAutoScroll) || model.speech.isActive) {
            Group {
                if chrome.isPinned {
                    ViewThatFits(in: .vertical) {
                        bottomHUDControls(palette, speechMaxHeight: speechMaxHeight)
                        ScrollView { bottomHUDControls(palette, speechMaxHeight: speechMaxHeight) }
                    }
                    .frame(maxHeight: speechMaxHeight)
                } else {
                    bottomHUDControls(palette, speechMaxHeight: speechMaxHeight)
                }
            }
            .background { hudHeight(for: \.bottom) }
            .readerHUDSurface(palette, edge: .bottom, speechActive: model.speech.isActive)
            .transition(.identity)
        }
    }

    private func bottomHUDControls(_ palette: ReaderPalette, speechMaxHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            if chrome.isVisible && !model.chunks.isEmpty {
                TextReaderProgressControls(
                    model: model, exactPageIndex: model.exactNavigationIndex,
                    quickJumps: settings.value.reader.showQuickNavigationButtons && !bookmarks.isEmpty,
                    bookmarks: bookmarks, palette: palette, chapters: chapters,
                    hapticsEnabled: settings.value.comfort.hapticsEnabled, scrubbing: $scrubbing,
                    noteInteraction: { [chrome] in chrome.noteInteraction() },
                    onTapPosition: openGoTo
                )
                    .background { hudHeight(for: \.progress) }
                    .transition(.identity)
            }
            if model.speech.isActive {
                ViewThatFits(in: .vertical) {
                    speechControls(palette)
                    ScrollView { speechControls(palette) }
                }
                .frame(maxHeight: speechMaxHeight)
                .background { hudHeight(for: \.speech) }
                .onChange(of: model.speech.rate) { _, _ in chrome.noteInteraction() }
            }
        }
    }

    private func speechControls(_ palette: ReaderPalette) -> some View {
        TTSControlBar(reader: model.speech, palette: palette, onOpenPronunciation: { sheet = .ttsPronunciation })
    }

    private func hudHeight(for keyPath: WritableKeyPath<TextReaderHUDHeights, CGFloat>) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(key: TextReaderHUDHeightKey.self, value: {
                var heights = TextReaderHUDHeights()
                heights[keyPath: keyPath] = geometry.size.height
                return heights
            }())
        }
    }

    @ViewBuilder
    private func content(_ palette: ReaderPalette, frame: TextReadingFrame) -> some View {
        GeometryReader { geometry in
            let margin = min(CGFloat(settings.value.text.verticalMargin), max(0, (geometry.size.height - 44) / 2))
            ZStack {
                layoutProbe(palette, frame: frame, margin: margin)
                    .padding(.vertical, margin)
                if model.loadError == nil, let document = model.document, !model.anchors.isEmpty {
                    textContent(document, palette: palette, frame: frame, margin: margin)
                        .mask {
                            // Keep the scroll target mounted when the helper switches mask branches.
                            Rectangle().autoScrollEdgeFade(isActive: !pagedReading && model.autoScroll.isActive
                                && !model.autoScroll.isPaused && settings.value.autoScroll.edgeFadeEnabled)
                        }
                        .padding(.vertical, margin)
                } else {
                    placeholder(palette)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func tapSurface(in size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(coordinateSpace: NamedCoordinateSpace.named(ReaderSurfaceCoordinateSpace.name))
                .onEnded { handleTap($0.location, in: size) })
    }

    private var fontPinch: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, active, _ in active = true }
            .onChanged { value in
                guard settings.value.comfort.pinchFontSizeEnabled, model.canNavigate,
                      !hasPresentation, !scrubbing, !textInteraction else { return }
                cancelPendingTap()
                let base = pinchBaseSize ?? settings.value.text.fontSize
                pinchBaseSize = base
                let size = PinchFontSizeMath.scaledFontSize(
                    baseSize: base, magnification: Double(value.magnification),
                    range: ViewerSettings.Text.fontSizeRange
                )
                guard size != settings.value.text.fontSize else { return }
                settings.value.text.fontSize = size
                playHaptic(.sliderChapterTick)
            }
    }

    @ViewBuilder
    private func placeholder(_ palette: ReaderPalette) -> some View {
        if model.needsFileRecovery {
            VStack(spacing: ReadingSpacing.item) {
                EmptyState(
                    title: "인코딩 변환을 마무리해야 해요",
                    message: "마무리할 때까지 이 문서를 열지 않고 읽기 위치도 저장하지 않아요. 원본 백업은 그대로 보관하고 있어요.",
                    systemImage: "arrow.triangle.2.circlepath"
                )
                .accessibilityElement(children: .combine)
                Button("변환 마무리 다시 시도", action: model.retryFileRecovery)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .disabled(model.isReplacingFile)
            }
            .foregroundStyle(palette.text)
            .padding(ReadingSpacing.gutter)
        } else if let error = model.loadError {
            VStack(spacing: ReadingSpacing.item) {
                EmptyState(title: "문서를 열 수 없어요", message: LocalizedStringKey(error), systemImage: "doc.badge.ellipsis")
                    .accessibilityElement(children: .combine)
                Button("다시 시도", action: model.retry)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
            }
            .foregroundStyle(palette.text)
            .padding(ReadingSpacing.gutter)
        } else if model.chunks.isEmpty {
            ProgressView("문서를 여는 중…")
                .foregroundStyle(palette.text)
        } else {
            Text("표시할 글자가 없어요.")
                .foregroundStyle(palette.text)
        }
    }

    private func viewportCovers(frame: TextReadingFrame, margin: CGFloat) -> TextViewportCovers {
        let textTop = frame.top + margin
        let aboveSafeBottom = frame.bottom + margin - frame.safeBottom
        let progressHeight = chrome.isPinned ? min(hudHeights.progress, frame.hudHeightLimit) : hudHeights.progress
        let progress = max(0, progressHeight - aboveSafeBottom)
        let speech = chrome.isVisible ? hudHeights.speech - aboveSafeBottom : hudHeights.floating - margin
        return TextViewportCovers(
            textTop: textTop,
            speech: model.speech.isActive ? max(0, speech) : 0,
            progress: progress,
            shownBottom: model.speech.isActive ? max(0, hudHeights.bottom - aboveSafeBottom) : progress,
            shownTop: max(0, frame.safeTop + hudHeights.top - textTop)
        )
    }

    private func viewportStyle(_ palette: ReaderPalette, frame: TextReadingFrame) -> TextViewportStyle {
        var textSettings = settings.value.text
        if !pro.allows(.twoPageSpread) { textSettings.pageSpread = .off }
        return TextViewportStyle(
            settings: textSettings, scale: textScale, rightToLeft: layoutDirection == .rightToLeft,
            paged: pagedReading,
            text: UIColor(palette.text), tint: UIColor(palette.accent), highlight: UIColor(palette.highlight),
            paper: UIColor(palette.background),
            landscape: TextSpreadLayout.isLandscape(
                readerWidth: Double(frame.screen.width), readerHeight: Double(frame.screen.height)
            )
        )
    }

    private func layoutProbe(_ palette: ReaderPalette, frame: TextReadingFrame, margin: CGFloat) -> some View {
        let covers = viewportCovers(frame: frame, margin: margin)
        return TextLayoutProbeRepresentable(
            style: viewportStyle(palette, frame: frame), vertical: verticalWriting,
            obstructions: TextPageObstructions(
                speechActive: model.speech.isActive, speech: covers.speech, shownBottom: covers.shownBottom,
                shownTop: covers.shownTop, chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned
            ),
            onLayout: { model.didLayout($0) }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func textContent(
        _ document: TextViewerDocument, palette: ReaderPalette, frame: TextReadingFrame, margin: CGFloat
    ) -> some View {
        let displayID = model.displayID
        let prepared = model.preparedWindow(for: displayID)
        let covers = viewportCovers(frame: frame, margin: margin)
        let textTop = covers.textTop
        let speechCover = covers.speech
        let progressCover = covers.progress
        let reversed = settings.value.reader.reverseTapZones
        let paged = pagedReading
        let vertical = verticalWriting
        let slides = paged && pageTurnAnimated
        let curl = pageTurn == .curl
        let shownBottomCover = covers.shownBottom
        let shownTopCover = covers.shownTop
        let holdsPageFrame = hasPresentation || keyboardShown
        let style = viewportStyle(palette, frame: frame)
        let swipeSign = (reversed ? -1 : 1) * (vertical ? -1 : 1)
        let displayEffects = TextViewport.DisplayEffects(
            edgeBrightnessSwipeEnabled: brightnessSwipeEnabled,
            isSecretVault: model.selection.book.isSecretVault
        )
        return Group {
            if vertical {
                VerticalTextPageRepresentable(
                    handle: viewport, autoScroll: model.autoScroll, document: document, displayID: displayID,
                    prepared: prepared, opening: model.opening,
                    arrival: slides ? model.arrivalDirection : 0, announcesArrival: model.arrivalDirection != 0,
                    hasPreceding: model.hasPrecedingSection, hasFollowing: model.hasFollowingSection, curl: curl,
                    speechActive: model.speech.isActive, speechCover: speechCover,
                    shownBottomCover: shownBottomCover, progressCover: progressCover, shownTopCover: shownTopCover,
                    chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned,
                    holdsPageFrame: holdsPageFrame, style: style,
                    annotations: annotations.entries,
                    onLookup: annotations.lookUp,
                    onPosition: { didReportPosition($0, moved: $1, atEnd: $2, displayID: displayID) },
                    onPage: { model.didPaginate($0, displayID: displayID) },
                    onTap: { handleTap(CGPoint(x: $0.x, y: $0.y + textTop), in: frame.screen) },
                    onSwipe: { towardLeft in _ = turn((towardLeft ? 1 : -1) * swipeSign) },
                    onToggleChrome: toggleChrome, onTurn: turn,
                    onSpeechSpread: { model.followSpeech(intoSpreadFrom: $0, displayID: displayID) }
                )
            } else {
                TextViewportRepresentable(
                    handle: viewport, autoScroll: model.autoScroll, document: document, displayID: displayID,
                    prepared: prepared, opening: model.opening,
                    arrival: slides ? model.arrivalDirection : 0, announcesArrival: paged && model.arrivalDirection != 0,
                    hasPreceding: model.hasPrecedingSection, hasFollowing: model.hasFollowingSection, curl: curl,
                    speechActive: model.speech.isActive, speechCover: speechCover,
                    shownBottomCover: shownBottomCover, progressCover: progressCover, shownTopCover: shownTopCover,
                    chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned,
                    holdsPageFrame: holdsPageFrame, style: style,
                    displayEffects: displayEffects, annotations: annotations.entries,
                    onHighlight: { annotations.highlight($0, color: $1, book: model.selection.book, library: library) },
                    onNote: { annotations.draft = AnnotationDraft($0) },
                    onLookup: annotations.lookUp,
                    onPosition: { offset, moved, atEnd in
                        if let view = viewport.view as? TextViewport, view.displayID == displayID {
                            view.onSearchSelection = searchSelection
                        }
                        didReportPosition(offset, moved: moved, atEnd: atEnd, displayID: displayID)
                    },
                    onPage: { model.didPaginate($0, displayID: displayID) },
                    onEdge: { direction, top, end in
                        guard model.displayID == displayID, !hasPresentation, !scrubbing else { return }
                        model.continueScrolling(direction, top: top, end: end)
                    },
                    onManualNavigation: {
                        if model.displayID == displayID { model.takeManualNavigation() }
                    },
                    onTap: { handleTap(CGPoint(x: $0.x, y: $0.y + textTop), in: frame.screen) },
                    onSwipe: { towardLeft in _ = turn((towardLeft ? 1 : -1) * swipeSign) },
                    onInteraction: { active in
                        if model.displayID == displayID { textInteraction = active }
                    },
                    onToggleChrome: toggleChrome, onTurn: turn,
                    onSpeechSpread: { model.followSpeech(intoSpreadFrom: $0, displayID: displayID) }
                )
            }
        }
        .id(displayID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { TextViewportRelay(model: model, handle: viewport).id(displayID) }
        .overlay { TextWindowLoadingIndicator(model: model, palette: palette) }
    }

    private func handleTap(_ point: CGPoint, in size: CGSize) {
        guard !pinching, !hasPresentation, !scrubbing, !textInteraction else { return }
        guard settings.value.comfort.doubleTapForPrevious else {
            performTap(point, in: size)
            return
        }
        if let pendingTap {
            cancelPendingTap()
            if hypot(pendingTap.point.x - point.x, pendingTap.point.y - point.y) <= ReadingSpacing.minTouchTarget / 2 {
                turn(-1)
                return
            }
            performTap(pendingTap.point, in: size)
        }
        pendingTap = (point, Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            pendingTap = nil
            performTap(point, in: size)
        })
    }

    private func cancelPendingTap() {
        pendingTap?.task.cancel()
        pendingTap = nil
    }

    private func performTap(_ point: CGPoint, in size: CGSize) {
        guard !hasPresentation, !scrubbing, !textInteraction, model.loadError == nil else { return }
        let reader = settings.value.reader
        switch ReaderTapZone.classify(
            point, in: size, reversed: reader.reverseTapZones != verticalWriting, layout: reader.tapZoneLayout
        ) {
        case .toggleChrome: _ = toggleChrome()
        case .previous: _ = turn(-1)
        case .next: _ = turn(1)
        }
    }

    private func autoScrollTitle(enable: Bool) -> String {
        if !enable { return String(localized: "자동 스크롤 중지") }
        return verticalWriting ? String(localized: "세로쓰기 자동 넘기기") : String(localized: "자동 스크롤 시작")
    }

    private var canToggleAutoScroll: Bool {
        hasAutoScroll || canStartAutoScroll
    }

    private var canStartAutoScroll: Bool {
        !hasAutoScroll && showsAutoScroll && model.canNavigate && hasAutoScrollTarget
            && !autoScrollStartBlocked && !ReaderPowerPolicy.shared.critical
    }

    private func setAutoScrollEnabled(_ enable: Bool) {
        playHaptic(.quickAction)
        guard enable else { stopAutoScroll(); return }
        guard canStartAutoScroll else { return }
        chrome.noteInteraction()
        pro.run(.smoothAutoScroll) { _ = startAutoScroll() }
    }

    private func stopAutoScroll() {
        autoScrollCarryFrom = nil
        model.autoScroll.stop()
    }

    private func openRSVP() {
        chrome.noteInteraction()
        playHaptic(.quickAction)
        guard pro.allows(.rsvp) else {
            pro.present(.rsvp)
            return
        }
        stopAutoScroll()
        if model.speech.isActive { model.speech.stop() }
        let view = viewport.view
        let offset = view?.displayID == model.displayID ? view?.visibleSpeechStart() : nil
        guard let session = model.rsvpSession(from: offset) else { return }
        rsvpSession = RSVPSession(text: session.text, offset: session.offset, document: session.document)
    }

    private func startAutoScroll() -> Bool {
        guard showsAutoScroll, !autoScrollSuspended, !ReaderPowerPolicy.shared.critical,
              model.canNavigate, hasAutoScrollTarget,
              let view = viewport.view, view.displayID == model.displayID else { return false }
        model.autoScroll.setSuspended(false)
        let displayID = view.displayID
        if let vertical = view as? VerticalTextPageView {
            guard vertical.canAutoAdvance || model.canMoveForward else { return false }
            vertical.resetAutoScrollPage()
        }
        if model.autoScroll.start(pointsPerSecond: settings.value.autoScroll.pointsPerSecond, onEnd: {
            advanceAutoScroll(from: displayID)
        }) { return true }
        if let text = view as? TextViewport, text.autoScrollBoundary() != nil, model.canMoveForward {
            advanceAutoScroll(from: view.displayID)
            return true
        }
        return false
    }

    private func advanceAutoScroll(from displayID: Int) {
        guard model.displayID == displayID, !autoScrollSuspended, let view = viewport.view,
              view.displayID == displayID else { return }
        if let vertical = view as? VerticalTextPageView, vertical.canAutoAdvance,
           vertical.step(1, animated: pageTurnAnimated, revealingChrome: false) == .moved {
            model.notePageTurn()
            _ = startAutoScroll()
        } else if model.canMoveForward {
            if let text = view as? TextViewport, let boundary = text.autoScrollBoundary() {
                autoScrollCarryFrom = displayID
                model.continueScrolling(1, top: boundary.top, end: boundary.end)
            } else if let vertical = view as? VerticalTextPageView {
                autoScrollCarryFrom = displayID
                model.notePageTurn()
                model.next(from: vertical.windowBoundary)
            }
        }
    }

    private func resumeAutoScrollAfterWindow() {
        guard let previous = autoScrollCarryFrom, previous != model.displayID, !autoScrollSuspended,
              hasAutoScrollTarget, viewport.view?.displayID == model.displayID,
              viewport.view?.visibleSpeechStart() != nil else { return }
        autoScrollCarryFrom = nil
        _ = startAutoScroll()
    }

    private func didReportPosition(_ offset: UInt64, moved: Bool, atEnd: Bool, displayID: Int) {
        model.didScroll(to: offset, userMoved: moved, atEnd: atEnd, displayID: displayID)
        resumeAutoScrollAfterWindow()
    }

    private func toggleChrome() -> Bool {
        guard !hasPresentation, !scrubbing, !textInteraction, model.loadError == nil else { return false }
        let wasVisible = chrome.isVisible
        chrome.toggle()
        return chrome.isVisible != wasVisible
    }

    @discardableResult
    private func turn(_ step: Int) -> Bool {
        cancelPendingTap()
        guard !hasPresentation, !scrubbing, !textInteraction else { return false }
        let continuingSpeech = model.speech.isActive
        if continuingSpeech && !model.speech.allowsManualPageTurn { return false }
        guard model.canNavigate else { return false }
        stopAutoScroll()
        let paged = pagedReading
        let animated = paged ? pageTurnAnimated : !continuingSpeech && !reduceMotion && !ReaderPowerPolicy.shared.reduced
        let view = model.anchors.isEmpty ? nil : viewport.view
        if !model.anchors.isEmpty {
            guard let view, view.displayID == model.displayID, !view.hasTextInteraction else { return false }
        }
        let turnDispatch = paged ? ReaderMetrics.begin("TXT Page Turn Dispatch") : nil
        defer { turnDispatch?.end() }
        let wasVisible = chrome.isVisible
        chrome.hide()
        let revealed = wasVisible && !chrome.isVisible
        if let view {
            if paged && !continuingSpeech {
                view.prepareForManualPageTurn(chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned)
            }
            if !paged { view.setRetainedChrome(chrome.isVisible) }
            let oldStart = continuingSpeech ? view.visibleSpeechStart() : nil
            switch view.step(step, animated: animated, revealingChrome: revealed) {
            case .moved:
                samplingPageTurn = paged && step > 0 && !continuingSpeech
                model.notePageTurn()
                if continuingSpeech, let start = view.visibleSpeechStart(), start != oldStart {
                    view.setSpokenBytes(nil)
                    model.restartReadAloud(at: start)
                }
                return true
            case .blocked:
                return true
            case .boundary:
                break
            }
        }
        guard step < 0 ? model.canMoveBack : model.canMoveForward else { return revealed }
        samplingPageTurn = paged && step > 0 && !continuingSpeech
        model.notePageTurn()
        if let view, paged, animated {
            viewport.outgoingPage = view.outgoingPicture(turning: step)
        }
        let preserve = continuingSpeech && model.restartReadAloud(afterDisplay: model.displayID)
        let boundary = paged ? view?.windowBoundary : nil
        if step < 0 { model.previous(preservingSpeech: preserve, endingAt: boundary) }
        else { model.next(preservingSpeech: preserve, from: boundary) }
        return true
    }

    private func searchSelection(_ query: String) {
        guard model.searchFileURL != nil, !hasPresentation else { return }
        pendingSearchQuery = query
        sheet = .search
    }

    private func updatePace(_ page: TextPagePosition?) {
        guard pagedReading, scenePhase == .active, !hasPresentation, let page else { return }
        guard paceAnchor?.page != page.index else { return }
        let now = ContinuousClock().now
        if samplingPageTurn, let anchor = paceAnchor {
            let elapsed = anchor.time.duration(to: now).components
            paceEstimator.recordSample(
                deltaUnits: Double(page.index - anchor.page),
                elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            )
        }
        paceAnchor = (page.index, now)
        samplingPageTurn = false
    }

    private var pageTurn: ViewerSettings.ReaderBehavior.PageTransition {
        settings.value.reader.pageTransition.resolved(
            reduceMotion: reduceMotion, reducedPower: ReaderPowerPolicy.shared.reduced
        )
    }

    private var pageTurnAnimated: Bool { pageTurn != .instant }

    static func summary(fraction: Double, page: TextPagePosition?, paged: Bool, scrubbing: Bool = false) -> String {
        let clamped = min(max(fraction, 0), 1)
        let percent = Int((clamped * 100).rounded(.down))
        if paged, let page, page.count > 0 {
            let pageIndex = scrubbing
                ? min(max(Int((clamped * Double(max(page.count - 1, 0))).rounded()), 0), page.count - 1)
                : min(max(page.index, 0), page.count - 1)
            return page.isExact
                ? String(localized: "\(pageIndex + 1) / \(page.count)쪽 · \(percent)%")
                : String(localized: "약 \(pageIndex + 1) / \(page.count)쪽 · \(percent)%")
        }
        return "\(percent)%"
    }
}

private struct TextReaderKeyboardObserver: ViewModifier {
    @Binding var shown: Bool

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) {
                if $0.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false { shown = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                shown = false
            }
    }
}

@MainActor
private struct TextReaderSettingsObservers: ViewModifier {
    let settings: ViewerSettingsStore
    let model: TextViewerViewModel

    private var chapterRules: String {
        TextChapterBookRules.shared.effectiveRules(
            for: model.selection.id, default: settings.value.text.chapterKeywords
        )
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: settings.value.text.autoDetectTextChapters) { _, enabled in
                model.setChapterDetection(enabled)
            }
            .onChange(of: chapterRules, initial: true) { _, keywords in
                model.setChapterKeywords(keywords)
            }
            .onChange(of: settings.value.readingMode) { _, _ in model.changeMode(Self.readingMode(settings.value)) }
            .onChange(of: settings.value.text.writingDirection) { _, _ in
                model.changeWritingDirection(
                    mode: Self.readingMode(settings.value), vertical: settings.value.text.writingDirection == .vertical
                )
            }
            .onChange(of: settings.value.text.lineBreakMode) { _, mode in
                model.setLineBreakMode(mode)
            }
            .onChange(of: TextReaderCleanup(settings.value.textCleanup)) { _, cleanup in
                model.setCleanup(cleanup)
            }
    }

    static func readingMode(_ settings: ViewerSettings) -> ViewerSettings.ReadingMode {
        settings.text.writingDirection == .vertical ? .paged : settings.readingMode
    }
}

@MainActor
private struct TextEncodingConversionRows: View {
    let model: TextViewerViewModel
    @State private var confirmsConversion = false
    @State private var confirmsRestore = false

    var body: some View {
        if model.isReplacingFile {
            HStack(spacing: ReadingSpacing.item) {
                ProgressView()
                Text("파일을 바꾸는 중이에요…")
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .accessibilityElement(children: .combine)
        }
        if model.needsFileRecovery {
            Text("인코딩 변환을 마무리하지 못했어요. 마무리할 때까지 이 문서는 읽기 위치를 저장하지 않아요. 원본 백업은 그대로 보관하고 있어요.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("변환 마무리 다시 시도") { model.retryFileRecovery() }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityHint("바뀐 파일에 맞게 읽던 위치와 책갈피, 메모를 다시 옮겨 봐요.")
        }
        if model.canConvertToUTF8 {
            Button("UTF-8로 영구 변환 (원본 자동 백업)") { confirmsConversion = true }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityHint("지금 보이는 글자 그대로 파일을 UTF-8로 바꿔 저장해요. 원본은 백업해 둬요.")
                .confirmationDialog(
                    "이 문서를 UTF-8로 영구 변환할까요?", isPresented: $confirmsConversion, titleVisibility: .visible
                ) {
                    Button("UTF-8로 변환") { model.convertToUTF8() }
                    Button("취소", role: .cancel) {}
                } message: {
                    Text("지금 \(model.detectedEncoding?.displayName ?? "선택한 인코딩")(으)로 보이는 글자 그대로 파일을 UTF-8로 바꿔 저장해요. 원본은 자동으로 백업해 두니 언제든 되돌릴 수 있어요. 읽던 위치와 책갈피, 메모도 함께 옮겨요.")
                }
        }
        if model.hasOriginalBackup {
            Button("원본으로 되돌리기") { confirmsRestore = true }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .disabled(!model.canRestoreOriginal)
                .accessibilityHint("UTF-8로 바꾸기 전에 백업해 둔 원본 파일로 되돌려요.")
                .confirmationDialog(
                    "원본 파일로 되돌릴까요?", isPresented: $confirmsRestore, titleVisibility: .visible
                ) {
                    Button("원본으로 되돌리기", role: .destructive) { model.restoreOriginalEncoding() }
                    Button("취소", role: .cancel) {}
                } message: {
                    Text("UTF-8로 바꾸기 전의 원본 파일로 되돌려요. 읽던 위치와 책갈피, 메모도 원본에 맞게 옮기고, 백업은 되돌린 뒤 지워요.")
                }
        }
    }
}

@MainActor
private struct TextViewportRelay: View {
    let model: TextViewerViewModel
    let handle: TextViewportHandle

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: model.spokenBytes, initial: true) { _, bytes in
                handle.spokenBytes = bytes
                guard let view = handle.view else { return }
                if bytes != nil { ReaderMetrics.event("TXT TTS Follow Dispatch") }
                view.setSpokenBytes(bytes)
            }
    }
}

@MainActor
private struct TextWindowLoadingIndicator: View {
    let model: TextViewerViewModel
    let palette: ReaderPalette
    @State private var visible = false

    var body: some View {
        Color.clear
            .overlay(alignment: .top) {
                if visible && model.isLoading {
                    ProgressView("불러오는 중…")
                        .padding(ReadingSpacing.item)
                        .background(palette.background, in: Capsule())
                        .foregroundStyle(palette.text)
                }
            }
            .allowsHitTesting(false)
            .task(id: model.isLoading) {
                visible = false
                guard model.isLoading else { return }
                try? await Task.sleep(for: .milliseconds(180))
                if !Task.isCancelled, model.isLoading { visible = true }
            }
    }
}

private struct TextViewportCovers {
    let textTop: CGFloat
    let speech: CGFloat
    let progress: CGFloat
    let shownBottom: CGFloat
    let shownTop: CGFloat
}

private struct TextReadingFrame {
    let top: CGFloat
    let bottom: CGFloat
    let safeTop: CGFloat
    let safeBottom: CGFloat
    let screen: CGSize
    let hudHeightLimit: CGFloat
}

private struct TextReaderHUDHeights: Equatable, Sendable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    var progress: CGFloat = 0
    var speech: CGFloat = 0
    var floating: CGFloat = 0
}

private enum TextReaderHUDHeightKey: PreferenceKey {
    static let defaultValue = TextReaderHUDHeights()

    static func reduce(value: inout TextReaderHUDHeights, nextValue: () -> TextReaderHUDHeights) {
        let next = nextValue()
        value.top = max(value.top, next.top)
        value.bottom = max(value.bottom, next.bottom)
        value.progress = max(value.progress, next.progress)
        value.speech = max(value.speech, next.speech)
        value.floating = max(value.floating, next.floating)
    }
}

@MainActor
private struct TextReaderETAStatusFooter: View {
    let model: TextViewerViewModel
    let paged: Bool
    let paceEstimator: ReadingPaceEstimator
    let palette: ReaderPalette

    var body: some View {
        ReaderStatusFooter(
            text: TextViewerView.summary(fraction: model.fraction, page: model.pagePosition, paged: paged),
            palette: palette, etaText: etaText
        )
    }

    private var etaText: String? {
        guard paged, let count = model.pagePosition?.count, paceEstimator.isMeasured else { return nil }
        let remaining = ReadingPaceEstimator.estimateRemainingUnits(progress: model.fraction, totalUnits: Double(count))
        return paceEstimator.estimatedRemaining(units: remaining).map(ReaderETALabel.format)
    }
}
