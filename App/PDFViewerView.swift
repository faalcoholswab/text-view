import Combine
import DesignSystem
import Foundation
import PDFKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct PDFViewerView: View {
    let library: LibrarySession
    let settings: ViewerSettingsStore
    let model: PDFViewerViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var sheet: Sheet?
    @State private var sheetVisible = false
    @State private var opensFullSettings = false
    @State private var bookmarks: [Bookmark] = []
    @State private var pendingBookmark: ReaderBookmarkIntent?
    @StateObject private var toast = ReaderToastController()
    @State private var showsSearchHighlights = true
    @State private var hasManualZoom = false
    @State private var scrubbing = false
    @State private var thumbnailScrubbing = false
    @State private var voiceOverEnabled = UIAccessibility.isVoiceOverRunning
    @State private var chrome = ReaderChromeController()
    @State private var keyFocusRevision = 0
    @State private var nativeKeyFocus = ReaderNativeKeyFocus()
    @State private var annotations = ReaderAnnotations()
    @State private var annotationSelection: PDFLiveReaderSelection?
    @State private var clearSelectionRevision = 0

    private var marginCropMode: ViewerSettings.PDF.MarginCropMode {
        guard model.document?.documentURL != nil else { return .off }
        return settings.value.pdf.marginCropMode
    }

    private enum Sheet: String, Identifiable {
        case search, navigation, quickSettings, settings, ocrReflow, goTo
        var id: String { rawValue }
    }

    init(model: PDFViewerViewModel, library: LibrarySession, settings: ViewerSettingsStore) {
        self.model = model
        self.library = library
        self.settings = settings
    }

    var body: some View {
        let palette = settings.value.palette
        let behavior = settings.value.reader
        readingSurface(palette)
        .readerKeyboardShortcuts(keyboardShortcuts)
        .readerChrome(
            chrome, palette: palette, backsStatus: true, autoHide: behavior.autoHideChrome,
            blocked: readingObstructed || isScrubbing || model.document == nil
                || scenePhase != .active || voiceOverEnabled
        )
        .onChange(of: model.pageSwipeRevision) { _, _ in
            if !readingObstructed && !isScrubbing && !model.autoScroll.isActive { chrome.hide() }
        }
        .readerKeepsScreenAwake(behavior.keepScreenAwake)
        .readerBookmarks(library: library, bookID: model.selection.id, publish: bookmarksDidChange)
        .readerEndOfBookDetails(model.selection.book) { model.go(to: 0) }
        .readerAnnotationActions(annotations, book: model.selection.book, library: library)
        .opensReaderAnnotation(bookID: model.selection.id, when: model.canNavigate) { model.go(to: $0) }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            voiceOverEnabled = UIAccessibility.isVoiceOverRunning
            if voiceOverEnabled { chrome.show() }
        }
        .task {
            if !Task.isCancelled { model.start() }
        }
        .task(id: marginCropMode) { [mode = marginCropMode] in
            await model.prepareMarginCrop(mode)
        }
        .onChange(of: autoScrollSuspended, initial: true) { _, suspended in
            model.autoScroll.setSuspended(suspended)
        }
        .onChange(of: showsAutoScroll) { _, continuous in
            if !continuous { model.autoScroll.stop() }
        }
        .onChange(of: settings.value.autoScroll.pointsPerSecond) { _, speed in
            model.autoScroll.setSpeed(speed)
        }
        .onChange(of: model.session.notice) { _, notice in
            if notice != nil { pendingBookmark = nil }
        }
        .onChange(of: model.search.term) { _, query in
            if model.inlineSearch.isPresented, query != model.inlineSearch.query {
                model.inlineSearch.dismiss(clearQuery: true)
                showsSearchHighlights = false
            }
        }
        .onDisappear { model.close() }
        .sheet(item: $sheet, onDismiss: {
            sheetVisible = false
            keyFocusRevision += 1
            if opensFullSettings {
                opensFullSettings = false
                sheet = .settings
            }
        }) { presentation in
            sheetContent(presentation)
                .onAppear { sheetVisible = true }
        }
        .alert("읽기 기록", isPresented: Binding(
            get: { model.session.notice != nil && sheet == nil },
            set: { if !$0 { model.session.notice = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(model.session.notice ?? "")
        }
        .obstructsReading(when: readingObstructed)
        .readerInputs(commandHandler, settings: settings)
    }

    private var commandHandler: ReaderCommandHandler {
        ReaderCommandHandler(
            turn: { step in pageKeysEnabled && !isScrubbing && turnPage(step) },
            toggleAutoScroll: {
                guard showsAutoScroll, !readingObstructed else { return false }
                if model.autoScroll.isActive {
                    model.autoScroll.stop()
                    return true
                }
                guard canStartAutoScroll else { return false }
                return startAutoScroll()
            },
            toggleTTS: { false },
            addBookmark: {
                guard !readingObstructed, model.canNavigate else { return false }
                let intent = ReaderBookmarkIntent(position: bookmarkPosition, bookmarks: bookmarks)
                if !intent.isRemoval { toggleBookmark(intent) }
                return true
            },
            rightToLeft: { false },
            status: {
                ReaderCommandStatusInputs(
                    title: model.selection.book.title,
                    progress: model.pageCount > 0 ? Double(model.currentPage + 1) / Double(model.pageCount) : nil,
                    isSecretVault: model.selection.book.isSecretVault, isSpeaking: false, isSpeechActive: false,
                    isAutoScrolling: model.autoScroll.isActive
                )
            }
        )
    }

    @ViewBuilder
    private func readingSurface(_ palette: ReaderPalette) -> some View {
        let showsBottomChrome = chrome.isVisible && model.canNavigate && !model.autoScroll.isActive
        ZStack {
            VStack(spacing: 0) {
                content(palette, showsBottomChrome: showsBottomChrome)
                    .readerKeyCommands(
                        enabled: pageKeysEnabled, focusRevision: keyFocusRevision
                    ) { step in
                        !nativeKeyFocus.ownsKeys && turnPage(step)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topTrailing) {
                        if !chrome.isVisible || model.autoScroll.isActive { bookmarkCorner(palette) }
                    }
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 0) {
                            ReaderToastOverlay(controller: toast)
                            if showsInlineSearch && !model.inlineSearch.barAtTop { searchBar }
                        }
                    }
                if showsBottomChrome {
                    bottomChrome(palette)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .animation(nil, value: showsBottomChrome)

            Color.clear
                .allowsHitTesting(false)
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        topBar(palette)
                            .readerTopBarVisibility(chrome.isVisible && !model.autoScroll.isActive)
                        if showsInlineSearch && model.inlineSearch.barAtTop { searchBar }
                    }
                }
                .animation(FluidMotion.fade(FluidMotion.snappy, reduceMotion: reduceMotion), value: chrome.isVisible)
        }
        .overlay(alignment: .bottom) {
            if model.autoScroll.isActive {
                SmoothAutoScrollControlBar(controller: model.autoScroll, palette: palette) { speed in
                    settings.value.autoScroll.pointsPerSecond = speed
                }
                .padding(.horizontal, ReadingSpacing.compact)
                .padding(.bottom, ReadingSpacing.compact)
            }
        }
        .background(palette.background.ignoresSafeArea())
        .tint(palette.accent)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    private var searchBar: some View {
        ReaderInlineSearchBar(
            state: model.inlineSearch, hapticsEnabled: settings.value.comfort.hapticsEnabled,
            pageLabel: ReaderScrubberLabel.pages(model.visiblePages),
            isNavigating: !model.canNavigate, isTruncated: model.search.isTruncated,
            onPrevious: { stepSearch(forward: false) }, onNext: { stepSearch(forward: true) },
            onOpenResults: { present(.search) }, onClose: closeSearch,
            onMoveBar: { model.inlineSearch.placeBar(atTop: $0) }
        )
        .padding(ReadingSpacing.compact)
    }

    private func bottomChrome(_ palette: ReaderPalette) -> some View {
        PDFBottomChrome(
            model: model, palette: palette,
            showsThumbnails: settings.value.pdf.showsThumbnails,
            thumbnailsObscured: readingObstructed,
            showsJumpReturn: settings.value.comfort.showsJumpReturn && !isScrubbing,
            onTapPosition: { present(.goTo) },
            onSelectHistory: { index in
                chrome.noteInteraction()
                model.selectJumpHistory(index)
            },
            onClearHistory: {
                chrome.noteInteraction()
                model.clearJumpHistory()
            },
            go: { page in
                chrome.noteInteraction()
                model.scrub(to: page)
            },
            step: { if model.turnPage($0) { chrome.noteInteraction() } },
            returnFromJump: {
                chrome.noteInteraction()
                model.returnFromJump()
            },
            scrubbingChanged: { scrubbing = $0 },
            thumbnailScrubbingChanged: { thumbnailScrubbing = $0 }
        )
    }

    private func topBar(_ palette: ReaderPalette) -> some View {
        VStack(alignment: .trailing, spacing: ReadingSpacing.tight) {
            ReaderTopBar(title: model.selection.book.title, palette: palette) {
                model.close()
                dismiss()
            } actions: {
                if !showsInlineSearch {
                    Button {
                        present(.search)
                    } label: {
                        ReaderTopBarIcon(title: "본문 검색", systemImage: "magnifyingglass")
                    }
                    .disabled(!model.canNavigate || model.document?.documentURL == nil)
                    .accessibilityHint("PDF 본문에서 낱말을 검색해요.")
                }
                Button {
                    present(.navigation)
                } label: {
                    ReaderTopBarIcon(title: "목차·기록", systemImage: "list.bullet")
                }
                if !settings.value.comfort.showsCornerBookmark && horizontalSizeClass != .compact {
                    bookmarkToggle
                }
                Button {
                    present(.quickSettings)
                } label: {
                    ReaderTopBarIcon(title: "보기 설정", systemImage: "slider.horizontal.3")
                }
                .accessibilityHint("테마와 넘김, 메뉴 표시를 바꿔요.")
                ReaderMoreMenu(palette: palette, chrome: chrome, actions: moreMenuActions)
            }
            HStack(spacing: ReadingSpacing.compact) {
                if hasManualZoom && model.canNavigate {
                    zoomResetPill(palette)
                }
                if !model.autoScroll.isActive { bookmarkCorner(palette) }
            }
            .padding(.trailing, ReadingSpacing.item)
            if marginCropMode != .off && model.marginCrop?.mode != marginCropMode && !ReaderPowerPolicy.shared.reduced {
                ProgressView("PDF 여백을 찾는 중…")
                    .font(.footnote)
                    .foregroundStyle(palette.text)
                    .padding(ReadingSpacing.tight)
                    .background(palette.chromeBackground, in: Capsule())
                    .padding(.trailing, ReadingSpacing.item)
                    .allowsHitTesting(false)
            }
        }
    }

    private func zoomResetPill(_ palette: ReaderPalette) -> some View {
        Button {
            chrome.noteInteraction()
            model.resetFit()
        } label: {
            Text("맞춤")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, ReadingSpacing.item)
                .frame(minWidth: 44, minHeight: 44)
                .background(palette.chromeBackground, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.accent)
        .accessibilityLabel("맞춤 배율로 돌아가기")
        .accessibilityValue(Text(verbatim: model.zoomScale?.formatted(.percent.precision(.fractionLength(0))) ?? ""))
        .accessibilityHint("보기 설정의 맞춤 배율을 적용해요.")
    }

    private var bookmarkToggle: ReaderBookmarkToggle {
        ReaderBookmarkToggle(
            position: bookmarkPosition, bookmarks: bookmarks, isEnabled: model.canNavigate && pendingBookmark == nil,
            perform: toggleBookmark
        )
    }

    private func bookmarkCorner(_ palette: ReaderPalette) -> some View {
        let intent = ReaderBookmarkIntent(position: bookmarkPosition, bookmarks: bookmarks)
        return ReaderBookmarkCornerTarget(
            isEnabled: settings.value.comfort.showsCornerBookmark && model.canNavigate && !readingObstructed,
            isBookmarked: intent.isRemoval, showsUnmarkedIcon: chrome.isVisible && !model.autoScroll.isActive,
            accentColor: palette.accent
        ) {
            toggleBookmark(intent)
        }
        .disabled(pendingBookmark != nil)
    }

    private func toggleBookmark(_ intent: ReaderBookmarkIntent) {
        guard model.canNavigate, pendingBookmark == nil,
              let action = intent.revalidated(currentPosition: bookmarkPosition, bookmarks: bookmarks) else { return }
        if case .add = action, model.document?.page(at: model.currentPage) == nil { return }
        chrome.noteInteraction()
        pendingBookmark = action
        switch action {
        case .add: model.addBookmark()
        case let .remove(bookmarkID): model.session.deleteBookmark(bookmarkID)
        }
    }

    private func bookmarksDidChange(_ values: [Bookmark]) {
        bookmarks = values
        guard let pendingBookmark else { return }
        let message: String
        switch pendingBookmark {
        case let .add(position):
            guard values.contains(where: { $0.byteOffset == position }) else { return }
            message = String(localized: "책갈피 추가됨")
        case let .remove(id):
            guard !values.contains(where: { $0.id == id }) else { return }
            message = String(localized: "책갈피 삭제됨")
        }
        self.pendingBookmark = nil
        ReaderHaptics.play(.bookmarkToggled, enabled: settings.value.comfort.hapticsEnabled)
        if !voiceOverEnabled || pendingBookmark.isRemoval {
            toast.show(message, systemImage: pendingBookmark.isRemoval ? "bookmark.slash" : "bookmark.fill")
        }
    }

    private var bookmarkPosition: UInt64 { UInt64(clamping: model.currentPage) }

    private var moreMenuActions: [ReaderMenuAction] {
        var actions: [ReaderMenuAction] = []
        if !settings.value.comfort.showsCornerBookmark && horizontalSizeClass == .compact {
            actions.append(bookmarkToggle.menuAction)
        }
        actions.append(ReaderMenuAction(
            title: String(localized: "OCR 리플로우"), systemImage: "text.viewfinder",
            isEnabled: canOpenOCR,
            hint: String(localized: "현재 쪽의 글자를 인식해 읽기 쉬운 본문으로 표시해요.")
        ) {
            guard canOpenOCR else { return }
            chrome.noteInteraction()
            present(.ocrReflow)
        })
        if showsAutoScroll {
            actions.append(ReaderMenuAction(
                title: String(localized: "자동 스크롤 시작"), systemImage: "arrow.down.to.line",
                isEnabled: canStartAutoScroll, hint: String(localized: "연속 보기 화면을 자동으로 아래로 스크롤해요.")
            ) {
                chrome.noteInteraction()
                guard canStartAutoScroll else { return }
                _ = startAutoScroll()
            })
        }
        actions.append(.settings { present(.settings) })
        return actions
    }

    private var canOpenOCR: Bool {
        model.canNavigate && model.document?.documentURL != nil && library.canPresent(model.selection.book)
    }

    private var canStartAutoScroll: Bool {
        showsAutoScroll && !model.autoScroll.isActive && model.canNavigate && model.autoScroll.isAttached
            && !autoScrollStartBlocked && !ReaderPowerPolicy.shared.critical
    }

    private func startAutoScroll() -> Bool {
        model.autoScroll.setSuspended(false)
        return model.autoScroll.start(pointsPerSecond: settings.value.autoScroll.pointsPerSecond)
    }

    private func present(_ presentation: Sheet) {
        chrome.show()
        sheet = presentation
    }

    @ViewBuilder
    private func sheetContent(_ presentation: Sheet) -> some View {
        switch presentation {
        case .goTo:
            ReaderGoToSheet(
                pageCount: model.pageCount,
                positionLabel: ReaderScrubberLabel.pages(model.visiblePages),
                onCancel: { sheet = nil }
            ) { page in
                sheet = nil
                model.jump(toPage: page)
            }
        case .quickSettings:
            ReaderQuickSettingsSheet(
                settings: Binding(get: { settings.value }, set: { settings.value = $0 }),
                mode: .pdf, onOpenAllSettings: {
                    opensFullSettings = true
                    sheet = nil
                }, onInteraction: { chrome.noteInteraction() }
            )
        case .search:
            if let url = model.document?.documentURL {
                PDFSearchSheet(
                    controller: model.search, fileURL: url, pick: selectSearchHit,
                    recordsHistory: !model.selection.book.isSecretVault,
                    selectedIndex: model.inlineSearch.isActive && model.inlineSearch.query == model.search.term
                        ? model.inlineSearch.currentIndex : nil,
                    documentPages: model.pageCount > 0 ? ReaderScrubberLabel.page(model.pageCount - 1) : nil
                )
                .readerSheetChrome { sheet = nil }
            }
        case .navigation:
            navigationSheet
                .readerSheetChrome { sheet = nil }
        case .settings:
            PDFViewerSettingsSheet(store: settings)
                .readerSheetChrome { sheet = nil }
        case .ocrReflow:
            PDFOCRReflowSheet(model: model, settings: settings, library: library)
                .readerSheetChrome { sheet = nil }
        }
    }

    private func selectSearchHit(_ hit: PDFSearchLocation) {
        guard case let .results(results) = model.search.state,
              let index = results.hits.firstIndex(where: { $0.location == hit }) else { return }
        model.inlineSearch.activate(query: model.search.term, totalMatches: results.hits.count, selectedIndex: index)
        showsSearchHighlights = true
        sheet = nil
        model.jump(to: hit)
    }

    private func stepSearch(forward: Bool) {
        guard model.canNavigate, model.inlineSearch.query == model.search.term,
              case let .results(results) = model.search.state else { return }
        let index = forward ? model.inlineSearch.stepNext() : model.inlineSearch.stepPrevious()
        guard let index, results.hits.indices.contains(index) else { return }
        chrome.noteInteraction()
        model.go(to: results.hits[index].location)
    }

    private func closeSearch() {
        model.inlineSearch.dismiss(clearQuery: true)
        model.search.reset()
        showsSearchHighlights = false
    }

    private var navigationSheet: some View {
        ReaderNavigationSheet(
            library: library, book: model.selection.book, annotations: annotations,
            jumpToBookmark: { bookmark in
                sheet = nil
                model.jump(toPage: bookmark.pageIndex)
            },
            removeBookmark: { model.session.deleteBookmark($0) },
            jumpToAnnotation: { annotation in
                sheet = nil
                model.jump(to: annotation)
            }
        ) {
            PDFOutlineList(rows: model.outline) { page in
                sheet = nil
                model.jump(toPage: page)
            }
        }
    }

    private var showsAutoScroll: Bool {
        settings.value.pdf.displayMode.isContinuous
    }

    private var autoScrollSuspended: Bool {
        chrome.isMoreMenuPresented || autoScrollStartBlocked
    }

    private var autoScrollStartBlocked: Bool {
        scenePhase != .active || hasOtherPresentation || isScrubbing || annotationSelection != nil || !showsAutoScroll
    }

    private var readingObstructed: Bool {
        chrome.isMoreMenuPresented || hasOtherPresentation
    }

    private var showsInlineSearch: Bool {
        model.inlineSearch.isPresented && !readingObstructed && annotationSelection == nil && !model.autoScroll.isActive
    }

    private var hasOtherPresentation: Bool {
        sheet != nil || sheetVisible || model.session.notice != nil || annotations.hasPresentation
    }

    private var pageKeysEnabled: Bool {
        scenePhase == .active && !readingObstructed && annotationSelection == nil
    }

    private var keyboardShortcuts: ReaderKeyboardShortcuts {
        guard !readingObstructed, !isScrubbing else { return .init() }
        let canAct = pageKeysEnabled && model.canNavigate
        return ReaderKeyboardShortcuts(
            openSearch: canAct && model.document?.documentURL != nil ? { present(.search) } : nil,
            toggleBookmark: canAct && library.canWrite && pendingBookmark == nil ? {
                toggleBookmark(ReaderBookmarkIntent(position: bookmarkPosition, bookmarks: bookmarks))
            } : nil,
            openNavigation: { present(.navigation) },
            dismissOverlay: escapeAction
        )
    }

    private var escapeAction: (() -> Void)? {
        if model.inlineSearch.isPresented { return { closeSearch() } }
        if annotationSelection != nil { return { clearAnnotationSelection() } }
        return chrome.isVisible && !chrome.isPinned ? { chrome.hide() } : nil
    }

    private func canTurnPage(_ step: Int) -> Bool {
        model.turnTarget(step) != nil
    }

    private func turnPage(_ step: Int) -> Bool {
        guard model.turnPage(step) else { return false }
        chrome.hide()
        return true
    }

    private var readerTapsEnabled: Bool {
        pageKeysEnabled && !isScrubbing && !voiceOverEnabled
    }

    private var isScrubbing: Bool { scrubbing || thumbnailScrubbing }

    private func handleReaderTap(_ location: CGPoint, _ size: CGSize) {
        guard readerTapsEnabled, !model.autoScroll.isActive else { return }
        let behavior = settings.value.reader
        switch ReaderTapZone.classify(location, in: size, reversed: behavior.reverseTapZones, layout: behavior.tapZoneLayout) {
        case .previous:
            _ = turnPage(-1)
        case .next:
            _ = turnPage(1)
        case .toggleChrome:
            chrome.toggle()
        }
    }

    @ViewBuilder
    private func content(_ palette: ReaderPalette, showsBottomChrome: Bool) -> some View {
        if let error = model.loadError {
            VStack(spacing: ReadingSpacing.item) {
                EmptyState(title: "PDF를 열 수 없어요", message: LocalizedStringKey(error), systemImage: "doc.badge.ellipsis")
                Button("다시 시도", action: model.retry)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityHint("PDF 파일을 다시 열어요.")
            }
            .foregroundStyle(palette.text)
            .padding(ReadingSpacing.gutter)
            .frame(maxHeight: .infinity)
        } else if model.document == nil {
            ProgressView("PDF를 여는 중…")
                .foregroundStyle(palette.text)
                .frame(maxHeight: .infinity)
        } else {
            pdfView(palette, keepsBottomSafeArea: showsBottomChrome)
        }
    }

    private func pdfView(_ palette: ReaderPalette, keepsBottomSafeArea: Bool) -> some View {
        PDFKitView(
            model: model, background: UIColor(palette.background), nativeKeyFocus: nativeKeyFocus,
            layout: PDFPageLayout(display: settings.value.pdf.displayMode, fit: settings.value.pdf.fitMode),
            cropMode: marginCropMode, preparedCrop: model.marginCrop,
            pageKeys: ReaderNativePageKeys(enabled: { pageKeysEnabled }, canTurn: canTurnPage, turn: turnPage),
            annotations: annotations.entries, clearSelectionRevision: clearSelectionRevision,
            showsSearchHighlights: showsSearchHighlights,
            onManualZoomChanged: { hasManualZoom = $0 },
            onAnnotationSelection: { annotationSelection = $0 },
            onAnnotationTap: { if !readingObstructed { annotations.edit(id: $0) } },
            onTap: handleReaderTap,
            onChromeTap: {
                if readerTapsEnabled { chrome.toggle() }
            }
        )
        .mask {
            Color.white.autoScrollEdgeFade(isActive: model.autoScroll.isActive && settings.value.autoScroll.edgeFadeEnabled)
        }
        .overlay { ReaderComfortOverlay(comfort: settings.value.comfort) }
        .modifier(ReaderEdgeBrightnessGestureModifier(
            extraDimOpacity: Binding(
                get: { settings.value.comfort.extraDimOpacity },
                set: { settings.value.comfort.extraDimOpacity = $0 }
            ),
            enabled: settings.value.comfort.edgeBrightnessSwipeEnabled && !readingObstructed && annotationSelection == nil
        ))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("PDF 읽기")
        .accessibilityAction(named: Text("메뉴 보기")) {
            if pageKeysEnabled && !isScrubbing { chrome.show() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if let selection = annotationSelection, !readingObstructed {
                AnnotationSelectionMenu(
                    canAnnotate: library.canWrite && selection.passage != nil,
                    highlight: { color in
                        guard let passage = selection.passage else { return }
                        clearAnnotationSelection()
                        annotations.highlight(passage, color: color, book: model.selection.book, library: library)
                    },
                    note: {
                        guard let passage = selection.passage else { return }
                        clearAnnotationSelection()
                        annotations.draft = AnnotationDraft(passage)
                    },
                    lookup: {
                        clearAnnotationSelection()
                        annotations.lookUp(selection.text)
                    },
                    cancel: clearAnnotationSelection
                )
                .safeAreaPadding(.bottom, 8)
            }
        }
        .ignoresSafeArea(.container, edges: keepsBottomSafeArea ? Edge.Set.top : Edge.Set.all)
    }

    private func clearAnnotationSelection() {
        annotationSelection = nil
        clearSelectionRevision &+= 1
    }
}

private struct PDFLiveReaderSelection: Equatable {
    let text: String
    let passage: ReaderAnnotationSelection?
}

@MainActor
private struct PDFBottomChrome: View {
    let model: PDFViewerViewModel
    let palette: ReaderPalette
    let showsThumbnails: Bool
    let thumbnailsObscured: Bool
    let showsJumpReturn: Bool
    let onTapPosition: () -> Void
    let onSelectHistory: (Int) -> Void
    let onClearHistory: () -> Void
    let go: (Int) -> Void
    let step: (Int) -> Void
    let returnFromJump: () -> Void
    let scrubbingChanged: (Bool) -> Void
    let thumbnailScrubbingChanged: (Bool) -> Void

    var body: some View {
        let thumbnailURL = showsThumbnails ? model.document?.documentURL : nil
        VStack(spacing: ReadingSpacing.tight) {
            if let url = thumbnailURL {
                PDFThumbnailBar(
                    page: model.currentPage, pageCount: model.pageCount,
                    palette: palette, loader: model.thumbnails, isObscured: thumbnailsObscured, go: go,
                    scrubbingChanged: thumbnailScrubbingChanged
                )
                .id(url)
            }
            pageControls(showsSlider: thumbnailURL == nil)
        }
        .padding(.vertical, ReadingSpacing.tight)
        .readerHUDSurface(palette, edge: .bottom)
        .readerJumpReturn(
            model.jumpReturnDirection, enabled: showsJumpReturn, palette: palette,
            historyLabels: model.jumpReturn.pageHistoryLabels, onSelectHistory: onSelectHistory,
            onClearHistory: onClearHistory, action: returnFromJump
        )
    }

    private func pageControls(showsSlider: Bool) -> PageReaderControls {
        let count = model.pageCount
        let slotCount = count > 0 ? model.slot(for: count - 1) + 1 : 0
        let span: ((Int) -> PageReaderSpan)?
        if model.turnSpread != nil {
            span = { slot in model.pageSpan(forSlot: slot) }
        } else {
            span = nil
        }
        return PageReaderControls(
            page: model.slot(for: model.currentPage), pageCount: slotCount,
            enabled: model.canNavigate, rightToLeft: false, palette: palette,
            go: { slot in go(model.firstPage(forSlot: slot)) }, step: step,
            stepTarget: targetSlot, scrubbingChanged: scrubbingChanged, span: span,
            showsSlider: showsSlider, onTapPosition: onTapPosition
        )
    }

    private func targetSlot(_ direction: Int) -> Int? {
        guard let page = model.turnTarget(direction) else { return nil }
        return model.slot(for: page)
    }
}

@MainActor
private struct PDFViewerSettingsSheet: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Form {
            ViewerSettingsFields(store: store, format: .pdf)
        }
        .navigationTitle("보기 설정")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct PDFOutlineList: View {
    let rows: [PDFOutlineRow]
    let jump: (Int) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var filter = ""

    private var term: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var shownRows: [PDFOutlineRow] {
        guard !term.isEmpty else { return rows }
        return rows.filter { $0.title.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            if rows.count >= 8 { filterField }
            outlineList
        }
    }

    private var filterField: some View {
        HStack(spacing: ReadingSpacing.compact) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(ReadingColor.muted)
                .accessibilityHidden(true)
            TextField("목차에서 찾기", text: $filter)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ReadingColor.muted)
                        .frame(width: ReadingSpacing.minTouchTarget, height: ReadingSpacing.minTouchTarget)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("검색어 지우기")
            }
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .padding(.horizontal, ReadingSpacing.item)
        .padding(.vertical, ReadingSpacing.tight)
    }

    private var outlineList: some View {
        let indentStep = dynamicTypeSize.isAccessibilitySize ? ReadingSpacing.compact : ReadingSpacing.item
        return List(shownRows) { row in
            Button {
                if let page = row.pageIndex { jump(page) }
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                            Text(row.title)
                                .foregroundStyle(row.pageIndex == nil ? ReadingColor.muted : ReadingColor.text)
                                .fixedSize(horizontal: false, vertical: true)
                            if let page = row.pageIndex {
                                Text("\(page + 1)쪽")
                                    .font(ReadingTypography.label.monospacedDigit())
                                    .foregroundStyle(ReadingColor.muted)
                            }
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: ReadingSpacing.item) {
                            Text(row.title)
                                .foregroundStyle(row.pageIndex == nil ? ReadingColor.muted : ReadingColor.text)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if let page = row.pageIndex {
                                Text(verbatim: "\(page + 1)")
                                    .font(ReadingTypography.label.monospacedDigit())
                                    .foregroundStyle(ReadingColor.muted)
                            }
                        }
                    }
                }
                .padding(.leading, CGFloat(min(row.level, 6)) * indentStep)
                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: row.pageIndex.map { String(localized: "\(row.title), \($0 + 1)쪽") } ?? row.title))
                .accessibilityValue(row.pageIndex == nil ? "이동할 쪽 없음" : "")
            }
            .disabled(row.pageIndex == nil)
        }
        .overlay {
            if rows.isEmpty {
                EmptyState(
                    title: "목차가 없어요",
                    message: "이 PDF에는 목차 정보가 들어 있지 않아요.",
                    systemImage: "list.bullet.indent"
                )
                .padding(ReadingSpacing.gutter)
                .allowsHitTesting(false)
            } else if shownRows.isEmpty {
                EmptyState(
                    title: "일치하는 목차가 없어요",
                    message: "다른 낱말로 찾아보세요.",
                    systemImage: "magnifyingglass"
                )
                .padding(ReadingSpacing.gutter)
                .allowsHitTesting(false)
            }
        }
    }
}

@MainActor
final class ReaderPDFView: PDFView {
    var onLayout: (@MainActor () -> Void)?
    var pageKeys: ReaderNativePageKeys?
    var isPrivateDocument = false {
        didSet { if isPrivateDocument != oldValue { syncDrags() } }
    }
    private let suppressedDrags = NSHashTable<UIDragInteraction>.weakObjects()

    private var activePageKeys: ReaderNativePageKeys? {
        guard let pageKeys, pageKeys.ownsInput(in: self) else { return nil }
        return pageKeys
    }

    override var keyCommands: [UIKeyCommand]? {
        guard let activePageKeys else { return super.keyCommands }
        return activePageKeys.commands(action: #selector(turnReaderPage(_:))) + (super.keyCommands ?? [])
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(turnReaderPage(_:)) { return activePageKeys?.allows(sender) ?? false }
        if isPrivateDocument {
            if action == #selector(UIResponderStandardEditActions.copy(_:)) {
                return document?.allowsCopying == true && currentSelection?.string?.isEmpty == false
            }
            if ReaderPrivateSelection.blocks(action) { return false }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        guard isPrivateDocument else {
            super.copy(sender)
            return
        }
        guard document?.allowsCopying == true, let text = currentSelection?.string, !text.isEmpty else { return }
        ReaderClipboard.copy(text, isSensitive: true)
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        if isPrivateDocument { ReaderPrivateSelection.strip(builder) }
    }

    @objc private func turnReaderPage(_ command: UIKeyCommand) { activePageKeys?.perform(command) }

    override func layoutSubviews() {
        super.layoutSubviews()
        if isPrivateDocument { syncDrags() }
        onLayout?()
    }

    private func syncDrags() {
        ReaderPrivateSelection.syncDrags(in: self, isPrivate: isPrivateDocument, suppressed: suppressedDrags)
    }
}

@MainActor
enum ReaderPrivateSelection {
    private static let exposingActions: Set<String> = ["_define:", "_translate:", "_lookup:"]

    static func blocks(_ action: Selector) -> Bool {
        let name = NSStringFromSelector(action)
        return name.hasPrefix("_share") || exposingActions.contains(name)
    }

    static func strip(_ builder: any UIMenuBuilder) {
        builder.remove(menu: .share)
        builder.remove(menu: .lookup)
        builder.remove(menu: .learn)
    }

    static func syncDrags(in root: UIView, isPrivate: Bool, suppressed: NSHashTable<UIDragInteraction>) {
        guard isPrivate else {
            for drag in suppressed.allObjects { drag.isEnabled = true }
            suppressed.removeAllObjects()
            return
        }
        var pending = [root]
        while let view = pending.popLast() {
            for case let drag as UIDragInteraction in view.interactions where drag.isEnabled {
                drag.isEnabled = false
                suppressed.add(drag)
            }
            pending.append(contentsOf: view.subviews)
        }
    }
}

private struct PDFPageLayout: Equatable {
    let display: ViewerSettings.PDF.DisplayMode
    let fit: ViewerSettings.PDF.FitMode

    var kitMode: PDFDisplayMode {
        switch display {
        case .singleContinuous: return .singlePageContinuous
        case .singlePage: return .singlePage
        case .twoUpContinuous: return .twoUpContinuous
        case .twoUp: return .twoUp
        }
    }
}

@MainActor
private struct PDFKitView: UIViewRepresentable {
    let model: PDFViewerViewModel
    let background: UIColor
    let nativeKeyFocus: ReaderNativeKeyFocus
    let layout: PDFPageLayout
    let cropMode: ViewerSettings.PDF.MarginCropMode
    let preparedCrop: PDFMarginCropScanner.PreparedCrop?
    let pageKeys: ReaderNativePageKeys
    let annotations: [BookAnnotation]
    let clearSelectionRevision: Int
    let showsSearchHighlights: Bool
    let onManualZoomChanged: (Bool) -> Void
    let onAnnotationSelection: (PDFLiveReaderSelection?) -> Void
    let onAnnotationTap: (UUID) -> Void
    let onTap: (CGPoint, CGSize) -> Void
    let onChromeTap: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(model: model, layout: layout, onTap: onTap, onChromeTap: onChromeTap)
        coordinator.cropMode = cropMode
        coordinator.preparedCrop = preparedCrop
        return coordinator
    }

    func makeUIView(context: Context) -> ReaderPDFView {
        let view = ReaderPDFView()
        view.pageKeys = pageKeys
        nativeKeyFocus.surface = view
        view.displayMode = layout.kitMode
        view.displayBox = .cropBox
        view.displayDirection = .vertical
        view.displaysAsBook = false
        view.displaysPageBreaks = true
        view.autoScales = false
        view.backgroundColor = background
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: ReaderPDFView, context: Context) {
        if view.backgroundColor != background { view.backgroundColor = background }
        view.pageKeys = pageKeys
        view.isPrivateDocument = model.selection.book.isSecretVault
        if context.coordinator.model !== model {
            context.coordinator.detachAutoScroll()
            context.coordinator.model = model
        }
        context.coordinator.layout = layout
        context.coordinator.cropMode = cropMode
        context.coordinator.preparedCrop = preparedCrop
        context.coordinator.onTap = onTap
        context.coordinator.onChromeTap = onChromeTap
        context.coordinator.onManualZoomChanged = onManualZoomChanged
        context.coordinator.onAnnotationSelection = onAnnotationSelection
        context.coordinator.onAnnotationTap = onAnnotationTap
        context.coordinator.syncAnnotations(annotations, clearRevision: clearSelectionRevision, in: view)
        context.coordinator.syncSearchHighlight(showsSearchHighlights, in: view)
        context.coordinator.sync(view)
    }

    static func dismantleUIView(_ view: ReaderPDFView, coordinator: Coordinator) {
        view.pageKeys = nil
        coordinator.detach(view)
    }

    // PDFKit's `currentPage` uses the midpoint, not the top edge targeted by `go(to:)`.
    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, PDFViewDelegate {
        var model: PDFViewerViewModel
        var layout: PDFPageLayout
        var cropMode: ViewerSettings.PDF.MarginCropMode = .off
        var preparedCrop: PDFMarginCropScanner.PreparedCrop?
        var onTap: (CGPoint, CGSize) -> Void
        var onChromeTap: @MainActor () -> Void
        var onManualZoomChanged: (Bool) -> Void = { _ in }
        var onAnnotationSelection: (PDFLiveReaderSelection?) -> Void = { _ in }
        var onAnnotationTap: (UUID) -> Void = { _ in }
        private let annotationOverlay = PDFReaderAnnotationOverlay()
        private var annotationClearRevision = 0
        private var selectionReportQueued = false
        private weak var view: ReaderPDFView?
        private weak var readerTap: UITapGestureRecognizer?
        private weak var chromeTap: UITapGestureRecognizer?
        private var syncedRequest: PDFPageRequest?
        private var fittedLayout: PDFPageLayout?
        private var fittedSize = CGSize.zero
        private var fittedResetRevision: Int?
        private var fittedAnchor: Int?
        private var fittedGeometry: SpreadGeometry?
        private var fittedScale: CGFloat?
        private var hasManualZoom = false
        private var sourceDocument: PDFDocument?
        private var reportedManualZoom: Bool?
        private var applyingFit = false
        private var measurementQueued = false
        private var lastPage: PDFPage?
        private var searchSelection: PDFSelection?
        private var showsSearchHighlights = true
        private var pending: PDFPageRequest?
        private var attempts = 0
        private var settled: PDFPageRequest?
        private var reported: Int?
        private var baseline: Baseline?

        private struct Baseline {
            let page: Int?
            let offset: CGPoint?
        }

        private struct SpreadGeometry: Equatable {
            let size: CGSize
            let pageCount: Int
        }
        private weak var observedScrollView: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private weak var leasedScrollView: UIScrollView?
        private var autoScrollLease: UUID?
        private var autoScrollToken: Task<Void, Never>?
        private var swipeTask: Task<Void, Never>?

        private static let maxApplyAttempts = 4
        private static let observed: [Notification.Name] = [
            .PDFViewPageChanged, .PDFViewVisiblePagesChanged, .PDFViewScaleChanged, .PDFViewSelectionChanged
        ]

        init(
            model: PDFViewerViewModel, layout: PDFPageLayout, onTap: @escaping (CGPoint, CGSize) -> Void,
            onChromeTap: @escaping @MainActor () -> Void
        ) {
            self.model = model
            self.layout = layout
            self.onTap = onTap
            self.onChromeTap = onChromeTap
        }

        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            if model.session.notice == nil {
                model.session.notice = String(localized: "PDF 밖의 주소로 연결되는 링크는 열지 않아요.")
            }
        }

        private func makeTap(touches: Int, action: Selector) -> UITapGestureRecognizer {
            let tap = UITapGestureRecognizer(target: self, action: action)
            tap.numberOfTouchesRequired = touches
            tap.delegate = self
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            return tap
        }

        func attach(_ view: ReaderPDFView) {
            self.view = view
            view.delegate = self
            let tap = makeTap(touches: 1, action: #selector(readerTapped(_:)))
            let twoFingerTap = makeTap(touches: 2, action: #selector(chromeTapped(_:)))
            view.addGestureRecognizer(tap)
            view.addGestureRecognizer(twoFingerTap)
            tap.require(toFail: twoFingerTap)
            readerTap = tap
            chromeTap = twoFingerTap
            view.onLayout = { [weak self, weak view] in
                guard let self, let view else { return }
                observeScrolling(in: view)
                queueMeasurement(in: view)
            }
            for name in Self.observed {
                NotificationCenter.default.addObserver(self, selector: #selector(notified(_:)), name: name, object: view)
            }
            sync(view)
        }

        func detach(_ view: ReaderPDFView) {
            detachAutoScroll()
            if let readerTap { view.removeGestureRecognizer(readerTap) }
            if let chromeTap { view.removeGestureRecognizer(chromeTap) }
            readerTap = nil
            chromeTap = nil
            for name in Self.observed {
                NotificationCenter.default.removeObserver(self, name: name, object: view)
            }
            offsetObservation?.invalidate()
            offsetObservation = nil
            swipeTask?.cancel()
            observedScrollView = nil
            view.onLayout = nil
            view.delegate = nil
            annotationOverlay.removeAll(from: view)
            view.document = nil
            sourceDocument = nil
            syncedRequest = nil
            fittedLayout = nil
            fittedSize = .zero
            fittedResetRevision = nil
            fittedAnchor = nil
            fittedGeometry = nil
            fittedScale = nil
            hasManualZoom = false
            measurementQueued = false
            lastPage = nil
            searchSelection = nil
            pending = nil
            settled = nil
            reported = nil
            baseline = nil
            self.view = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === chromeTap { return true }
            guard let view, view.currentSelection == nil else { return false }
            var target = touch.view
            while let candidate = target, candidate !== view {
                if candidate is UIControl || candidate is UITextView { return false }
                target = candidate.superview
            }
            return !hitsInteractiveAnnotation(at: touch.location(in: view), in: view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // PDFKit can recreate its page views and gestures. Let UIKit resolve precedence for each touch.
            guard let view, let otherView = otherGestureRecognizer.view,
                  otherView === view || otherView.isDescendant(of: view) else { return false }
            if let tap = otherGestureRecognizer as? UITapGestureRecognizer {
                return tap.numberOfTapsRequired > 1
            }
            return otherGestureRecognizer is UIPanGestureRecognizer
                || otherGestureRecognizer is UIPinchGestureRecognizer
                || otherGestureRecognizer is UILongPressGestureRecognizer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        private func hitsInteractiveAnnotation(at location: CGPoint, in view: PDFView) -> Bool {
            guard let page = view.page(for: location, nearest: false) else { return false }
            let point = view.convert(location, to: page)
            return page.annotations.contains { annotation in
                guard annotation.shouldDisplay, annotation.bounds.contains(point) else { return false }
                switch annotation.type {
                case "Link", "/Link", "Widget", "/Widget", "Text", "/Text", "Popup", "/Popup":
                    return true
                default:
                    return annotation.action != nil
                }
            }
        }

        @objc private func readerTapped(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended, let view, view.currentSelection == nil else { return }
            let location = tap.location(in: view)
            guard view.bounds.contains(location), !hitsInteractiveAnnotation(at: location, in: view) else { return }
            if let annotation = annotationOverlay.id(at: location, in: view) {
                onAnnotationTap(annotation)
                return
            }
            onTap(
                CGPoint(x: location.x - view.bounds.minX, y: location.y - view.bounds.minY),
                view.bounds.size
            )
        }

        @objc private func chromeTapped(_ tap: UITapGestureRecognizer) {
            if tap.state == .ended { onChromeTap() }
        }

        func sync(_ view: ReaderPDFView) {
            syncAutoScroll(in: view)
            let document = model.document
            let request = model.pageRequest
            let documentChanged = sourceDocument !== document
            guard documentChanged || request != syncedRequest || layout != fittedLayout
                || model.fitResetRevision != fittedResetRevision
                || displayDocument(in: view) !== view.document else { return }
            syncedRequest = request
            if documentChanged {
                pending = nil
                settled = nil
                reported = nil
                baseline = nil
                lastPage = nil
                fittedLayout = nil
                fittedAnchor = nil
                fittedGeometry = nil
                fittedScale = nil
                hasManualZoom = false
                searchSelection = nil
                annotationOverlay.removeAll(from: view)
                view.highlightedSelections = nil
                sourceDocument = document
                view.document = displayDocument(in: view, opening: true)
            }
            queueMeasurement(in: view)
        }

        @objc private func notified(_ notification: Notification) {
            guard let view else { return }
            if notification.name == .PDFViewSelectionChanged {
                queueSelectionReport(in: view)
                return
            }
            if notification.name == .PDFViewScaleChanged,
               !applyingFit, fittedLayout == layout, fittedSize == view.bounds.size,
               let fittedScale {
                hasManualZoom = abs(view.scaleFactor - fittedScale) > fittedScale * 0.001
            }
            queueMeasurement(in: view)
        }

        func syncAnnotations(_ values: [BookAnnotation], clearRevision: Int, in view: ReaderPDFView) {
            if annotationOverlay.update(values) { queueMeasurement(in: view) }
            if annotationClearRevision != clearRevision {
                annotationClearRevision = clearRevision
                view.clearSelection()
            }
        }

        func syncSearchHighlight(_ enabled: Bool, in view: ReaderPDFView) {
            guard showsSearchHighlights != enabled else { return }
            showsSearchHighlights = enabled
            updateSearchHighlight(for: pending ?? settled, in: view)
        }

        private func updateSearchHighlight(for request: PDFPageRequest?, in view: ReaderPDFView) {
            view.highlightedSelections = showsSearchHighlights && request?.showsSearchHighlight == true
                ? searchSelection.map { [$0] } : nil
        }

        private func queueSelectionReport(in view: ReaderPDFView) {
            guard !selectionReportQueued else { return }
            selectionReportQueued = true
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, self.view === view else { return }
                selectionReportQueued = false
                guard let selection = view.currentSelection, let raw = selection.string,
                      let document = view.document else {
                    onAnnotationSelection(nil)
                    return
                }
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { onAnnotationSelection(nil); return }
                onAnnotationSelection(PDFLiveReaderSelection(
                    text: text, passage: PDFReaderAnchor.capture(selection, in: document)
                ))
            }
        }

        // PDFKit can report movement synchronously in `go(to:)`; measure off that call stack.
        private func queueMeasurement(in view: ReaderPDFView) {
            guard !measurementQueued else { return }
            measurementQueued = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, self.view === view else { return }
                measurementQueued = false
                guard sourceDocument === model.document else { return }
                viewMoved(view)
            }
        }

        // PDFKit can replace its internal scroll view, which scrolls without laying out `PDFView`.
        private func observeScrolling(in view: ReaderPDFView) {
            syncAutoScroll(in: view)
            guard let scrollView = Self.scrollView(in: view), scrollView !== observedScrollView else { return }
            offsetObservation?.invalidate()
            observedScrollView = scrollView
            offsetObservation = scrollView.observe(\.contentOffset) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self, let view = self.view else { return }
                    self.queueMeasurement(in: view)
                }
            }
        }

        func detachAutoScroll() {
            autoScrollToken?.cancel()
            autoScrollToken = nil
            leasedScrollView = nil
            if let id = autoScrollLease {
                let controller = model.autoScroll
                Task { controller.detach(id) }
            }
            autoScrollLease = nil
        }

        private func syncAutoScroll(in view: ReaderPDFView) {
            guard layout.display.isContinuous else {
                detachAutoScroll()
                return
            }
            let scrollView = Self.scrollView(in: view)
            guard scrollView !== leasedScrollView || (scrollView != nil && autoScrollLease == nil && autoScrollToken == nil) else {
                return
            }
            detachAutoScroll()
            leasedScrollView = scrollView
            guard let scrollView else { return }
            let target = makeAutoScrollTarget(for: scrollView, in: view)
            autoScrollToken = Task { @MainActor [weak self, weak view, weak scrollView] in
                guard let self, !Task.isCancelled else { return }
                autoScrollToken = nil
                guard let view, let scrollView, self.view === view, layout.display.isContinuous,
                      leasedScrollView === scrollView else { return }
                autoScrollLease = model.autoScroll.attach(target)
            }
        }

        private func makeAutoScrollTarget(for scrollView: UIScrollView, in view: ReaderPDFView) -> SmoothAutoScrollTarget {
            let base = SmoothAutoScrollTarget.scrollView(scrollView)
            return SmoothAutoScrollTarget(
                interactionView: base.interactionView,
                snapshot: { [weak self, weak view] in
                    guard let snap = base.snapshot(), let self, let view else { return nil }
                    let busy = self.pending != nil || self.model.pageRequest != self.settled
                        || view.currentSelection != nil
                    return SmoothAutoScrollTarget.Snapshot(
                        offset: snap.offset, minimum: snap.minimum, maximum: snap.maximum,
                        isInteracting: snap.isInteracting || busy
                    )
                },
                setOffset: base.setOffset
            )
        }

        private func viewMoved(_ view: ReaderPDFView) {
            let waitingForJump = model.pageRequest != settled
            let layoutChanged = fittedLayout != layout
            let viewportChanged = fittedSize != view.bounds.size
            let resetRequested = fittedResetRevision != model.fitResetRevision
            if !waitingForJump, !layoutChanged, !viewportChanged, !resetRequested {
                reportPosition(in: view)
            }
            applyFitIfNeeded(in: view, reconfigure: layoutChanged || resetRequested, resized: viewportChanged)
            if waitingForJump { applyPendingRequest(to: view) }
            if model.pageRequest == settled { applyCropIfNeeded(in: view) }
            annotationOverlay.sync(in: view)
            let showsSpread = view.displayMode == .twoUp || view.displayMode == .twoUpContinuous
            let turnSpread = fittedScale.flatMap { scale in
                showsSpread && view.scaleFactor <= scale * 1.001 ? PDFPageSpread(displaysAsBook: view.displaysAsBook) : nil
            }
            model.updateTurnSpread(turnSpread)
            if view.document != nil { model.didZoom(to: view.scaleFactor) }
            if reportedManualZoom != hasManualZoom {
                reportedManualZoom = hasManualZoom
                onManualZoomChanged(hasManualZoom)
            }
        }

        private func displayDocument(in view: PDFView, opening: Bool = false) -> PDFDocument? {
            guard let sourceDocument else { return nil }
            if cropMode == .off { return sourceDocument }
            if let preparedCrop, preparedCrop.mode == cropMode { return preparedCrop.document ?? sourceDocument }
            return opening ? sourceDocument : view.document
        }

        private func applyCropIfNeeded(in view: ReaderPDFView) {
            guard let oldDocument = view.document, let document = displayDocument(in: view), document !== oldDocument,
                  let page = view.page(for: CGPoint(x: view.bounds.midX, y: view.bounds.midY), nearest: true),
                  let replacement = document.page(at: oldDocument.index(for: page)) else { return }
            let visible = view.bounds.intersection(pageFrame(page, in: view))
            guard !visible.isEmpty else { return }
            let screenPoint = CGPoint(x: visible.midX, y: visible.midY)
            let pagePoint = view.convert(screenPoint, to: page)
            let scale = view.scaleFactor
            let selection = view.currentSelection.map { copySelection($0, from: oldDocument, to: document) }

            annotationOverlay.removeAll(from: view)
            applyingFit = true
            defer { applyingFit = false }
            lastPage = nil
            view.document = document
            let index = model.currentPage
            let fittedPage = document.page(at: index) ?? replacement
            let geometry = spreadGeometry(at: index, page: fittedPage, in: view, document: document)
            fittedAnchor = spreadAnchor(for: index, in: view)
            fittedGeometry = geometry
            applyFitScale(geometry, in: view, preserving: scale)
            if let fittedScale { hasManualZoom = abs(scale - fittedScale) > fittedScale * 0.001 }
            view.layoutDocumentView()

            searchSelection = settled.flatMap { request in
                request.searchRange.flatMap { document.page(at: request.index)?.selection(for: $0) }
            }
            updateSearchHighlight(for: settled, in: view)
            if let selection { view.setCurrentSelection(selection, animate: false) }

            let box = replacement.bounds(for: view.displayBox)
            let seekPoint = CGPoint(
                x: min(max(pagePoint.x, box.minX), box.maxX), y: min(max(pagePoint.y, box.minY), box.maxY)
            )
            let destination = PDFDestination(page: replacement, at: seekPoint)
            destination.zoom = scale
            view.go(to: destination)
            view.layoutIfNeeded()
            observeScrolling(in: view)
            if let scroll = observedScrollView {
                let adjusted = scroll.convert(view.convert(pagePoint, from: replacement), from: view)
                let desired = scroll.convert(screenPoint, from: view)
                let inset = scroll.adjustedContentInset
                let offset = scroll.contentOffset
                scroll.setContentOffset(CGPoint(
                    x: min(max(offset.x + adjusted.x - desired.x, -inset.left),
                           max(-inset.left, scroll.contentSize.width - scroll.bounds.width + inset.right)),
                    y: min(max(offset.y + adjusted.y - desired.y, -inset.top),
                           max(-inset.top, scroll.contentSize.height - scroll.bounds.height + inset.bottom))
                ), animated: false)
            }
            baseline = Baseline(page: readingPage(in: view, document: document), offset: observedScrollView?.contentOffset)
        }

        private func copySelection(_ selection: PDFSelection, from source: PDFDocument, to target: PDFDocument) -> PDFSelection {
            let copy = PDFSelection(document: target)
            copy.color = selection.color
            for page in selection.pages {
                guard let replacement = target.page(at: source.index(for: page)) else { continue }
                for index in 0..<selection.numberOfTextRanges(on: page) {
                    if let part = replacement.selection(for: selection.range(at: index, on: page)) { copy.add(part) }
                }
            }
            return copy
        }

        private func applyFitIfNeeded(in view: ReaderPDFView, reconfigure: Bool, resized: Bool) {
            let size = view.bounds.size
            guard size.width > 0, size.height > 0, let document = view.document else { return }
            guard !hasManualZoom || reconfigure || resized else { return }
            let index = model.currentPage
            let anchor = spreadAnchor(for: index, in: view)
            guard reconfigure || resized || anchor != fittedAnchor else { return }
            guard let page = document.page(at: index) else { return }
            fittedAnchor = anchor
            if reconfigure { hasManualZoom = false }
            let geometry = spreadGeometry(at: index, page: page, in: view, document: document)
            guard reconfigure || resized || geometry != fittedGeometry else { return }

            applyingFit = true
            defer { applyingFit = false }
            fittedLayout = layout
            fittedSize = size
            fittedResetRevision = model.fitResetRevision
            fittedGeometry = geometry
            let modeChanged = view.displayMode != layout.kitMode
            if modeChanged {
                view.displayMode = layout.kitMode
                view.layoutDocumentView()
            }

            let previousScale = view.scaleFactor
            if !hasManualZoom {
                applyFitScale(geometry, in: view)
            }
            if view.scaleFactor != previousScale { view.layoutDocumentView() }
            if model.pageRequest == settled {
                let selection = baseline != nil ? searchSelection.flatMap { $0.pages.contains(page) ? $0 : nil } : nil
                if modeChanged || reconfigure || !pageIsVisible(page, in: view) {
                    reveal(page, selection: selection, in: view)
                } else if let selection, resized || view.scaleFactor != previousScale {
                    view.go(to: selection)
                }
                if modeChanged || reconfigure || resized || view.scaleFactor != previousScale {
                    observeScrolling(in: view)
                    baseline = Baseline(page: readingPage(in: view, document: document), offset: observedScrollView?.contentOffset)
                }
            } else if reconfigure || resized || view.scaleFactor != previousScale {
                pending = nil
            }
        }

        private func spreadGeometry(at index: Int, page: PDFPage, in view: PDFView, document: PDFDocument) -> SpreadGeometry {
            let box = view.displayBox
            func displayedSize(_ page: PDFPage) -> CGSize {
                page.bounds(for: box).applying(page.transform(for: box)).size
            }
            let size = displayedSize(page)
            guard layout.display.isTwoUp,
                  let otherIndex = PDFPageSpread(displaysAsBook: view.displaysAsBook).companion(
                      for: index, pageCount: document.pageCount
                  ),
                  let companion = document.page(at: otherIndex) else {
                return SpreadGeometry(size: size, pageCount: 1)
            }
            let otherSize = displayedSize(companion)
            return SpreadGeometry(size: CGSize(width: size.width + otherSize.width,
                                               height: max(size.height, otherSize.height)), pageCount: 2)
        }

        private func applyFitScale(_ geometry: SpreadGeometry, in view: PDFView, preserving scale: CGFloat? = nil) {
            let margins = view.pageBreakMargins
            let width = view.bounds.width - (margins.left + margins.right) * CGFloat(geometry.pageCount)
            let height = view.bounds.height - margins.top - margins.bottom
            let kitFit = view.scaleFactorForSizeToFit
            let fallback = kitFit.isFinite && kitFit > 0 ? kitFit : 1
            let measuredWidthFit = width / geometry.size.width
            let measuredHeightFit = height / geometry.size.height
            let widthFit = measuredWidthFit.isFinite && measuredWidthFit > 0 ? measuredWidthFit : fallback
            let heightFit = measuredHeightFit.isFinite && measuredHeightFit > 0 ? measuredHeightFit : fallback
            let pageFit = min(widthFit, heightFit)
            let lower = min(pageFit, scale ?? pageFit)
            let upper = max(widthFit * 5, 1, scale ?? 0)
            if lower > view.maxScaleFactor { view.maxScaleFactor = upper }
            view.minScaleFactor = lower
            view.maxScaleFactor = upper
            let fit = layout.fit == .fitWidth ? widthFit : pageFit
            let target = scale ?? fit
            if view.scaleFactor != target { view.scaleFactor = target }
            fittedScale = scale == nil ? view.scaleFactor : fit
        }

        private func applyPendingRequest(to view: ReaderPDFView) {
            guard let request = model.pageRequest, request != settled,
                  let document = view.document, view.bounds.width > 0, view.bounds.height > 0,
                  let page = document.page(at: request.index) else { return }
            if pending != request {
                pending = request
                attempts = 0
                searchSelection = request.searchRange.flatMap { page.selection(for: $0) }
                updateSearchHighlight(for: request, in: view)
            } else if lands(on: page, in: view, document: document) {
                finish(request, landed: true, in: view, document: document)
                return
            }
            guard attempts < Self.maxApplyAttempts else {
                finish(request, landed: false, in: view, document: document)
                return
            }
            attempts += 1
            reveal(page, selection: searchSelection, in: view)
            if pending == request, lands(on: page, in: view, document: document) {
                finish(request, landed: true, in: view, document: document)
            } else {
                queueMeasurement(in: view)
            }
        }

        private func finish(_ request: PDFPageRequest, landed: Bool, in view: PDFView, document: PDFDocument) {
            pending = nil
            settled = request
            let shown = readingPage(in: view, document: document)
            reported = landed ? request.index : shown
            baseline = Baseline(page: shown, offset: observedScrollView?.contentOffset)
            if landed {
                if request.showsSearchHighlight, let searchSelection, let page = document.page(at: request.index),
                   view.bounds.height > 0, searchSelection.pages.contains(page) {
                    let hit = view.convert(searchSelection.bounds(for: page), from: page)
                    if !hit.isEmpty {
                        model.inlineSearch.avoidMatch(at: Double((hit.midY - view.bounds.minY) / view.bounds.height))
                    }
                }
                model.didLand(request)
            } else {
                model.didGiveUp(request, showing: shown)
            }
            reportEndIfVisible(in: view, document: document, after: request)
        }

        private func reportPosition(in view: PDFView) {
            guard let request = settled, request == model.pageRequest, let document = view.document else { return }
            reportEndIfVisible(in: view, document: document, after: request)
            guard let index = readingPage(in: view, document: document) else { return }
            if let start = baseline {
                guard index != start.page, moved(from: start) else { return }
                baseline = nil
            }
            guard index != reported else { return }
            reported = index
            model.didScroll(to: index, after: request)
            noteSwipeOnceIdle()
        }

        // Hiding the menu resizes the view, which would refit the page under a moving finger.
        // PDFKit owns the scroll view's delegate, so the end of scrolling has to be polled.
        private func noteSwipeOnceIdle() {
            swipeTask?.cancel()
            swipeTask = Task { [weak self] in
                while let scroll = self?.observedScrollView, scroll.isTracking || scroll.isDragging || scroll.isDecelerating {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                if !Task.isCancelled { self?.model.didFinishSwipe() }
            }
        }

        private func moved(from start: Baseline) -> Bool {
            guard let origin = start.offset, let offset = observedScrollView?.contentOffset else { return true }
            return abs(offset.x - origin.x) > 1 || abs(offset.y - origin.y) > 1
        }

        private func reveal(_ page: PDFPage, selection: PDFSelection?, in view: PDFView) {
            view.go(to: page)
            if let selection {
                view.go(to: selection)
            } else if layout.display.isTwoUp, !pageIsVisible(page, in: view) {
                let box = page.bounds(for: view.displayBox)
                view.go(to: CGRect(x: box.midX, y: box.midY, width: 1, height: 1), on: page)
            }
        }

        private func lands(on page: PDFPage, in view: PDFView, document: PDFDocument) -> Bool {
            guard pageIsVisible(page, in: view) else { return false }
            if let searchSelection, searchSelection.pages.contains(page) {
                let bounds = view.convert(searchSelection.bounds(for: page), from: page)
                if !bounds.isEmpty { return bounds.intersects(view.bounds) }
            }
            let index = document.index(for: page)
            guard let measured = readingPage(in: view, document: document) else { return false }
            if measured == index { return true }
            if layout.display.isTwoUp {
                return spreadAnchor(for: measured, in: view) == spreadAnchor(for: index, in: view)
            }
            return layout.display.isContinuous && measured == document.pageCount - 1
        }

        private func spreadAnchor(for index: Int, in view: PDFView) -> Int {
            layout.display.isTwoUp ? PDFPageSpread(displaysAsBook: view.displaysAsBook).anchor(for: index) : index
        }

        private func pageFrame(_ page: PDFPage, in view: PDFView) -> CGRect {
            view.convert(page.bounds(for: view.displayBox), from: page)
        }

        private func pageIsVisible(_ page: PDFPage, in view: PDFView) -> Bool {
            guard view.visiblePages.contains(page) else { return false }
            let visible = view.bounds.intersection(pageFrame(page, in: view))
            return !visible.isNull && visible.width > 1 && visible.height > 1
        }

        private func endVisible(in view: PDFView, document: PDFDocument) -> Bool {
            let lastIndex = document.pageCount - 1
            guard let last = finalPage(in: document) else { return false }
            let bottom = pageFrame(last, in: view).maxY
            let anchor = spreadAnchor(for: lastIndex, in: view)
            if anchor != lastIndex, let companion = document.page(at: anchor) {
                return max(bottom, pageFrame(companion, in: view).maxY) <= view.bounds.maxY + 1
                    && (pageIsVisible(last, in: view) || pageIsVisible(companion, in: view))
            }
            return bottom <= view.bounds.maxY + 1 && pageIsVisible(last, in: view)
        }

        private func finalPage(in document: PDFDocument) -> PDFPage? {
            if lastPage == nil, document.pageCount > 0 { lastPage = document.page(at: document.pageCount - 1) }
            return lastPage
        }

        private func reportEndIfVisible(in view: PDFView, document: PDFDocument, after request: PDFPageRequest) {
            guard let last = finalPage(in: document), view.visiblePages.contains(last),
                  PDFPageEnd.isVisible(lastPage: pageFrame(last, in: view), viewport: view.bounds) else { return }
            model.didShowFinalPage(after: request)
        }

        private func readingPage(in view: PDFView, document: PDFDocument) -> Int? {
            guard document.pageCount > 0 else { return nil }
            if layout.display.isContinuous || layout.display.isTwoUp, endVisible(in: view, document: document) {
                return document.pageCount - 1
            }
            let probe = CGPoint(x: view.bounds.midX, y: view.bounds.minY + min(24, view.bounds.height * 0.1))
            if !layout.display.isContinuous, !layout.display.isTwoUp {
                return view.currentPage.map { document.index(for: $0) }
                    .flatMap { (0..<document.pageCount).contains($0) ? $0 : nil }
            }

            let currentRow = !layout.display.isContinuous
                ? view.currentPage.map { spreadAnchor(for: document.index(for: $0), in: view) } : nil
            func visibleIndex(_ page: PDFPage) -> Int? {
                let index = document.index(for: page)
                guard (0..<document.pageCount).contains(index),
                      currentRow == nil || spreadAnchor(for: index, in: view) == currentRow,
                      pageIsVisible(page, in: view) else { return nil }
                return index
            }
            if let page = view.page(for: probe, nearest: true), let index = visibleIndex(page) { return index }
            return view.visiblePages.compactMap(visibleIndex).first
        }

        private static func scrollView(in view: UIView) -> UIScrollView? {
            for subview in view.subviews {
                if let scrollView = subview as? UIScrollView { return scrollView }
                if let scrollView = scrollView(in: subview) { return scrollView }
            }
            return nil
        }
    }
}
