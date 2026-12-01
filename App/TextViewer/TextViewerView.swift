import DesignSystem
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
    @State private var sheetVisible = false
    @State private var bookmarks: [Bookmark] = []
    @State private var keyFocusRevision = 0
    @State private var scrubbing = false
    @State private var annotations = ReaderAnnotations()
    @State private var autoScrollCarryFrom: Int?
    @State private var rsvpSession: RSVPSession?
    @State private var showsTranslation = false
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    /// Reading is never gated; only starting smooth auto-scroll, RSVP or translation is Pro.
    /// Translation is a new action and always follows the resolved entitlement.
    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true) }

    private enum Sheet: String, Identifiable {
        case navigation, settings, search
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
    /// CJK vertical writing: Core Text columns, pages turning right to left.
    private var verticalWriting: Bool { settings.value.text.writingDirection == .vertical }
    /// Vertical writing is always paged; its columns have no scrolling form.
    private var pagedReading: Bool { TextReaderSettingsObservers.readingMode(settings.value) == .paged }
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
        readerSurface(palette)
            .background(palette.background.ignoresSafeArea())
            .tint(palette.accent)
            .preferredColorScheme(palette.isDark ? .dark : .light)
            .readerChrome(chrome, autoHide: settings.value.reader.autoHideChrome, blocked: chromeBlocked)
            .readerKeepsScreenAwake(settings.value.reader.keepScreenAwake)
            .readerBookmarks(library: library, bookID: model.selection.id) { bookmarks = $0 }
            .readerAnnotationActions(annotations, book: model.selection.book, library: library)
            .opensReaderAnnotation(bookID: model.selection.id, when: model.canNavigate, jump: jumpToAnnotation)
            .task {
                if !Task.isCancelled {
                    model.start(
                        mode: TextReaderSettingsObservers.readingMode(settings.value),
                        lineBreakMode: settings.value.text.lineBreakMode,
                        detectsChapters: settings.value.text.autoDetectTextChapters,
                        vertical: verticalWriting
                    )
                }
            }
            .modifier(TextReaderSettingsObservers(settings: settings, model: model))
            .onChange(of: scenePhase) { _, phase in
                if phase == .inactive || phase == .background { model.flushProgress() }
            }
            .onChange(of: ReaderPowerPolicy.shared.reduced) { _, reduced in
                if reduced { model.cancelAdjacentWindowPrefetch() }
            }
            // A vertical page's dwell waits on a deadline, with no frame to notice the heat on.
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
            .onChange(of: model.displayID) { _, _ in textInteraction = false }
            .onChange(of: voiceOverEnabled) { _, enabled in if enabled { chrome.show() } }
            .onDisappear {
                viewport.outgoingPage = nil
                model.close()
            }
            .sheet(item: $sheet, onDismiss: {
                model.search.reset()
                sheetVisible = false
                keyFocusRevision += 1
            }) { presentation in
                sheetContent(presentation)
                    .readerSheetChrome {
                        if presentation == .search { model.search.reset() }
                        sheet = nil
                    }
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

    @ViewBuilder
    private func sheetContent(_ presentation: Sheet) -> some View {
        switch presentation {
        case .navigation:
            navigationSheet
        case .search:
            if let url = model.searchFileURL {
                TextSearchSheet(controller: model.search, fileURL: url, encoding: model.detectedEncoding) { offset in
                    sheet = nil
                    model.jump(to: offset)
                }
            }
        case .settings:
            settingsSheet
        }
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

    private func jumpToAnnotation(_ annotation: BookAnnotation) {
        if case let .textByteRange(start, _) = annotation.anchor { model.jump(to: start) }
    }

    /// Volume keys, game controllers, Back Tap and the remote use the same paths as the bar controls.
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

    /// The text keeps one frame whether or not the bars show: it stays clear of the status bar
    /// area (at least 20 pt, also when the status bar hides) and of the home indicator and footer.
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
                    .ignoresSafeArea(.container, edges: .vertical)
                    .coordinateSpace(.named(ReaderSurfaceCoordinateSpace.name))
                chromeLayer(palette, safeBottom: safe.bottom, speechMaxHeight: frame.hudHeightLimit)
            }
            .onPreferenceChange(TextReaderHUDHeightKey.self) { [heights = $hudHeights] value in
                heights.wrappedValue = value
            }
        }
        .ignoresSafeArea(.keyboard)
    }

    private func chromeLayer(_ palette: ReaderPalette, safeBottom: CGFloat, speechMaxHeight: CGFloat) -> some View {
        let showsTopBar = chrome.isVisible && !model.autoScroll.isActive
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            bottomHUD(palette, speechMaxHeight: speechMaxHeight)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            topBar(palette)
                .background { if showsTopBar { hudHeight(for: \.top) } }
                .readerTopBarVisibility(showsTopBar)
        }
        .overlay(alignment: .bottom) {
            if model.autoScroll.isActive {
                SmoothAutoScrollControlBar(controller: model.autoScroll, palette: palette) {
                    settings.value.autoScroll.pointsPerSecond = $0
                }
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.bottom, ReadingSpacing.compact)
            } else if footerEnabled && !chrome.isVisible {
                TextReaderStatusFooter(model: model, paged: pagedReading, palette: palette)
                    .offset(y: safeBottom - ReaderStatusFooter.bottomGap(
                        safeBottom: safeBottom, dynamicTypeSize: dynamicTypeSize
                    ))
                    .transition(.opacity)
            }
        }
    }

    private func topBar(_ palette: ReaderPalette) -> some View {
        ReaderTopBar(title: model.selection.book.title, palette: palette, close: {
            model.close()
            dismiss()
        }) {
            Button {
                sheet = .search
            } label: {
                ReaderTopBarIcon(title: "본문 검색", systemImage: "magnifyingglass")
            }
            .accessibilityHint("문서 본문에서 낱말을 검색해요.")
            .disabled(!model.canNavigate || model.searchFileURL == nil)
            Button {
                sheet = .navigation
            } label: {
                ReaderTopBarIcon(title: "목차·기록", systemImage: "list.bullet")
            }
            if horizontalSizeClass == .regular {
                bookmarkToggle
                readAloudButton
            }
            Button {
                sheet = .settings
            } label: {
                ReaderTopBarIcon(title: "보기 설정", systemImage: "textformat.size")
            }
            .accessibilityHint("글꼴, 글자 크기, 테마와 표시 방식을 바꿔요.")
            ReaderMoreMenu(palette: palette, chrome: chrome, actions: moreMenuActions)
        }
    }

    private var moreMenuActions: [ReaderMenuAction] {
        var actions: [ReaderMenuAction] = []
        if horizontalSizeClass != .regular {
            actions.append(bookmarkToggle.menuAction)
            actions.append(readAloudAction)
        }
        if showsAutoScroll {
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
        ReaderBookmarkToggle(
            position: bookmarkPosition, bookmarks: bookmarks, isEnabled: canToggleBookmark
        ) { intent in
            guard canToggleBookmark,
                  let action = intent.revalidated(currentPosition: bookmarkPosition, bookmarks: bookmarks) else { return }
            chrome.noteInteraction()
            switch action {
            case .add: model.addBookmark()
            case let .remove(bookmarkID): model.deleteBookmark(bookmarkID)
            }
        }
    }

    private var canToggleBookmark: Bool {
        model.canNavigate && model.visibleOffset != nil && !model.anchors.isEmpty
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
        if (chrome.isVisible && !model.chunks.isEmpty && !hasAutoScroll) || model.speech.isActive {
            Group {
                if chrome.isPinned {
                    // At accessibility sizes, scroll the retained controls rather than covering the whole reader.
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
            .readerJumpReturn(chrome.isVisible ? model.jumpReturnDirection : nil, palette: palette) {
                chrome.noteInteraction()
                model.returnFromJump()
            }
            .transition(.identity)
        }
    }

    private func bottomHUDControls(_ palette: ReaderPalette, speechMaxHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            if chrome.isVisible && !model.chunks.isEmpty {
                TextReaderProgressControls(
                    model: model, paged: pagedReading,
                    quickJumps: settings.value.reader.showQuickNavigationButtons && !bookmarks.isEmpty,
                    bookmarks: bookmarks, palette: palette, scrubbing: $scrubbing,
                    noteInteraction: { [chrome] in chrome.noteInteraction() }
                )
                    .background { hudHeight(for: \.progress) }
                    .transition(.identity)
            }
            if model.speech.isActive {
                ViewThatFits(in: .vertical) {
                    TTSControlBar(reader: model.speech, palette: palette)
                    ScrollView { TTSControlBar(reader: model.speech, palette: palette) }
                }
                .frame(maxHeight: speechMaxHeight)
                .background { hudHeight(for: \.speech) }
                .onChange(of: model.speech.rate) { _, _ in chrome.noteInteraction() }
            }
        }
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
                        .padding(.vertical, margin)
                } else {
                    placeholder(palette)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    /// Takes taps outside the text itself, in the margins and the strips above and below it.
    /// Every tap path (this surface, the text view shifted by its screen top, the reading guide's grip)
    /// classifies a point of `ReaderSurfaceCoordinateSpace` against the same full-screen `size`.
    private func tapSurface(in size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(coordinateSpace: NamedCoordinateSpace.named(ReaderSurfaceCoordinateSpace.name))
                .onEnded { handleTap($0.location, in: size) })
    }

    @ViewBuilder
    private func placeholder(_ palette: ReaderPalette) -> some View {
        if model.needsFileRecovery {
            // The old text is closed until the interrupted replacement is replayed.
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

    /// Screen distances from the top and bottom edges to the text view, and what of it the bars cover.
    private func viewportCovers(frame: TextReadingFrame, margin: CGFloat) -> TextViewportCovers {
        let textTop = frame.top + margin
        let aboveSafeBottom = frame.bottom + margin - frame.safeBottom
        let progressHeight = chrome.isPinned ? min(hudHeights.progress, frame.hudHeightLimit) : hudHeights.progress
        let progress = max(0, progressHeight - aboveSafeBottom)
        return TextViewportCovers(
            textTop: textTop,
            speech: model.speech.isActive ? max(0, hudHeights.speech - aboveSafeBottom) : 0,
            progress: progress,
            shownBottom: model.speech.isActive ? max(0, hudHeights.bottom - aboveSafeBottom) : progress,
            shownTop: max(0, frame.safeTop + hudHeights.top - textTop)
        )
    }

    private func viewportStyle(_ palette: ReaderPalette, frame: TextReadingFrame) -> TextViewportStyle {
        var textSettings = settings.value.text
        // A spread kept from an earlier Pro period shows single pages again without Pro.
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

    /// Sits where the text view does, also before the first window, and reports how a window
    /// shown now would be laid out, so the model typesets it off the main thread.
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
        // A turn that had to load this window arrives with the turn's own transition and announcement.
        let slides = paged && pageTurnAnimated
        let curl = pageTurn == .curl
        let shownBottomCover = covers.shownBottom
        let shownTopCover = covers.shownTop
        let style = viewportStyle(palette, frame: frame)
        // Vertical pages lie right to left, so a swipe toward the left goes back.
        let swipeSign = (reversed ? -1 : 1) * (vertical ? -1 : 1)
        return Group {
            if vertical {
                VerticalTextPageRepresentable(
                    handle: viewport, autoScroll: model.autoScroll, document: document, displayID: displayID,
                    prepared: prepared, opening: model.opening,
                    arrival: slides ? model.arrivalDirection : 0, announcesArrival: model.arrivalDirection != 0,
                    hasPreceding: model.hasPrecedingSection, hasFollowing: model.hasFollowingSection, curl: curl,
                    speechActive: model.speech.isActive, speechCover: speechCover,
                    shownBottomCover: shownBottomCover, progressCover: progressCover, shownTopCover: shownTopCover,
                    chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned, style: style,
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
                    chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned, style: style,
                    annotations: annotations.entries,
                    onHighlight: { annotations.highlight($0, color: $1, book: model.selection.book, library: library) },
                    onNote: { annotations.draft = AnnotationDraft($0) },
                    onLookup: annotations.lookUp,
                    onPosition: { didReportPosition($0, moved: $1, atEnd: $2, displayID: displayID) },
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
        // Each spoken word and each load state reaches only these small views, not the reader body.
        .background { TextSpokenWordRelay(model: model, handle: viewport) }
        .overlay { TextWindowLoadingIndicator(model: model, palette: palette) }
    }

    private func handleTap(_ point: CGPoint, in size: CGSize) {
        guard !hasPresentation, !scrubbing, !textInteraction, model.loadError == nil else { return }
        let reader = settings.value.reader
        // Vertical pages turn right to left, so their side zones flip.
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
        // A short window already at its bottom does not need a display-link frame.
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
           vertical.step(1, animated: pageTurnAnimated, revealingChrome: false) {
            _ = startAutoScroll()
        } else if model.canMoveForward {
            if let text = view as? TextViewport, let boundary = text.autoScrollBoundary() {
                autoScrollCarryFrom = displayID
                model.continueScrolling(1, top: boundary.top, end: boundary.end)
            } else if let vertical = view as? VerticalTextPageView {
                autoScrollCarryFrom = displayID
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

    /// A turn hides the bars and moves on in the same gesture; past the shown window's first or last
    /// page it loads the adjacent window, which opens on its last or first page.
    @discardableResult
    private func turn(_ step: Int) -> Bool {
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
        // A turn always clears the bars, whatever the auto-hide timer setting; only a VoiceOver pin keeps them.
        chrome.hide()
        let revealed = wasVisible && !chrome.isVisible
        if let view {
            if paged && !continuingSpeech {
                view.prepareForManualPageTurn(chromeVisible: chrome.isVisible, chromePinned: chrome.isPinned)
            }
            // Pages are cut for the bars that stay up, so only scrolling adjusts its clearance per turn.
            if !paged { view.setRetainedChrome(chrome.isVisible) }
            let oldStart = continuingSpeech ? view.visibleSpeechStart() : nil
            if view.step(step, animated: animated, revealingChrome: revealed) {
                if continuingSpeech, let start = view.visibleSpeechStart(), start != oldStart {
                    view.setSpokenBytes(nil)
                    model.restartReadAloud(at: start)
                }
                return true
            }
        }
        guard step < 0 ? model.canMoveBack : model.canMoveForward else { return revealed }
        // The adjacent window replaces this view; its first page pushes out (or curls away) a
        // picture of this one, taken as it is on screen, so a turn during a running push continues
        // from where it is.
        if let view, paged, animated {
            viewport.outgoingPage = view.outgoingPicture(turning: step)
        }
        let preserve = continuingSpeech && model.restartReadAloud(afterDisplay: model.displayID)
        // A spread the window cannot hold whole continues in a window starting (or ending) there.
        let boundary = paged ? view?.windowBoundary : nil
        if step < 0 { model.previous(preservingSpeech: preserve, endingAt: boundary) }
        else { model.next(preservingSpeech: preserve, from: boundary) }
        return true
    }

    /// The page turn transition in effect: none under Reduce Motion or reduced power.
    private var pageTurn: ViewerSettings.ReaderBehavior.PageTransition {
        settings.value.reader.pageTransition.resolved(
            reduceMotion: reduceMotion, reducedPower: ReaderPowerPolicy.shared.reduced
        )
    }

    private var pageTurnAnimated: Bool { pageTurn != .instant }

    /// "107 / 365쪽 · 29%" while paging from the book's page index, "약 107 / 365쪽 · 29%" while the
    /// pages are still estimated, "29%" while scrolling; page numbers and percentage cover the whole file.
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

/// The settings that reload or re-scan the document, observed apart from the reader body.
@MainActor
private struct TextReaderSettingsObservers: ViewModifier {
    let settings: ViewerSettingsStore
    let model: TextViewerViewModel

    /// The book's own chapter rules (set from its contents sheet), else the default rules.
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
    }

    /// The reading mode in effect: vertical writing is always paged.
    static func readingMode(_ settings: ViewerSettings) -> ViewerSettings.ReadingMode {
        settings.text.writingDirection == .vertical ? .paged : settings.readingMode
    }
}

/// "UTF-8로 영구 변환" and "원본으로 되돌리기" for the open TXT file, each behind a confirmation.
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

/// Passes each spoken word straight to the shown viewport. Only this empty view depends on the
/// word, so read-aloud does not rebuild the reader for every word.
@MainActor
private struct TextSpokenWordRelay: View {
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

/// "불러오는 중…" only for a window load that takes noticeably long; a quick turn into the
/// adjacent window would otherwise flash it over the page.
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

/// Where the text sits on screen: `top` and `bottom` are its distances from the screen edges.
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
}

private enum TextReaderHUDHeightKey: PreferenceKey {
    static let defaultValue = TextReaderHUDHeights()

    static func reduce(value: inout TextReaderHUDHeights, nextValue: () -> TextReaderHUDHeights) {
        let next = nextValue()
        value.top = max(value.top, next.top)
        value.bottom = max(value.bottom, next.bottom)
        value.progress = max(value.progress, next.progress)
        value.speech = max(value.speech, next.speech)
    }
}
