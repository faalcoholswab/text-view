import ArchiveKit
import Combine
import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct EPUBViewerView: View {
    let library: LibrarySession
    let settings: ViewerSettingsStore
    let model: EPUBViewerViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var textScale = 1.0
    @State private var sheet: Sheet?
    @State private var pendingSearchQuery: String?
    @State private var sheetVisible = false
    @State private var opensFullSettings = false
    @State private var zoomVisible = false
    @State private var keyFocusRevision = 0
    @State private var nativeKeyFocus = ReaderNativeKeyFocus()
    @State private var chrome = ReaderChromeController()
    @State private var scrubbing = false
    @State private var showLoadingIndicator = false
    @State private var speechBarHeight: CGFloat = 0
    @State private var bookmarks: [Bookmark] = []
    @State private var pendingBookmark: ReaderBookmarkIntent?
    @StateObject private var toast = ReaderToastController()
    @GestureState private var pinching = false
    @State private var pinchBaseSize: Double?
    @State private var annotations = ReaderAnnotations()
    @State private var annotationSelection: ReaderAnnotationSelection?
    @State private var clearSelectionRevision = 0
    @State private var rsvpSession: RSVPSession?
    @State private var rsvpTask: Task<Void, Never>?
    @State private var showsTranslation = false
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true) }

    private enum Sheet: String, Identifiable {
        case navigation, search, quickSettings, settings, pronunciation, goTo
        var id: String { rawValue }
    }

    private var isMissingPremiumVoiceAlert: Bool {
        guard let notice = model.session.notice, let premiumNotice = model.speech.missingPremiumVoiceNotice else { return false }
        return notice == premiumNotice
    }

    private struct RSVPSession: Identifiable {
        let id = UUID()
        let text: String
        let offset: Int
    }

    init(model: EPUBViewerViewModel, library: LibrarySession, settings: ViewerSettingsStore) {
        self.model = model
        self.library = library
        self.settings = settings
    }

    var body: some View {
        readerWithPresentations
            .obstructsReading(when: presentationActive)
            .readerInputs(commandHandler, settings: settings)
            .bookTranslation(isPresented: $showsTranslation) { .epub(model) }
            .onChange(of: showsTranslation) { wasPresented, isPresented in
                if wasPresented && !isPresented { keyFocusRevision += 1 }
            }
            .proUpgradeSheet($upgrade)
            .onChange(of: upgrade) { previous, current in
                if previous != nil && current == nil { keyFocusRevision += 1 }
            }
    }

    private var styledReader: some View {
        let palette = settings.value.palette
        return readerSurface(palette)
            .readerKeyboardShortcuts(keyboardShortcuts)
            .background(palette.background.ignoresSafeArea())
            .tint(palette.accent)
            .environment(\.colorScheme, palette.isDark ? .dark : .light)
            .readerChrome(chrome, autoHide: settings.value.reader.autoHideChrome, blocked: chromeBlocked)
            .readerKeepsScreenAwake(
                settings.value.reader.keepScreenAwake,
                duringSpeech: model.speech.isSpeaking && settings.value.reader.speechKeepsScreenAwake
            )
    }

    private var interactiveReader: some View {
        styledReader
            .readerBookmarks(library: library, bookID: model.selection.id, publish: updateBookmarks)
            .readerAnnotationActions(annotations, book: model.selection.book, library: library)
            .opensReaderAnnotation(bookID: model.selection.id, when: model.canJumpToSavedLocation) { model.go(to: $0) }
            .readerEndOfBookDetails(model.selection.book) { model.go(chapter: 0, target: .progress(0)) }
            .onChange(of: needsChrome) { _, needed in
                if needed { chrome.show() }
            }
            .background {
                EPUBPageTurnObserver(model: model) { old, new in
                    if old.count == new.count, old.index != new.index, !chromeBlocked, !model.speech.isActive,
                       settings.value.reader.autoHideChrome, scenePhase == .active {
                        chrome.hide()
                    }
                }
            }
            .overlay { zoomOverlay }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.zoom?.id)
    }

    @ViewBuilder
    private var zoomOverlay: some View {
        if let zoom = model.zoom {
            ZoomableImageSheet(item: zoom, select: model.selectZoomImage(at:)) {
                model.dismissZoom(exitBehavior: settings.value.reader.imageGalleryExitBehavior)
            }
            .transition(.opacity)
            .onAppear { zoomVisible = true }
            .onDisappear { zoomVisible = false }
        }
    }

    private var readerTrackingProgress: some View {
        interactiveReader
            .task {
                if !Task.isCancelled { model.start(mode: settings.value.epubRenderMode) }
            }
            .onChange(of: settings.value.epubRenderMode) { _, mode in model.setRenderMode(mode) }
            .onChange(of: model.display?.token) { _, _ in annotationSelection = nil }
            .onChange(of: ReaderPowerPolicy.shared.assessment) { _, _ in model.powerPolicyDidChange() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { model.resetReadingPaceSample() }
            }
            .onChange(of: paceSamplingBlocked) { _, blocked in
                if blocked { model.resetReadingPaceSample() }
            }
    }

    private var sessionReader: some View {
        readerTrackingProgress
            .onChange(of: model.session.notice) { _, notice in
                if notice != nil { pendingBookmark = nil }
            }
            .onChange(of: model.activeFootnote?.id) { _, id in
                if id != nil { playHaptic(.quickAction) }
            }
            .onChange(of: autoScrollSuspended, initial: true) { _, suspended in
                model.setAutoScrollSuspended(suspended)
            }
            .onChange(of: settings.value.autoScroll.pointsPerSecond) { _, speed in
                model.autoScroll.setSpeed(speed)
            }
            .onChange(of: settings.value.readingMode) { _, mode in
                if mode == .paged { model.stopAutoScroll() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                model.didReceiveMemoryWarning()
            }
            .onDisappear { rsvpTask?.cancel(); model.close() }
    }

    private var readerWithPresentations: some View {
        sessionReader
            .sheet(item: $sheet, onDismiss: dismissSheet) { presentation in
                sheetContent(presentation)
                    .onAppear { sheetVisible = true }
            }
            .sheet(
                item: Binding(get: { model.activeFootnote }, set: { model.activeFootnote = $0 }),
                onDismiss: { keyFocusRevision += 1 }
            ) { footnote in
                footnoteSheet(footnote)
            }
            .alert(
                isMissingPremiumVoiceAlert ? LocalizedStringKey("프리미엄 음성 필요") : LocalizedStringKey("읽기 기록"),
                isPresented: noticePresented
            ) {
                if isMissingPremiumVoiceAlert, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("iOS 설정 열기") {
                        model.speech.clearMissingPremiumVoiceNotice()
                        openURL(url)
                    }
                }
                Button("확인", role: .cancel) { model.speech.clearMissingPremiumVoiceNotice() }
            } message: {
                Text(model.session.notice ?? "")
            }
            .fullScreenCover(item: $rsvpSession, onDismiss: { keyFocusRevision += 1 }) { session in
                RSVPReaderOverlay(
                    text: session.text, startingUTF16Offset: session.offset, palette: settings.value.palette,
                    settings: Binding(get: { settings.value.rsvp }, set: { settings.value.rsvp = $0 })
                ) { exitOffset in
                    model.commitRSVPExit(utf16Offset: exitOffset)
                }
            }
    }

    private var noticePresented: Binding<Bool> {
        Binding(
            get: { model.session.notice != nil && sheet == nil && model.activeFootnote == nil && !showsTranslation },
            set: {
                if !$0 {
                    model.session.notice = nil
                    model.speech.clearMissingPremiumVoiceNotice()
                }
            }
        )
    }

    private func dismissSheet() {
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
        case .quickSettings:
            ReaderQuickSettingsSheet(
                settings: Binding(get: { settings.value }, set: { settings.value = $0 }),
                mode: .epub, onOpenAllSettings: {
                    opensFullSettings = true
                    sheet = nil
                }, onInteraction: { chrome.noteInteraction() }
            )
        case .pronunciation:
            TTSPronunciationSheet(speech: Binding(get: { settings.value.speech }, set: { settings.value.speech = $0 }))
        case .goTo:
            if let book = model.book {
                ReaderGoToSheet(kinds: [.chapter(total: book.chapterCount), .percent], onCancel: { sheet = nil }) { target in
                    sheet = nil
                    switch target {
                    case let .index(chapter):
                        let location = EPUBLocation(chapterIndex: chapter, chapterProgress: 0)
                        model.open(EPUBQuickJump(location: location, bookmark: nil))
                    case let .fraction(fraction): model.go(toBookFraction: fraction)
                    }
                }
            }
        case .navigation:
            navigationSheet.readerSheetChrome { sheet = nil }
        case .search:
            EPUBSearchPanel(
                model: model, recordsHistory: !model.selection.book.isSecretVault, initialQuery: pendingSearchQuery
            ) { result in
                model.open(result)
                sheet = nil
            }
            .navigationTitle("본문 검색")
            .readerSheetChrome { sheet = nil }
        case .settings:
            settingsSheet.readerSheetChrome { sheet = nil }
        }
    }

    private func footnoteSheet(_ footnote: EPUBFootnotePresentation) -> some View {
        EPUBFootnoteSheet(
            preview: footnote.preview, palette: settings.value.palette, isSensitive: model.selection.book.isSecretVault,
            onCopy: {
                toast.show(String(localized: "각주를 복사했어요"), systemImage: "doc.on.doc")
                playHaptic(.success)
            }, onJumpToTarget: {
                model.activeFootnote = nil
                model.followLink(footnote.url, from: footnote.sourceChapter)
            }
        )
        .overlay { ReaderToastOverlay(controller: toast) }
    }

    private var commandHandler: ReaderCommandHandler {
        ReaderCommandHandler(
            turn: { step in
                guard pageKeysEnabled, !presentationActive, !scrubbing else { return false }
                return model.turnPage(step)
            },
            toggleAutoScroll: {
                guard showsAutoScroll, !presentationActive, canToggleAutoScroll,
                      model.hasAutoScroll || pro.allows(.smoothAutoScroll) else { return false }
                setAutoScrollEnabled(!model.hasAutoScroll)
                return true
            },
            toggleTTS: {
                guard !presentationActive,
                      model.speech.isActive || (model.canNavigate && model.chapterStatus == .shown) else { return false }
                model.startReadAloud(focus: nativeKeyFocus)
                return true
            },
            addBookmark: {
                guard !presentationActive, canToggleBookmark else { return false }
                let intent = ReaderBookmarkIntent(position: model.location.packed, bookmarks: bookmarks)
                if !intent.isRemoval { toggleBookmark(intent) }
                return true
            },
            rightToLeft: { rightToLeft },
            status: {
                ReaderCommandStatusInputs(
                    title: model.selection.book.title, progress: model.book == nil ? nil : model.bookFraction,
                    isSecretVault: model.selection.book.isSecretVault, isSpeaking: model.speech.isSpeaking,
                    isSpeechActive: model.speech.isActive, isAutoScrolling: model.hasAutoScroll
                )
            }
        )
    }

    private var navigationSheet: some View {
        ReaderNavigationSheet(
            library: library, book: model.selection.book, annotations: annotations,
            jumpToBookmark: { bookmark in
                sheet = nil
                model.jump(to: bookmark)
            },
            removeBookmark: { model.session.deleteBookmark($0) },
            jumpToAnnotation: { annotation in
                sheet = nil
                model.jump(to: annotation)
            }
        ) {
            EPUBContentsList(rows: model.book?.toc ?? [], currentChapter: model.shownChapter) { row in
                guard model.canJumpToSavedLocation else { return }
                sheet = nil
                if model.showsRawMarkdown { model.setShowsRawMarkdown(false) }
                model.open(row)
            }
        }
    }

    private var settingsSheet: some View {
        Form {
            ViewerSettingsFields(store: settings, showsReadingMode: true, format: model.selection.book.format)
        }
        .navigationTitle("보기 설정")
    }

    private var pageKeysEnabled: Bool {
        scenePhase == .active && !presentationActive && annotationSelection == nil && !model.showsRawMarkdown
    }

    private var keyboardShortcuts: ReaderKeyboardShortcuts {
        guard !presentationActive, !scrubbing else { return .init() }
        let canAct = pageKeysEnabled && model.canNavigate
        return ReaderKeyboardShortcuts(
            openSearch: canAct ? { sheet = .search } : nil,
            toggleBookmark: canAct && canToggleBookmark ? {
                toggleBookmark(ReaderBookmarkIntent(position: model.location.packed, bookmarks: bookmarks))
            } : nil,
            openNavigation: { sheet = .navigation },
            increaseFont: canAct ? { changeFontSize(by: 1) } : nil,
            decreaseFont: canAct ? { changeFontSize(by: -1) } : nil,
            resetFont: canAct ? { changeFontSize(by: nil) } : nil,
            dismissOverlay: escapeAction
        )
    }

    private var escapeAction: (() -> Void)? {
        if model.inlineSearch.isPresented {
            return {
                clearAnnotationSelection()
                model.clearSearch()
            }
        }
        if annotationSelection != nil { return { clearAnnotationSelection() } }
        return chrome.isVisible && !chrome.isPinned ? { chrome.hide() } : nil
    }

    private func changeFontSize(by amount: Double?) {
        if let amount {
            settings.value.text.stepFontSize(amount)
        } else {
            settings.value.text.fontSize = ViewerSettings.Text.defaultFontSize
        }
        chrome.noteInteraction()
    }

    private var rightToLeft: Bool {
        model.turnsPagesRightToLeft(verticalWriting: settings.value.text.writingDirection.turnsPagesRightToLeft)
    }

    private var chapterFailed: Bool {
        if case .failed = model.chapterStatus { return true }
        return false
    }

    private var needsChrome: Bool {
        model.loadError != nil || chapterFailed || model.showsRawMarkdown
    }

    private var presentationActive: Bool {
        chrome.isMoreMenuPresented || hasOtherPresentation
    }

    private var hasOtherPresentation: Bool {
        sheet != nil || sheetVisible || model.zoom != nil || zoomVisible
            || rsvpSession != nil || model.session.notice != nil || annotations.hasPresentation || showsTranslation
            || upgrade != nil || model.activeFootnote != nil
    }

    private var chromeBlocked: Bool {
        presentationActive || model.book == nil || scrubbing || needsChrome || annotationSelection != nil
    }

    private var showsAutoScroll: Bool { settings.value.readingMode == .scroll }
    private var showsFullChrome: Bool { chrome.isVisible && !model.hidesChromeForAutoScroll }
    private var showsSpeechBar: Bool { model.speech.isActive && showsFullChrome }
    private var showsAnnotationSelectionMenu: Bool {
        annotationSelection != nil && !model.speech.isActive && !presentationActive && !model.showsRawMarkdown
    }
    private var showsFloatingControls: Bool {
        !scrubbing && !presentationActive && annotationSelection == nil && !model.showsRawMarkdown
    }
    private var paceSamplingBlocked: Bool { presentationActive || scrubbing || model.speech.isActive || model.hasAutoScroll }
    private var autoScrollSuspended: Bool {
        chrome.isMoreMenuPresented || autoScrollStartBlocked
    }
    private var autoScrollStartBlocked: Bool {
        scenePhase != .active || hasOtherPresentation || scrubbing || needsChrome || annotationSelection != nil
            || model.speech.isActive
    }

    private func close() {
        model.close()
        dismiss()
    }

    private func readerSurface(_ palette: ReaderPalette) -> some View {
        GeometryReader { proxy in
            let safe = proxy.safeAreaInsets
            let footer = settings.value.reader.showStatusFooter
                ? ReaderStatusFooter.bottomGap(safeBottom: safe.bottom, dynamicTypeSize: dynamicTypeSize)
                    + ReaderStatusFooter.height(for: dynamicTypeSize)
                : 0
            let topInset = max(safe.top, 20)
            let speechMaxHeight = max(0, proxy.size.height / 2)
            let bottomInset = model.speech.isActive
                ? safe.bottom + (showsSpeechBar ? min(speechBarHeight, speechMaxHeight) : 0)
                : max(safe.bottom, footer)
            let screen = CGSize(width: proxy.size.width, height: proxy.size.height + safe.top + safe.bottom)
            let viewport = CGRect(
                x: 0, y: topInset, width: screen.width,
                height: max(0, screen.height - topInset - bottomInset)
            )
            ZStack {
                content(palette)
                    .readerReadingGuide(
                        enabled: settings.value.reader.readingGuideEnabled,
                        dimming: settings.value.reader.readingGuideDimming, palette: palette,
                        onTap: { handleSurfaceTap($0, viewport: viewport, safeTop: safe.top) }
                    )
                    .ttsDimOverlay(active: model.speech.isSpeaking && settings.value.reader.speechDimScreen)
                    .overlay { ReaderComfortOverlay(comfort: settings.value.comfort) }
                    .modifier(ReaderEdgeBrightnessGestureModifier(
                        extraDimOpacity: Binding(
                            get: { settings.value.comfort.extraDimOpacity },
                            set: { settings.value.comfort.extraDimOpacity = $0 }
                        ),
                        enabled: settings.value.comfort.edgeBrightnessSwipeEnabled && settings.value.readingMode == .paged
                            && canAdjustReadingSurface && !pinching
                    ))
                    .simultaneousGesture(fontPinch, including: fontPinchEnabled ? .all : .none)
                    .overlay(alignment: .top) {
                        if fontPinchEnabled, pinching, pinchBaseSize != nil {
                            let size = settings.value.text.fontSize.formatted(.number.precision(.fractionLength(0...1)))
                            ReaderFloatingMetricHUD(systemImage: "textformat.size", label: String(localized: "\(size) pt"))
                                .padding(ReadingSpacing.gutter)
                        }
                    }
                    .onChange(of: pinching) { _, active in
                        if !active { pinchBaseSize = nil }
                    }
                    .readerKeyCommands(
                        enabled: pageKeysEnabled && (!model.speech.isActive || model.speech.allowsManualPageTurn),
                        focusRevision: keyFocusRevision,
                        direction: rightToLeft ? .rightToLeft : .leftToRight
                    ) { step in
                        !nativeKeyFocus.ownsKeys && model.turnPage(step)
                    }
                    .padding(.top, topInset)
                    .padding(.bottom, bottomInset)
                    .ignoresSafeArea(.container, edges: .vertical)
                    .coordinateSpace(.named(ReaderSurfaceCoordinateSpace.name))
                if !chrome.isVisible {
                    edgeStrips(top: topInset, bottom: bottomInset, viewport: viewport, safeTop: safe.top)
                }
                chromeLayer(palette, safeBottom: safe.bottom, speechMaxHeight: speechMaxHeight)
                ReaderToastOverlay(controller: toast)
            }
        }
        .ignoresSafeArea(.keyboard)
        .onPreferenceChange(EPUBSpeechBarHeightKey.self) { [height = $speechBarHeight] in
            height.wrappedValue = $0
        }
    }

    private var canAdjustReadingSurface: Bool {
        model.canNavigate && model.chapterStatus == .shown && !presentationActive && !scrubbing && annotationSelection == nil
    }

    private var fontPinchEnabled: Bool { settings.value.comfort.pinchFontSizeEnabled && canAdjustReadingSurface }

    private var fontPinch: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, active, _ in active = true }
            .onChanged { value in
                guard fontPinchEnabled else { return }
                let current = settings.value.text.fontSize
                let base = pinchBaseSize ?? current
                pinchBaseSize = base
                let size = PinchFontSizeMath.scaledFontSize(
                    baseSize: base, magnification: Double(value.magnification), range: ViewerSettings.Text.fontSizeRange
                )
                guard size != current else { return }
                settings.value.text.fontSize = size
                playHaptic(.sliderChapterTick)
            }
    }

    private func edgeStrips(top: CGFloat, bottom: CGFloat, viewport: CGRect, safeTop: CGFloat) -> some View {
        VStack(spacing: 0) {
            edgeStrip(viewport: viewport, safeTop: safeTop).frame(height: top)
            Spacer(minLength: 0).allowsHitTesting(false)
            edgeStrip(viewport: viewport, safeTop: safeTop).frame(height: bottom)
        }
        .ignoresSafeArea(.container, edges: .vertical)
        .coordinateSpace(.named(ReaderSurfaceCoordinateSpace.name))
    }

    private func edgeStrip(viewport: CGRect, safeTop: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(coordinateSpace: NamedCoordinateSpace.named(ReaderSurfaceCoordinateSpace.name))
                .onEnded { handleSurfaceTap($0.location, viewport: viewport, safeTop: safeTop) })
            .accessibilityHidden(true)
    }

    private func handleSurfaceTap(_ point: CGPoint, viewport: CGRect, safeTop: CGFloat) {
        guard pageKeysEnabled, model.loadError == nil else { return }
        if model.interruptAutoScrollDwell() {
            chrome.show()
            return
        }
        if model.hasAutoScroll || (model.speech.isActive && !model.speech.allowsManualPageTurn) {
            chrome.toggle()
            return
        }
        if !chrome.isVisible, point.y < safeTop, point.x > viewport.width / 3, point.x < viewport.width * 2 / 3 {
            chrome.show()
            return
        }
        let inPage = CGPoint(
            x: min(max(point.x - viewport.minX, 0), viewport.width),
            y: min(max(point.y - viewport.minY, 0), viewport.height)
        )
        let reader = settings.value.reader
        switch ReaderTapZone.classify(
            inPage, in: viewport.size, reversed: reader.reverseTapZones != rightToLeft, layout: reader.tapZoneLayout
        ) {
        case .toggleChrome: chrome.toggle()
        case .previous: model.turnPage(-1)
        case .next: model.turnPage(1)
        }
    }

    private func chromeLayer(_ palette: ReaderPalette, safeBottom: CGFloat, speechMaxHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if showsFloatingControls {
                floatingControls(palette)
            }
            if showsFullChrome && model.book != nil && !model.showsRawMarkdown && !showsAnnotationSelectionMenu {
                EPUBReaderProgressControls(
                    model: model, paged: settings.value.readingMode == .paged,
                    showsQuickNavigation: settings.value.reader.showQuickNavigationButtons,
                    bookmarks: bookmarks, palette: palette, hapticsEnabled: settings.value.comfort.hapticsEnabled,
                    scrubbing: $scrubbing,
                    noteInteraction: { [chrome] in chrome.noteInteraction() },
                    onTapPosition: { sheet = .goTo }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            if showsSpeechBar {
                ViewThatFits(in: .vertical) {
                    speechControls(palette)
                    ScrollView { speechControls(palette) }
                }
                .frame(maxHeight: speechMaxHeight)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: EPUBSpeechBarHeightKey.self, value: proxy.size.height)
                    }
                }
            }
            if model.autoScroll.isActive {
                SmoothAutoScrollControlBar(controller: model.autoScroll, palette: palette) {
                    settings.value.autoScroll.pointsPerSecond = $0
                }
                .padding(ReadingSpacing.compact)
            }
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            VStack(alignment: .trailing, spacing: 0) {
                topBar(palette).readerTopBarVisibility(showsFullChrome)
                if showsFullChrome {
                    bookmarkCorner(palette)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !showsFullChrome { bookmarkCorner(palette) }
            }
        }
        .overlay(alignment: .bottom) {
            if !model.autoScroll.isActive && settings.value.reader.showStatusFooter && !chrome.isVisible && !model.speech.isActive
                        && model.book != nil && !model.showsRawMarkdown && !showsAnnotationSelectionMenu {
                EPUBReaderStatusFooter(model: model, palette: palette)
                    .offset(y: safeBottom - ReaderStatusFooter.bottomGap(
                        safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize
                    ))
                    .transition(.opacity)
            }
        }
    }

    private func speechControls(_ palette: ReaderPalette) -> some View {
        TTSControlBar(reader: model.speech, palette: palette, onOpenPronunciation: { sheet = .pronunciation })
    }

    private func floatingControls(_ palette: ReaderPalette) -> some View {
        let jumpDirection = settings.value.comfort.showsJumpReturn ? model.jumpReturnDirection : nil
        return VStack(spacing: ReadingSpacing.compact) {
            if model.inlineSearch.isPresented {
                ReaderInlineSearchBar(
                    state: model.inlineSearch, hapticsEnabled: settings.value.comfort.hapticsEnabled,
                    onPrevious: { model.stepSearch(-1) }, onNext: { model.stepSearch(1) },
                    onOpenResults: { sheet = .search }, onClose: {
                        clearAnnotationSelection()
                        model.clearSearch()
                    }
                )
            }
            if !showsFullChrome && model.speech.isActive {
                TTSMiniPlayerPill(
                    isPaused: model.speech.isPaused, rate: model.speech.rate, sleepDeadline: model.speech.sleepDeadline,
                    palette: palette, hapticsEnabled: settings.value.comfort.hapticsEnabled,
                    onTogglePlayback: model.speech.toggle,
                    onCycleRate: {
                        let next = model.speech.rate + TTSReaderController.rateStep
                        let range = TTSReaderController.rateRange
                        model.speech.setRate(next > range.upperBound ? range.lowerBound : next)
                    },
                    onExpand: { chrome.show() }, onStop: model.speech.stop
                )
            }
            if let direction = jumpDirection {
                ReaderJumpReturnButton(
                    direction: direction, palette: palette,
                    historyLabels: model.jumpHistoryLabels,
                    onSelectHistory: { index in
                        chrome.noteInteraction()
                        model.selectJumpHistory(index)
                    },
                    onClearHistory: {
                        chrome.noteInteraction()
                        model.clearJumpHistory()
                    }
                ) {
                    chrome.noteInteraction()
                    model.returnFromJump()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, ReadingSpacing.item)
        .padding(.bottom, model.inlineSearch.isPresented || model.speech.isActive || jumpDirection != nil
                 ? ReadingSpacing.compact : 0)
        .padding(.bottom, !chrome.isVisible && !model.speech.isActive && !model.autoScroll.isActive
                 && settings.value.reader.showStatusFooter ? ReaderStatusFooter.height(for: dynamicTypeSize) : 0)
    }

    private var readAloudAccessibilityValue: String {
        guard model.speech.isActive else { return String(localized: "꺼짐") }
        return model.speech.isPaused ? String(localized: "일시 정지됨") : String(localized: "재생 중")
    }

    private var readAloudAccessibilityHint: String {
        model.speech.isActive
            ? String(localized: "현재 본문을 음성으로 읽어 주고 있어요.")
            : String(localized: "지금 보이는 위치부터 음성으로 읽어 줘요.")
    }

    private var canToggleAutoScroll: Bool {
        model.hasAutoScroll || canStartAutoScroll
    }

    private var canStartAutoScroll: Bool {
        !model.hasAutoScroll && showsAutoScroll && model.canAutoScroll && !autoScrollStartBlocked
            && !ReaderPowerPolicy.shared.critical
    }

    private var canStartRSVP: Bool {
        model.canNavigate && model.chapterStatus == .shown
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
            let enable = !model.hasAutoScroll
            actions.append(ReaderMenuAction(
                title: enable ? String(localized: "자동 스크롤 시작") : String(localized: "자동 스크롤 중지"),
                systemImage: "arrow.down.to.line", isEnabled: !enable || canStartAutoScroll
            ) {
                setAutoScrollEnabled(enable)
            })
        }
        actions.append(ReaderMenuAction(
            title: String(localized: "빠르게 읽기"), systemImage: "bolt", isEnabled: canStartRSVP, action: openRSVP
        ))
        actions.append(ReaderMenuAction(
            title: String(localized: "AI 번역"), systemImage: "character.bubble", isEnabled: canStartRSVP,
            hint: String(localized: "지금 읽는 부분을 번역해 원문과 함께 보여 줘요.")
        ) {
            chrome.noteInteraction()
            pro.run(.onDeviceAI) { showsTranslation = true }
        })
        if model.isMarkdownBook && model.book != nil {
            let raw = model.showsRawMarkdown
            actions.append(ReaderMenuAction(
                title: raw ? String(localized: "서식 보기") : String(localized: "원문 보기"),
                systemImage: raw ? "doc.richtext" : "doc.plaintext",
                hint: raw ? String(localized: "렌더링된 Markdown 화면으로 돌아가요.")
                    : String(localized: "Markdown 원문 텍스트를 표시해요.")
            ) {
                model.setShowsRawMarkdown(!raw)
                chrome.noteInteraction()
            })
        }
        return actions
    }

    private var bookmarkToggle: ReaderBookmarkToggle {
        ReaderBookmarkToggle(
            position: model.location.packed, bookmarks: bookmarks, isEnabled: canToggleBookmark, perform: toggleBookmark
        )
    }

    private var canToggleBookmark: Bool { library.canWrite && canStartRSVP && pendingBookmark == nil }

    @ViewBuilder
    private func bookmarkCorner(_ palette: ReaderPalette) -> some View {
        if settings.value.comfort.showsCornerBookmark && canStartRSVP && !model.showsRawMarkdown {
            let intent = ReaderBookmarkIntent(position: model.location.packed, bookmarks: bookmarks)
            ReaderBookmarkCornerTarget(
                isBookmarked: intent.isRemoval, showsUnmarkedIcon: showsFullChrome, accentColor: palette.accent
            ) {
                toggleBookmark(intent)
            }
            .disabled(!canToggleBookmark || presentationActive)
        }
    }

    private func toggleBookmark(_ intent: ReaderBookmarkIntent) {
        guard canToggleBookmark,
              let action = intent.revalidated(currentPosition: model.location.packed, bookmarks: bookmarks) else { return }
        pendingBookmark = action
        chrome.noteInteraction()
        playHaptic(.bookmarkToggled)
        switch action {
        case .add: model.addBookmark()
        case let .remove(bookmarkID): model.session.deleteBookmark(bookmarkID)
        }
    }

    private func updateBookmarks(_ values: [Bookmark]) {
        bookmarks = values
        guard let pendingBookmark else { return }
        switch pendingBookmark {
        case let .add(position):
            guard values.contains(where: { $0.byteOffset == position }) else { return }
            toast.show(String(localized: "책갈피 추가됨"), systemImage: "bookmark.fill")
        case let .remove(id):
            guard !values.contains(where: { $0.id == id }) else { return }
            toast.show(String(localized: "책갈피 삭제됨"), systemImage: "bookmark")
        }
        self.pendingBookmark = nil
    }

    private func playHaptic(_ event: ReaderHaptics.Event) {
        ReaderHaptics.play(event, enabled: settings.value.comfort.hapticsEnabled)
    }

    private var readAloudAction: ReaderMenuAction {
        let active = model.speech.isActive
        let intent = ReaderSpeechIntent(isActive: active, isPaused: model.speech.isPaused)
        return ReaderMenuAction(
            title: String(localized: "읽어 주기"),
            systemImage: active ? "speaker.wave.2.fill" : "speaker.wave.2",
            isEnabled: active || canStartRSVP, hint: readAloudAccessibilityHint,
            speechIntent: intent
        ) {
            guard intent.canPerform(isActive: model.speech.isActive, isPaused: model.speech.isPaused),
                  intent != .start || canStartRSVP else { return }
            switch intent {
            case .start: model.startReadAloud(focus: nativeKeyFocus)
            case .pause: model.speech.pause()
            case .resume: model.speech.resume()
            }
            chrome.noteInteraction()
        }
    }

    private var readAloudButton: some View {
        let item = readAloudAction
        return Button(action: item.action) {
            ReaderTopBarIcon(title: "읽어 주기", systemImage: item.systemImage)
        }
        .disabled(!item.isEnabled)
        .accessibilityValue(readAloudAccessibilityValue)
        .accessibilityHint(readAloudAccessibilityHint)
    }

    private func topBar(_ palette: ReaderPalette) -> some View {
        ReaderTopBar(title: model.selection.book.title, palette: palette, close: close) {
            if !showsFloatingControls || !model.inlineSearch.isPresented {
                Button {
                    sheet = .search
                } label: {
                    ReaderTopBarIcon(title: "본문 검색", systemImage: "magnifyingglass")
                }
                .disabled(!model.canNavigate)
                .accessibilityHint("책 본문에서 낱말을 검색해요.")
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
                sheet = .quickSettings
            } label: {
                ReaderTopBarIcon(title: "보기 설정", systemImage: "textformat.size")
            }
            .accessibilityHint("글꼴, 글자 크기, 테마와 표시 방식을 바꿔요.")
            ReaderMoreMenu(palette: palette, chrome: chrome, actions: moreMenuActions)
        }
    }

    private func setAutoScrollEnabled(_ enable: Bool) {
        guard enable else {
            model.stopAutoScroll()
            chrome.noteInteraction()
            return
        }
        guard canStartAutoScroll else { return }
        chrome.noteInteraction()
        pro.run(.smoothAutoScroll) {
            model.setAutoScrollSuspended(false)
            _ = model.startAutoScroll(pointsPerSecond: settings.value.autoScroll.pointsPerSecond)
        }
    }

    private func openRSVP() {
        chrome.noteInteraction()
        guard pro.allows(.rsvp) else {
            pro.present(.rsvp)
            return
        }
        rsvpTask?.cancel()
        rsvpTask = Task {
            guard let loaded = await model.prepareRSVP(focus: nativeKeyFocus), !Task.isCancelled else { return }
            rsvpSession = RSVPSession(text: loaded.text, offset: loaded.offset)
        }
    }

    @ViewBuilder
    private func content(_ palette: ReaderPalette) -> some View {
        if let error = model.loadError {
            ScrollView {
                VStack(spacing: ReadingSpacing.item) {
                    EmptyState(title: "책을 열 수 없어요", message: LocalizedStringKey(error), systemImage: "book.closed")
                    Button("다시 시도", action: model.retry)
                        .buttonStyle(.bordered)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .accessibilityHint("책을 다시 불러와요.")
                }
                .foregroundStyle(palette.text)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(ReadingSpacing.gutter)
            }
            .frame(maxHeight: .infinity)
        } else if let book = model.book {
            let preferences = settings.value.epubPreferences
            EPUBWebView(
                model: model, server: book.server,
                style: EPUBReaderStyle(
                    settings: settings.value, textScale: textScale, reduceMotion: reduceMotion,
                    respectPublisherStyle: preferences.respectPublisherStyle, darkModeImageMode: preferences.darkModeImageMode,
                    footnotePopupEnabled: preferences.footnotePopupEnabled
                ),
                pageTurn: EPUBPageTurn(
                    settings: settings.value, textScale: textScale, allowsSpread: pro.allows(.twoPageSpread),
                    reduceMotion: reduceMotion
                ),
                background: UIColor(palette.background), nativeKeyFocus: nativeKeyFocus,
                annotations: annotations.entries, clearSelectionRevision: clearSelectionRevision,
                onAnnotationSelection: { annotationSelection = $0 },
                onAnnotationTap: { if !presentationActive { annotations.edit(id: $0) } },
                onChapterTurn: { step in
                    guard pageKeysEnabled, !model.speech.isActive || model.speech.allowsManualPageTurn else { return false }
                    return model.turnChapter(step)
                },
                onToggleChrome: { if model.interruptAutoScrollDwell() { chrome.show() } else { chrome.toggle() } }
            )
            .id(ObjectIdentifier(book.server))
            .allowsHitTesting(!model.showsRawMarkdown && (!model.speech.isActive || model.speech.allowsManualPageTurn))
            .accessibilityHidden(model.showsRawMarkdown)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .mask {
                Rectangle().autoScrollEdgeFade(
                    isActive: showsAutoScroll && model.autoScroll.isActive && !model.autoScroll.isPaused
                        && settings.value.autoScroll.edgeFadeEnabled
                )
            }
            .overlay {
                if model.speech.isActive && !model.speech.allowsManualPageTurn && !model.showsRawMarkdown {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { chrome.toggle() }
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if !model.showsRawMarkdown { chapterOverlay(palette) }
            }
            .overlay(alignment: .bottom) {
                if let selection = annotationSelection, showsAnnotationSelectionMenu {
                    HStack(spacing: 0) {
                        AnnotationSelectionMenu(
                            canAnnotate: library.canWrite,
                            highlight: { color in
                                clearAnnotationSelection()
                                annotations.highlight(selection, color: color, book: model.selection.book, library: library)
                            },
                            note: {
                                clearAnnotationSelection()
                                annotations.draft = AnnotationDraft(selection)
                            },
                            lookup: {
                                clearAnnotationSelection()
                                annotations.lookUp(selection.text)
                            },
                            cancel: clearAnnotationSelection
                        )
                        if model.canNavigate, let query = ReaderSelectionSearch.query(from: selection.text) {
                            Button {
                                clearAnnotationSelection()
                                pendingSearchQuery = query
                                sheet = .search
                            } label: {
                                Image(systemName: "magnifyingglass")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .foregroundStyle(.primary)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.trailing, 8)
                            .accessibilityLabel("이 책에서 찾기")
                        }
                    }
                }
            }
            .overlay {
                if model.showsRawMarkdown {
                    RawMarkdownSourceView(
                        text: model.rawMarkdownSource,
                        isLoading: model.isLoadingRawMarkdown,
                        error: model.rawMarkdownError,
                        isSecretVault: model.selection.book.isSecretVault,
                        palette: palette,
                        fontSize: settings.value.text.fontSize,
                        lineHeightMultiple: settings.value.text.lineHeightMultiple,
                        reload: { model.reloadRawMarkdown() },
                        closeRaw: { model.setShowsRawMarkdown(false) }
                    )
                }
            }
        } else {
            ProgressView("책을 여는 중…")
                .foregroundStyle(palette.text)
                .frame(maxHeight: .infinity)
                .accessibilityLabel("책을 여는 중이에요")
        }
    }

    private func clearAnnotationSelection() {
        annotationSelection = nil
        clearSelectionRevision &+= 1
    }

    @ViewBuilder
    private func chapterOverlay(_ palette: ReaderPalette) -> some View {
        switch model.chapterStatus {
        case .shown:
            EmptyView()
        case .loading:
            Group {
                if showLoadingIndicator {
                    ProgressView("불러오는 중…")
                        .padding(ReadingSpacing.item)
                        .background(palette.background, in: Capsule())
                        .foregroundStyle(palette.text)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, ReadingSpacing.item)
                        .allowsHitTesting(false)
                        .accessibilityLabel("장을 불러오는 중이에요")
                }
            }
            .task(id: model.display?.token) {
                showLoadingIndicator = false
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled, model.chapterStatus == .loading {
                    showLoadingIndicator = true
                }
            }
            .onDisappear { showLoadingIndicator = false }
        case let .failed(message):
            ScrollView {
                VStack(spacing: ReadingSpacing.item) {
                    EmptyState(title: "이 장을 표시할 수 없어요", message: LocalizedStringKey(message), systemImage: "doc.badge.ellipsis")
                    Button("다시 시도", action: model.reloadChapter)
                        .buttonStyle(.bordered)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .accessibilityHint("이 장을 다시 불러와요.")
                    if model.textFallbackOffered {
                        Button {
                            settings.value.epubRenderMode = .textOnly
                        } label: {
                            Text("글자만 보기로 읽기")
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minHeight: ReadingSpacing.minTouchTarget)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityHint("서식을 단순화해 글자만 표시해요.")
                    }
                }
                .foregroundStyle(palette.text)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(ReadingSpacing.gutter)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.background)
        }
    }

}

@MainActor
private struct EPUBReaderProgressControls: View {
    let model: EPUBViewerViewModel
    let paged: Bool
    let showsQuickNavigation: Bool
    let bookmarks: [Bookmark]
    let palette: ReaderPalette
    let hapticsEnabled: Bool
    @Binding var scrubbing: Bool
    let noteInteraction: () -> Void
    let onTapPosition: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var scrubFraction = 0.0

    var body: some View {
        let count = model.book?.chapterCount ?? 0
        let position = positionDescription(count: count, previewFraction: scrubbing ? scrubFraction : nil)
        let quick = quickNavigationShown
        return VStack(spacing: 2) {
            HStack(spacing: ReadingSpacing.compact) {
                if quick { quickJumpButton(step: -1, palette: palette) }
                bookSlider(position, count: count)
                if quick { quickJumpButton(step: 1, palette: palette) }
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            ReaderScrubberBar.positionReadout(onTapPosition: onTapPosition) {
                positionSummary(position, palette: palette)
            }
            .disabled(!model.canNavigate)
        }
        .padding(.horizontal, ReadingSpacing.item)
        .padding(.vertical, ReadingSpacing.tight)
        .foregroundStyle(palette.text)
        .readerHUDSurface(palette, edge: .bottom, speechActive: model.speech.isActive)
        .onDisappear { scrubbing = false }
    }

    private var quickNavigationShown: Bool {
        guard showsQuickNavigation, let book = model.book else { return false }
        return book.sectionStarts.count > 1 || !bookmarks.isEmpty
    }

    private struct PositionDescription {
        let title: String
        let metrics: String
        let spoken: String
    }

    private func positionDescription(count: Int, previewFraction: Double?) -> PositionDescription {
        let chapter: Int
        let bookPage: EPUBPageState?
        let chapterPage: EPUBPageState?
        let fraction: Double
        let title: String
        if let previewFraction {
            let target = EPUBLocation(bookFraction: previewFraction, chapterCount: count)
            let titles = model.book?.server.chapterTitles ?? []
            chapter = target.chapterIndex
            bookPage = model.estimatedBookPage(for: target)
            chapterPage = chapter == model.shownChapter
                ? model.expectedPage(forChapterProgress: target.chapterProgress).map {
                    EPUBPageState(index: $0, count: model.page.count)
                }
                : nil
            fraction = previewFraction
            title = titles.indices.contains(chapter) ? titles[chapter] : ""
        } else {
            chapter = model.shownChapter ?? 0
            bookPage = model.bookPage
            chapterPage = model.page
            fraction = model.bookFraction
            title = model.currentChapterTitle
        }
        let metrics: String
        if let bookPage, bookPage.count > 0 {
            metrics = ReaderScrubberLabel.pages(
                bookPage.index + 1, total: bookPage.count, estimated: count > 1 || chapterPage?.count != bookPage.count
            )
        } else if let chapterPage, chapterPage.count > 0 {
            metrics = ReaderScrubberLabel.pages(chapterPage.index + 1, total: chapterPage.count)
        } else if count > 0 {
            metrics = String(localized: "\(chapter + 1) / \(count)장")
        } else {
            metrics = ReaderScrubberLabel.percent(fraction)
        }
        return PositionDescription(
            title: title, metrics: metrics, spoken: title.isEmpty ? metrics : "\(title), \(metrics)"
        )
    }

    private func bookSlider(_ position: PositionDescription, count: Int) -> some View {
        ReaderScrubberBar(
            value: Binding(
                get: { scrubbing ? scrubFraction : model.bookFraction },
                set: { value in
                    if scrubbing {
                        scrubFraction = value
                    } else {
                        model.go(toBookFraction: value)
                        noteInteraction()
                    }
                }
            ),
            chapterStarts: model.book?.chapterStarts ?? [],
            accentColor: palette.accent, trackColor: palette.chromeBorder, hapticsEnabled: hapticsEnabled,
            previewDetail: { positionDescription(count: count, previewFraction: $0).metrics },
            onEditingChanged: { editing in
                if editing {
                    scrubFraction = model.bookFraction
                } else if scrubbing {
                    model.go(toBookFraction: scrubFraction)
                    noteInteraction()
                }
                scrubbing = editing
            }
        )
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .disabled(!model.canNavigate)
        .accessibilityLabel("읽는 위치")
        .accessibilityValue(Text(verbatim: position.spoken))
        .accessibilityHint(paged ? "위아래로 쓸어 한 쪽씩 이동해요." : "위아래로 쓸어 한 화면씩 이동해요.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.adjustPosition(1)
            case .decrement: model.adjustPosition(-1)
            @unknown default: return
            }
            noteInteraction()
        }
    }

    private func positionSummary(_ position: PositionDescription, palette: ReaderPalette) -> some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let layout = large
            ? AnyLayout(VStackLayout(spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: ReadingSpacing.tight))
        return layout {
            if !position.title.isEmpty {
                Text(position.title)
                    .lineLimit(large ? nil : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
            }
            Text(verbatim: position.metrics)
                .monospacedDigit()
                .lineLimit(large ? nil : 1)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: !large, vertical: true)
                .layoutPriority(1)
        }
        .font(ReadingTypography.label)
        .foregroundStyle(palette.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: position.spoken))
    }

    private func quickJumpButton(step: Int, palette: ReaderPalette) -> some View {
        let jump = model.quickJump(step: step, bookmarks: bookmarks)
        return Button {
            guard let jump else { return }
            model.open(jump)
            noteInteraction()
        } label: {
            Image(systemName: step < 0 ? "chevron.backward.to.line" : "chevron.forward.to.line")
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(jump == nil || !model.canNavigate)
        .accessibilityLabel(step < 0 ? "이전 장이나 책갈피" : "다음 장이나 책갈피")
        .accessibilityHint(quickJumpHint(jump, step: step))
    }

    private func quickJumpHint(_ jump: EPUBQuickJump?, step: Int) -> String {
        guard let jump else {
            return step < 0 ? String(localized: "앞쪽에는 이동할 장이나 책갈피가 없어요.") : String(localized: "뒤쪽에는 이동할 장이나 책갈피가 없어요.")
        }
        let titles = model.book?.server.chapterTitles ?? []
        let chapter = jump.location.chapterIndex
        let title = titles.indices.contains(chapter) ? titles[chapter] : String(localized: "\(chapter + 1)번째 장")
        return jump.bookmark != nil ? String(localized: "‘\(title)’에 있는 책갈피로 이동해요.") : String(localized: "‘\(title)’의 처음으로 이동해요.")
    }
}

@MainActor
private struct EPUBReaderStatusFooter: View {
    let model: EPUBViewerViewModel
    let palette: ReaderPalette

    var body: some View {
        ReaderStatusFooter(text: text, palette: palette, etaText: etaText)
    }

    private var etaText: String? {
        guard let chapter = model.shownChapter else { return nil }
        let progress = min(max(model.chapterProgress, 0), 1)
        return model.estimatedReadingETA(for: EPUBLocation(chapterIndex: chapter, chapterProgress: progress))
            .map(ReaderETALabel.format)
    }

    private var text: String {
        let count = model.book?.chapterCount ?? 0
        let chapter = (model.shownChapter ?? 0) + 1
        let percent = Int((model.bookFraction * 100).rounded(.down))
        if let bookPage = model.bookPage, bookPage.count > 0 {
            return String(localized: "\(bookPage.index + 1) / \(bookPage.count)쪽 · \(chapter) / \(count)장 · \(percent)%")
        }
        return String(localized: "\(chapter) / \(count)장 · \(percent)%")
    }
}

@MainActor
private struct EPUBPageTurnObserver: View {
    let model: EPUBViewerViewModel
    let changed: (EPUBPageState, EPUBPageState) -> Void

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: model.page) { old, new in changed(old, new) }
    }
}

@MainActor
private struct EPUBContentsList: View {
    let rows: [EPUBTOCRow]
    let currentChapter: Int?
    let jump: (EPUBTOCRow) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""

    var body: some View {
        let canFilter = rows.count >= 8
        let term = canFilter ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let visibleRows = term.isEmpty ? rows : matchingRows(term)
        VStack(spacing: 0) {
            if canFilter { contentsFilter }
            contentsList(visibleRows)
                .scrollDismissesKeyboard(.interactively)
                .overlay {
                    if rows.isEmpty {
                        EmptyState(
                            title: "목차가 없어요",
                            message: "이 책에는 목차 정보가 들어 있지 않아요.",
                            systemImage: "list.bullet.indent"
                        )
                        .padding(ReadingSpacing.gutter)
                        .allowsHitTesting(false)
                    } else if visibleRows.isEmpty {
                        ContentUnavailableView("검색 결과가 없어요", systemImage: "magnifyingglass")
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private var contentsFilter: some View {
        HStack(spacing: ReadingSpacing.compact) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("장 제목 또는 번호 검색", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("검색어 지우기")
            }
        }
        .padding(.horizontal, ReadingSpacing.item)
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: ReadingSpacing.item))
        .padding(.horizontal, ReadingSpacing.gutter)
        .padding(.bottom, ReadingSpacing.compact)
    }

    private func matchingRows(_ term: String) -> [EPUBTOCRow] {
        let number = Int(term.folding(options: .widthInsensitive, locale: .current))
        return rows.filter { row in
            if let number, let chapter = row.chapterIndex, chapter + 1 == number { return true }
            return row.title.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                   locale: .current) != nil
        }
    }

    private func contentsList(_ visibleRows: [EPUBTOCRow]) -> some View {
        let maxDepth = dynamicTypeSize.isAccessibilitySize ? 3 : 6
        let indentStep = dynamicTypeSize.isAccessibilitySize ? ReadingSpacing.tight * 2 : ReadingSpacing.item
        return ScrollViewReader { proxy in
            List(visibleRows) { row in
                let isCurrent = row.chapterIndex != nil && row.chapterIndex == currentChapter
                Button {
                    jump(row)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: ReadingSpacing.item) {
                        Text(row.title)
                            .fontWeight(isCurrent ? .semibold : .regular)
                            .foregroundStyle(row.chapterIndex == nil ? ReadingColor.muted : ReadingColor.text)
                            .multilineTextAlignment(.leading)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if isCurrent {
                            Image(systemName: "book")
                                .foregroundStyle(ReadingColor.accent)
                                .accessibilityLabel("읽는 중")
                        }
                    }
                    .padding(.leading, CGFloat(min(row.depth, maxDepth)) * indentStep)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .disabled(row.chapterIndex == nil)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityHint(row.chapterIndex == nil ? "이동할 수 없는 항목이에요." : "눌러서 이 장으로 이동해요.")
                .id(row.id)
            }
            .onAppear {
                if let current = visibleRows.first(where: { $0.chapterIndex != nil && $0.chapterIndex == currentChapter }) {
                    proxy.scrollTo(current.id, anchor: .center)
                }
            }
        }
    }
}

private struct EPUBSpeechBarHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

@MainActor
private struct EPUBSearchPanel: View {
    let model: EPUBViewerViewModel
    var recordsHistory = true
    var initialQuery: String? = nil
    let open: (EPUBSearchResult) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""
    @ObservedObject private var history = ReaderSearchHistoryStore.shared
    private var hasHistory: Bool { recordsHistory && !history.entries.isEmpty }

    var body: some View {
        List {
            if hasHistory {
                ReaderSearchHistoryChips(
                    entries: history.entries, onSelect: submit, onRemove: history.remove, onClear: history.clear
                )
            }
            if model.isSearching {
                HStack(spacing: ReadingSpacing.item) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text("찾는 중…")
                        .foregroundStyle(ReadingColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("책 안에서 찾는 중이에요")
            } else if let message = model.searchMessage {
                Text(message)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
            }
            ForEach(model.searchGroups) { group in
                Section(group.title) {
                    ForEach(group.results) { result in
                        Button {
                            open(result)
                        } label: {
                            Text(highlighted(result.snippet))
                                .foregroundStyle(ReadingColor.text)
                                .multilineTextAlignment(.leading)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 4)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityHint("눌러서 해당 위치로 이동해요.")
                    }
                }
            }
        }
        .overlay {
            if !hasHistory && model.searchGroups.isEmpty && !model.isSearching && model.searchMessage == nil {
                EmptyState(
                    title: "본문 검색",
                    message: "찾을 낱말을 입력하고 키보드의 검색 버튼을 눌러 주세요.",
                    systemImage: "magnifyingglass"
                )
                .padding(ReadingSpacing.gutter)
                .allowsHitTesting(false)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "찾을 낱말")
        .onSubmit(of: .search) { submit(query) }
        .onAppear {
            if let initialQuery {
                submit(initialQuery)
            } else {
                query = model.searchQuery
            }
        }
    }

    private func submit(_ value: String) {
        query = value
        if recordsHistory { history.record(value) }
        if value.trimmingCharacters(in: .whitespacesAndNewlines) != model.searchQuery || model.searchGroups.isEmpty {
            model.search(value)
        }
    }

    private func highlighted(_ snippet: String) -> AttributedString {
        var text = AttributedString(snippet)
        let needle = model.searchQuery
        if !needle.isEmpty, let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            text[range].font = ReadingTypography.body.bold()
            text[range].foregroundColor = ReadingColor.accent
        }
        return text
    }
}

@MainActor
private struct RawMarkdownSourceView: View {
    let text: String?
    let isLoading: Bool
    let error: String?
    let isSecretVault: Bool
    let palette: ReaderPalette
    let fontSize: Double
    let lineHeightMultiple: Double
    let reload: () -> Void
    let closeRaw: () -> Void

    var body: some View {
        Group {
            if let error {
                ScrollView {
                    VStack(spacing: ReadingSpacing.item) {
                        EmptyState(
                            title: "원문을 불러올 수 없어요",
                            message: LocalizedStringKey(error),
                            systemImage: "doc.plaintext"
                        )
                        HStack(spacing: ReadingSpacing.compact) {
                            Button("다시 시도", action: reload)
                                .buttonStyle(.bordered)
                                .frame(minHeight: ReadingSpacing.minTouchTarget)
                            Button("서식 보기", action: closeRaw)
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: ReadingSpacing.minTouchTarget)
                        }
                    }
                    .foregroundStyle(palette.text)
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity)
                    .padding(ReadingSpacing.gutter)
                }
            } else if let text {
                ScrollView {
                    VStack(alignment: .leading, spacing: ReadingSpacing.item) {
                        Button("복사", systemImage: "doc.on.doc") {
                            ReaderClipboard.copy(text, isSensitive: isSecretVault)
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        sourceText(text)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, ReadingSpacing.gutter)
                    .padding(.vertical, ReadingSpacing.item)
                }
            } else if isLoading {
                ProgressView("원문을 불러오는 중…")
                    .foregroundStyle(palette.text)
            } else {
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
    }

    @ViewBuilder
    private func sourceText(_ text: String) -> some View {
        let source = Text(verbatim: text)
            .font(.system(size: CGFloat(fontSize), design: .monospaced))
            .lineSpacing(CGFloat(max(0, (lineHeightMultiple - 1) * fontSize)))
            .foregroundStyle(palette.text)
        if isSecretVault {
            source
        } else {
            source.textSelection(.enabled)
        }
    }
}
