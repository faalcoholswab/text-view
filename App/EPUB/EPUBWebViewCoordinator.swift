import Foundation
import ReaderCore
import UIKit
import WebKit

extension EPUBWebView {
    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var model: EPUBViewerViewModel
        var onChapterTurn: (Int) -> Bool
        var onToggleChrome: () -> Void
        var onAnnotationSelection: (ReaderAnnotationSelection?) -> Void = { _ in }
        var onAnnotationTap: (UUID) -> Void = { _ in }
        private var annotations: [BookAnnotation] = []
        private var renderedAnnotations: [BookAnnotation]?
        private var annotationClearRevision = 0
        /// The background last given to the web view.
        var appliedBackground: UIColor?
        private let server: EPUBContentServer
        private let schemeHandler: EPUBSchemeHandler
        private let contentController = WKUserContentController()
        private let dataStore = WKWebsiteDataStore.nonPersistent()
        private weak var webView: WKWebView?
        private var rules = RulesState.pending
        /// The display request a failed rule installation answered; a newer request retries.
        private var rulesFailedToken: Int?
        private var appliedToken: Int?
        private var autoScrollLease: UUID?
        private var autoScrollToken: Task<Void, Never>?
        private var autoScrollScriptActive = false
        private var loaded: Loaded?
        private var style: EPUBReaderStyle
        private var pageTurn: EPUBPageTurn
        /// The page of the running curl turn, over the web view.
        private weak var curlView: PageCurlView?
        private var purgedGeneration: Int?
        private var chaptersLoadedSinceCachePurge = 0
        private var stableLoad: Task<Void, Never>?
        private var invalidated = false
        private var modelGeneration: UInt64 = 0

        private static let messageHandlerName = "tvReader"
        /// Periodically trims WebKit's in-memory subresource cache during long reading sessions.
        private static let chapterCachePurgeInterval = 12

        private enum RulesState {
            case pending, installed, failed
        }

        /// The document in the web view: what it shows and the request it last answered.
        private struct Loaded {
            let chapter: Int
            let mode: EPUBRenderMode
            let url: URL
            var token: Int
            var style: EPUBReaderStyle
            var pageTurn: EPUBPageTurn
            var pageKeys: [String: Bool]
            var navigation: WKNavigation?
            /// The app script reported from this document, so in-place jumps can use it.
            var bridgeReady = false
        }

        init(
            model: EPUBViewerViewModel, server: EPUBContentServer, style: EPUBReaderStyle, pageTurn: EPUBPageTurn,
            onChapterTurn: @escaping (Int) -> Bool, onToggleChrome: @escaping () -> Void
        ) {
            self.model = model
            self.onChapterTurn = onChapterTurn
            self.onToggleChrome = onToggleChrome
            self.server = server
            self.style = style
            self.pageTurn = pageTurn
            schemeHandler = EPUBSchemeHandler(server: server)
        }

        func makeWebView(background: UIColor) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = dataStore
            configuration.setURLSchemeHandler(schemeHandler, forURLScheme: EPUBContentServer.scheme)
            // Book markup never runs script; the app's script lives in the client world below.
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            configuration.dataDetectorTypes = []
            configuration.allowsInlineMediaPlayback = false
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.allowsAirPlayForMediaPlayback = false
            configuration.allowsPictureInPictureMediaPlayback = false
            contentController.add(
                EPUBScriptMessageProxy(target: self), contentWorld: .defaultClient, name: Self.messageHandlerName
            )
            configuration.userContentController = contentController

            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.navigationDelegate = self
            webView.uiDelegate = self
            webView.allowsLinkPreview = false
            webView.allowsBackForwardNavigationGestures = false
            webView.isOpaque = false
            webView.backgroundColor = background
            webView.scrollView.backgroundColor = background
            webView.underPageBackgroundColor = background
            appliedBackground = background
            // The SwiftUI frame already keeps clear of the system bars; the page fills it exactly.
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            Self.configureScrolling(webView, paged: style.layout.paged)
            self.webView = webView
            installSampler()
            installRules()
            return webView
        }

        /// Paged chapters move only by the app script's page turns: no panning, bouncing, or pinching.
        static func configureScrolling(_ webView: WKWebView, paged: Bool) {
            let scrollView = webView.scrollView
            if scrollView.isScrollEnabled == paged { scrollView.isScrollEnabled = !paged }
            if scrollView.bounces == paged { scrollView.bounces = !paged }
            if let pinch = scrollView.pinchGestureRecognizer, pinch.isEnabled == paged { pinch.isEnabled = !paged }
        }

        func syncAutoScroll(in webView: WKWebView, paged: Bool) {
            guard !paged else {
                autoScrollToken?.cancel()
                autoScrollToken = nil
                if let id = autoScrollLease { Task { model.autoScroll.detach(id) } }
                autoScrollLease = nil
                setAutoScrollFlag(false, in: webView)
                return
            }
            setAutoScrollFlag(model.autoScroll.isActive, in: webView)
            guard autoScrollLease == nil, autoScrollToken == nil else { return }
            autoScrollToken = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, !Task.isCancelled else { return }
                autoScrollToken = nil
                guard !style.layout.paged else { return }
                autoScrollLease = model.autoScroll.attach(.webView(webView))
            }
        }

        func isBound(to candidate: EPUBContentServer) -> Bool {
            server === candidate
        }

        func invalidateForServerMismatch(in webView: WKWebView) {
            invalidated = true
            modelGeneration &+= 1
            stableLoad?.cancel()
            stableLoad = nil
            autoScrollToken?.cancel()
            autoScrollToken = nil
            if let id = autoScrollLease {
                let oldModel = model
                Task { oldModel.autoScroll.detach(id) }
            }
            autoScrollLease = nil
            loaded = nil
            appliedToken = nil
            renderedAnnotations = nil
            purgedGeneration = nil
            model.positionSampler = nil
            model.pageTurner = nil
            dropCurl()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.stopLoading()
            webView.loadHTMLString("", baseURL: nil)
        }

        func rebind(model nextModel: EPUBViewerViewModel, in webView: WKWebView) {
            modelGeneration &+= 1
            stableLoad?.cancel()
            stableLoad = nil
            autoScrollToken?.cancel()
            autoScrollToken = nil
            if let id = autoScrollLease {
                let oldModel = model
                Task { oldModel.autoScroll.detach(id) }
            }
            autoScrollLease = nil
            model.positionSampler = nil
            model.pageTurner = nil
            model = nextModel
            loaded = nil
            appliedToken = nil
            renderedAnnotations = nil
            purgedGeneration = nil
            dropCurl()
            webView.stopLoading()
            installSampler()
        }

        func installSampler() {
            model.positionSampler = { [weak self] in self?.beginSample() }
            model.pageTurner = { [weak self] step in self?.turnPage(step) ?? false }
        }

        /// Turns one page (or one screen in scroll mode) in the shown chapter; at a chapter edge the
        /// script asks for the adjacent chapter. False when the script cannot take the turn yet.
        func turnPage(_ step: Int) -> Bool {
            guard let webView, let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return false }
            webView.callAsyncJavaScript(
                "if (window.__tvTurn) { window.__tvTurn(step); } return null;",
                arguments: ["step": step < 0 ? -1 : 1], in: nil, in: .defaultClient
            )
            return true
        }

        /// Nothing loads before the blocking rules are settled. The book's own markup loads only
        /// with the rules installed; without them only app-generated text-only pages do.
        private func installRules() {
            rules = .pending
            Task { [weak self] in
                let list = await EPUBContentRules.ruleList()
                guard let self, !self.invalidated, let webView = self.webView else { return }
                if let list {
                    contentController.add(list)
                    rules = .installed
                } else {
                    rules = .failed
                    rulesFailedToken = model.display?.token
                }
                show(model.display, in: webView)
            }
        }

        func detach(_ webView: WKWebView) {
            autoScrollToken?.cancel()
            autoScrollToken = nil
            if let id = autoScrollLease { Task { model.autoScroll.detach(id) } }
            autoScrollLease = nil
            // The position is read before the document goes; the model waits briefly for it.
            model.webViewWillTearDown(beginSample())
            dropCurl()
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            contentController.removeAllScriptMessageHandlers()
            contentController.removeAllUserScripts()
            contentController.removeAllContentRuleLists()
            schemeHandler.close()
            stableLoad?.cancel()
            loaded = nil
            appliedToken = nil
            self.webView = nil
        }

        func apply(style: EPUBReaderStyle, pageTurn: EPUBPageTurn, in webView: WKWebView) {
            guard style != self.style || pageTurn != self.pageTurn else { return }
            // A relayout or a new transition ends the turn the picture belongs to.
            if !style.differsOnlyInColors(from: self.style) || pageTurn != self.pageTurn { dropCurl() }
            self.style = style
            self.pageTurn = pageTurn
            guard let loaded, loaded.bridgeReady else { return }
            if style.differsOnlyInColors(from: loaded.style), pageTurn == loaded.pageTurn {
                recolor(webView)
            } else {
                restyle(webView)
            }
        }

        /// Only the color custom properties change: the chapter repaints in place, keeping its
        /// layout, page and measured page count.
        private func recolor(_ webView: WKWebView) {
            loaded?.style = style
            webView.callAsyncJavaScript(
                "if (window.__tvColors) { window.__tvColors(colors); } return null;",
                arguments: ["colors": style.colors.object], in: nil, in: .defaultClient
            )
        }

        func purge(generation: Int) {
            let previous = purgedGeneration
            purgedGeneration = generation
            guard let previous, previous != generation else { return }
            chaptersLoadedSinceCachePurge = 0
            dataStore.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
        }

        /// Applies a display request once: a jump inside the shown document runs in place, anything
        /// else loads the chapter's document.
        func show(_ display: EPUBDisplayRequest?, in webView: WKWebView) {
            guard !invalidated, let display else { return }
            if display.token == appliedToken {
                syncPageKeys(in: webView)
                return
            }
            // A jump or another chapter ends any curl turn of the shown request.
            dropCurl()
            switch rules {
            case .pending:
                return
            case .failed where display.mode == .richWithImages:
                guard rulesFailedToken == display.token else {
                    // A new request (retry, another chapter) tries the installation again.
                    installRules()
                    return
                }
                appliedToken = display.token
                let token = display.token
                // Deferred: this can run inside a SwiftUI update.
                Task { @MainActor [weak self] in self?.model.contentRulesUnavailable(token: token) }
                return
            case .failed, .installed:
                break
            }
            appliedToken = display.token
            guard var current = loaded, current.bridgeReady, current.chapter == display.chapterIndex,
                  current.mode == display.mode else {
                load(display, in: webView)
                return
            }
            let token = display.token
            let generation = modelGeneration
            current.token = token
            current.pageKeys = chapterPageKeys
            loaded = current
            webView.callAsyncJavaScript(
                "if (!window.__tvGo) { return false; } return window.__tvGo(target, token, pageKeys);",
                arguments: [
                    "target": EPUBBridgeScript.targetObject(display.target), "token": token, "pageKeys": current.pageKeys
                ],
                in: nil, in: .defaultClient
            ) { [weak self, weak webView] result in
                guard let self, let webView, !self.invalidated,
                      self.modelGeneration == generation, self.loaded?.token == token else { return }
                if case let .success(value) = result, (value as? Bool) == true { return }
                self.load(display, in: webView)
            }
        }

        private func load(_ display: EPUBDisplayRequest, in webView: WKWebView) {
            dropCurl()
            stableLoad?.cancel()
            renderedAnnotations = nil
            webView.stopLoading()
            schemeHandler.clearDocumentFailure()
            let token = display.token
            guard let url = server.documentURL(chapter: display.chapterIndex, mode: display.mode, token: token) else {
                loaded = nil
                // Deferred: this can run inside a SwiftUI update.
                Task { @MainActor [weak self] in self?.model.chapterDidFail(token: token, error: nil) }
                return
            }
            chaptersLoadedSinceCachePurge += 1
            if chaptersLoadedSinceCachePurge >= Self.chapterCachePurgeInterval {
                chaptersLoadedSinceCachePurge = 0
                dataStore.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
            }
            contentController.removeAllUserScripts()
            let pageKeys = chapterPageKeys
            contentController.addUserScript(WKUserScript(
                source: EPUBBridgeScript.source(
                    token: token, style: style, pageTurn: pageTurn, target: display.target, pageKeys: pageKeys,
                    prePaginated: model.book?.prePaginated.contains(display.chapterIndex) == true
                ),
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
            ))
            loaded = Loaded(
                chapter: display.chapterIndex, mode: display.mode, url: url, token: token, style: style,
                pageTurn: pageTurn, pageKeys: pageKeys
            )
            let navigation = webView.load(URLRequest(url: url))
            loaded?.navigation = navigation
        }

        private var chapterPageKeys: [String: Bool] {
            ["previous": model.previousChapter != nil, "next": model.nextChapter != nil]
        }

        func syncAnnotations(_ annotations: [BookAnnotation], clearRevision: Int, in webView: WKWebView) {
            self.annotations = annotations
            paintAnnotations(in: webView)
            guard clearRevision != annotationClearRevision else { return }
            annotationClearRevision = clearRevision
            guard let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return }
            webView.callAsyncJavaScript(
                "window.__tvClearAnnotationSelection?.(token); return null;",
                arguments: ["token": loaded.token], in: nil, in: .defaultClient
            )
        }

        private func paintAnnotations(in webView: WKWebView) {
            guard let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return }
            let values = annotations.filter {
                guard case let .epubChapter(chapter, _, _, _) = $0.anchor else { return false }
                return chapter == loaded.chapter
            }
            guard renderedAnnotations != values else { return }
            renderedAnnotations = values
            let encoded: [[String: Any]] = values.compactMap { annotation -> [String: Any]? in
                guard case let .epubChapter(_, start, end, context) = annotation.anchor else { return nil }
                var value = EPUBBridgeScript.annotationObject(start: start, end: end, quote: annotation.selectedText, context: context)
                value["id"] = annotation.id.uuidString
                value["color"] = annotation.color.rawValue
                return value
            }
            webView.callAsyncJavaScript(
                "window.__tvAnnotations?.(values, token); return null;",
                arguments: ["token": loaded.token, "values": encoded], in: nil, in: .defaultClient
            )
        }

        private func syncPageKeys(in webView: WKWebView) {
            guard var current = loaded, current.bridgeReady, current.token == model.display?.token else { return }
            let pageKeys = chapterPageKeys
            guard current.pageKeys != pageKeys else { return }
            current.pageKeys = pageKeys
            loaded = current
            webView.callAsyncJavaScript(
                "window.__tvSetPageKeys(token, pageKeys); return null;",
                arguments: ["token": current.token, "pageKeys": pageKeys], in: nil, in: .defaultClient
            )
        }

        private func restyle(_ webView: WKWebView) {
            loaded?.style = style
            loaded?.pageTurn = pageTurn
            webView.callAsyncJavaScript(
                "if (window.__tvApply) { window.__tvApply(css, family, layout, colors); } return null;",
                arguments: [
                    "css": style.css, "family": style.customFontFamily.map { $0 as Any } ?? NSNull(),
                    "layout": pageTurn.layoutObject(style), "colors": style.colors.object
                ],
                in: nil, in: .defaultClient
            )
        }

        private func setAutoScrollFlag(_ active: Bool, in webView: WKWebView) {
            guard active != autoScrollScriptActive else { return }
            autoScrollScriptActive = active
            guard let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return }
            webView.callAsyncJavaScript(
                "window.__tvSetAutoScroll?.(active); return null;",
                arguments: ["active": active], in: nil, in: .defaultClient
            )
        }

        /// Asks the app script for the current scroll position right away, so a scroll the script
        /// has not reported yet (its report is debounced) is not lost when the reader leaves.
        /// The answer is awaited for at most 300 ms; nil when there is none.
        func beginSample() -> Task<EPUBPositionSample?, Never>? {
            guard let webView, let loaded, loaded.bridgeReady else { return nil }
            let box = EPUBSampleBox()
            webView.callAsyncJavaScript(
                "return window.__tvSample ? window.__tvSample() : null;", arguments: [:], in: nil, in: .defaultClient
            ) { result in
                guard case let .success(value) = result, let body = value as? [String: Any],
                      let token = (body["token"] as? NSNumber)?.intValue,
                      let progress = (body["progress"] as? NSNumber)?.doubleValue, progress.isFinite else {
                    box.finish(nil)
                    return
                }
                let text = String(((body["text"] as? String) ?? "").prefix(200))
                box.finish(EPUBPositionSample(token: token, progress: min(max(progress, 0), 1), text: text))
            }
            return Task {
                let timeout = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    box.finish(nil)
                }
                let sample = await box.wait()
                timeout.cancel()
                return sample
            }
        }

        // MARK: Script messages

        private func quoteContext(from value: Any?) -> EPUBQuoteContext? {
            guard let object = value as? [String: Any],
                  let occurrence = (object["occurrence"] as? NSNumber)?.intValue,
                  let count = (object["occurrenceCount"] as? NSNumber)?.intValue, occurrence >= 0, occurrence < count,
                  let fingerprint = object["fingerprint"] as? String, !fingerprint.isEmpty, fingerprint.utf8.count <= 48,
                  let prefix = object["prefix"] as? String, prefix.utf16.count <= 32,
                  let suffix = object["suffix"] as? String, suffix.utf16.count <= 32,
                  let contextIsUnique = object["contextIsUnique"] as? Bool else { return nil }
            return EPUBQuoteContext(occurrence: occurrence, occurrenceCount: count, fingerprint: fingerprint,
                                    prefix: prefix, suffix: suffix, contextIsUnique: contextIsUnique)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let origin = message.frameInfo.securityOrigin
            guard message.frameInfo.isMainFrame, origin.`protocol`.lowercased() == EPUBContentServer.scheme,
                  [server.contentHost, server.textHost].contains(origin.host.lowercased()),
                  let body = message.body as? [String: Any], let type = body["type"] as? String,
                  let token = (body["token"] as? NSNumber)?.intValue else { return }
            switch type {
            case "annotationSelection":
                guard let loaded, loaded.token == token, token == model.display?.token else { return }
                if let start = (body["start"] as? NSNumber)?.intValue,
                   let end = (body["end"] as? NSNumber)?.intValue, start >= 0, end > start,
                   let text = body["text"] as? String, !text.isEmpty, text.utf16.count <= 32_000 {
                    onAnnotationSelection(ReaderAnnotationSelection(
                        anchor: .epubChapter(chapterIndex: loaded.chapter, startOffset: start, endOffset: end,
                                             context: quoteContext(from: body["context"])),
                        text: text
                    ))
                } else {
                    onAnnotationSelection(nil)
                }
            case "annotationTap":
                guard token == loaded?.token, token == model.display?.token,
                      let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
                onAnnotationTap(id)
            case "chapterTurn":
                guard token == loaded?.token, token == model.display?.token,
                      let step = (body["step"] as? NSNumber)?.intValue, step == -1 || step == 1 else { return }
                if onChapterTurn(step), (body["keyboard"] as? NSNumber)?.boolValue == true {
                    ReadingInteractionObserver.noteKeyboardInteraction(in: webView?.window)
                }
            case "keyTurn":
                guard token == loaded?.token, token == model.display?.token, loaded?.bridgeReady == true else { return }
                ReadingInteractionObserver.noteKeyboardInteraction(in: webView?.window)
            case "manualMove":
                guard token == loaded?.token, token == model.display?.token, let webView else { return }
                let moveToken = (body["moveToken"] as? NSNumber)?.intValue ?? 0
                model.didMoveManually(token: token, moveToken: moveToken)
                webView.callAsyncJavaScript(
                    "window.__tvAcknowledgeManualMove(token, moveToken); return null;",
                    arguments: ["token": token, "moveToken": moveToken], in: nil, in: .defaultClient
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.model.didAcknowledgeManualMove(token: token, moveToken: moveToken)
                    }
                }
            case "manualMoveSettled":
                guard token == loaded?.token, token == model.display?.token,
                      let moveToken = (body["moveToken"] as? NSNumber)?.intValue else { return }
                model.didSettleManualMove(token: token, moveToken: moveToken)
            case "toggleChrome":
                guard token == loaded?.token else { return }
                onToggleChrome()
            case "curl":
                guard token == loaded?.token, token == model.display?.token, let webView,
                      let step = (body["step"] as? NSNumber)?.intValue,
                      let id = (body["id"] as? NSNumber)?.intValue else { return }
                curl(step: step, id: id, token: token, in: webView)
            case "pages":
                guard token == loaded?.token else { return }
                reportPages(body, token: token)
            case "position":
                guard token == loaded?.token, token == model.display?.token,
                      let progress = (body["progress"] as? NSNumber)?.doubleValue, progress.isFinite else { return }
                let ready = (body["ready"] as? NSNumber)?.boolValue ?? false
                if ready, var current = loaded, current.token == token {
                    current.bridgeReady = true
                    loaded = current
                    if let webView {
                        if current.style != style || current.pageTurn != pageTurn { restyle(webView) }
                        syncPageKeys(in: webView)
                        paintAnnotations(in: webView)
                        if autoScrollScriptActive {
                        webView.callAsyncJavaScript(
                            "window.__tvSetAutoScroll?.(active); return null;",
                            arguments: ["active": true], in: nil, in: .defaultClient
                        )
                        }
                    }
                    }
                let text = String(((body["text"] as? String) ?? "").prefix(200))
                let missed = (body["missed"] as? NSNumber)?.boolValue ?? false
                model.didReport(
                    token: token, progress: min(max(progress, 0), 1), text: text, ready: ready, missed: missed,
                    paged: ((body["pageCount"] as? NSNumber)?.intValue ?? 0) > 0
                )
                reportPages(body, token: token)
            case "lastPage":
                guard token == loaded?.token, loaded?.bridgeReady == true else { return }
                model.didShowLastPage(token: token)
            case "relayout":
                guard token == loaded?.token else { return }
                dropCurl()
            case "fullyVisible":
                guard token == loaded?.token, loaded?.bridgeReady == true else { return }
                model.didDisplayEntireChapter(token: token)
            case "svg":
                guard token == loaded?.token, style.layout.imageZoom != .off, let markup = body["markup"] as? String,
                      markup.utf8.count <= EPUBServePolicy.maxStagedVectorBytes else { return }
                guard matchesZoomSetting(body) else { return }
                confirmLongPress(body)
                model.showVector(markup: markup)
            case "image":
                guard token == loaded?.token, matchesZoomSetting(body), let source = body["src"] as? String,
                      let webView else { return }
                let scale = webView.traitCollection.displayScale
                let size = webView.window?.bounds.size ?? webView.bounds.size
                let longest = max(size.width, size.height) * max(scale, 1) * 2
                let maxPixelSize = Int(min(max(longest, 512), ComicImageDecoder.maxDecodedSide))
                confirmLongPress(body)
                model.showImage(source: source, maxPixelSize: maxPixelSize, scale: max(scale, 1))
            default:
                break
            }
        }

        /// A zoom request counts only when it came the way the current setting asks for.
        private func matchesZoomSetting(_ body: [String: Any]) -> Bool {
            let longPress = (body["longPress"] as? NSNumber)?.boolValue == true
            return style.layout.imageZoom == (longPress ? .longPress : .tap)
        }

        /// A held picture is about to open: a light tap tells the reader the hold registered.
        private func confirmLongPress(_ body: [String: Any]) {
            guard (body["longPress"] as? NSNumber)?.boolValue == true, model.zoom == nil, model.canNavigate else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }

        private func reportPages(_ body: [String: Any], token: Int) {
            guard let index = (body["pageIndex"] as? NSNumber)?.intValue,
                  let count = (body["pageCount"] as? NSNumber)?.intValue else { return }
            let size = webView?.bounds.size ?? .zero
            let currentStyle = loaded?.style ?? style
            let currentTurn = loaded?.pageTurn ?? pageTurn
            let layoutKey = EPUBPageLayoutKey(
                width: Int(size.width.rounded()),
                height: Int(size.height.rounded()),
                css: currentStyle.css,
                customFontFamily: currentStyle.customFontFamily,
                paged: currentStyle.layout.paged,
                horizontalMargin: currentStyle.layout.horizontalMargin,
                verticalMargin: currentStyle.layout.verticalMargin,
                renderMode: loaded?.mode ?? model.renderMode,
                spread: currentTurn.showsSpread(in: size)
            )
            let perScreen = (body["screenColumns"] as? NSNumber)?.intValue ?? 1
            model.didReportPages(token: token, index: index, count: count, perScreen: perScreen, layoutKey: layoutKey)
        }

        /// A curl turn: pictures the page as the screen shows it (a running curl included), asks
        /// the script to move on beneath the picture, and peels the picture away only once the
        /// script confirms it took this turn. The picture matches the screen, so it can cover the
        /// page while the script is asked; any other answer drops it.
        private func curl(step: Int, id: Int, token: Int, in webView: WKWebView) {
            // Paged vertical writing turns right to left: a forward turn lifts the left edge.
            let page = PageCurlView(
                capturing: webView, liftsRightEdge: (step > 0) != style.layout.verticalWriting,
                paper: appliedBackground ?? webView.backgroundColor ?? .systemBackground
            )
            dropCurl()
            guard let page else { return }
            page.frame = webView.bounds
            webView.addSubview(page)
            curlView = page
            let generation = modelGeneration
            webView.callAsyncJavaScript(
                "return window.__tvCurlGo ? window.__tvCurlGo(token, id) === true : false;",
                arguments: ["token": token, "id": id], in: nil, in: .defaultClient
            ) { [weak self, weak page] result in
                guard let self, let page, curlView === page else { return }
                guard case let .success(value) = result, (value as? Bool) == true, modelGeneration == generation,
                      loaded?.token == token, model.display?.token == token else {
                    dropCurl()
                    return
                }
                page.run {}
            }
        }

        /// Removes the picture of a curl turn, running or still waiting for the script.
        private func dropCurl() {
            curlView?.removeFromSuperview()
            curlView = nil
        }

        // MARK: Navigation

        /// Only this book's own document loads are allowed. Taps on other links are cancelled and
        /// handed to the view model, which turns in-book links into chapter jumps.
        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences
        ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            preferences.allowsContentJavaScript = false
            guard let url = navigationAction.request.url, navigationAction.targetFrame?.isMainFrame == true else {
                return (.cancel, preferences)
            }
            if let loaded, Self.sameDocument(url, loaded.url) {
                // Route paged and vertical jumps through the bridge to report their logical position.
                if navigationAction.navigationType == .linkActivated,
                   style.layout.paged || style.layout.verticalWriting {
                    model.followLink(url, from: loaded.chapter)
                    return (.cancel, preferences)
                }
                // The requested chapter, or a fragment link inside it.
                return (.allow, preferences)
            }
            if navigationAction.navigationType == .linkActivated { model.followLink(url, from: loaded?.chapter) }
            return (.cancel, preferences)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let loaded, let navigation, navigation === loaded.navigation else { return }
            model.didFinishLoading(token: loaded.token)
            // A page can still fail just after navigation finishes, while images are laid out or painted.
            stableLoad?.cancel()
            stableLoad = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let current = self.loaded, current.navigation === navigation else { return }
                model.chapterProcessDidStabilize(token: current.token)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            navigationFailed(navigation, error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            navigationFailed(navigation, error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let terminated = loaded else { return }
            dropCurl()
            stableLoad?.cancel()
            loaded = nil
            appliedToken = nil
            model.chapterProcessDidTerminate(token: terminated.token)
        }

        private func navigationFailed(_ navigation: WKNavigation?, _ error: Error) {
            let failure = error as NSError
            // A replaced load or a cancelled policy decision is not a failure of the shown chapter.
            if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
            if failure.domain == "WebKitErrorDomain",
               failure.code == 102 || failure.code == WKError.Code.webContentProcessTerminated.rawValue { return }
            guard let loaded, let navigation, navigation === loaded.navigation else { return }
            stableLoad?.cancel()
            model.chapterDidFail(token: loaded.token, error: schemeHandler.documentFailure(for: loaded.url))
        }

        private static func sameDocument(_ lhs: URL, _ rhs: URL) -> Bool {
            guard let left = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
                  let right = URLComponents(url: rhs, resolvingAgainstBaseURL: false) else { return false }
            return left.scheme?.lowercased() == right.scheme?.lowercased() && left.host?.lowercased() == right.host?.lowercased()
                && left.percentEncodedPath == right.percentEncodedPath && left.percentEncodedQuery == right.percentEncodedQuery
        }
    }
}

/// One answer, delivered by whichever comes first: the script's reply or the timeout.
@MainActor
private final class EPUBSampleBox {
    private var outcome: EPUBPositionSample??
    private var waiter: CheckedContinuation<EPUBPositionSample?, Never>?

    func finish(_ sample: EPUBPositionSample?) {
        guard outcome == nil else { return }
        outcome = .some(sample)
        waiter?.resume(returning: sample)
        waiter = nil
    }

    func wait() async -> EPUBPositionSample? {
        if let outcome { return outcome }
        return await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }
}

/// The user content controller retains its handlers; this proxy keeps that from retaining the coordinator.
@MainActor
private final class EPUBScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
