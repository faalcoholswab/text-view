import ArchiveKit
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
        private var pendingClearToken: Int?
        var appliedBackground: UIColor?
        private let server: EPUBContentServer
        private let schemeHandler: EPUBSchemeHandler
        private let contentController = WKUserContentController()
        private let dataStore = WKWebsiteDataStore.nonPersistent()
        private weak var webView: WKWebView?
        private var rules = RulesState.pending
        private var rulesFailedToken: Int?
        private var appliedToken: Int?
        private var autoScrollLease: UUID?
        private var autoScrollToken: Task<Void, Never>?
        private var autoScrollScriptActive = false
        private var autoScrollBridged = false
        private var autoScrollRun: SmoothAutoScrollTarget.Run?
        private var flowExtent: (token: Int, offset: CGFloat, maximum: CGFloat, horizontal: Bool)?
        private var loaded: Loaded?
        private var style: EPUBReaderStyle
        private var pageTurn: EPUBPageTurn
        private var webZoomBounds: ClosedRange<CGFloat>?
        private weak var curlView: PageCurlView?
        private var purgedGeneration: Int?
        private var chaptersLoadedSinceCachePurge = 0
        private var stableLoad: Task<Void, Never>?
        private var invalidated = false
        private var modelGeneration: UInt64 = 0

        private static let messageHandlerName = "tvReader"
        private static let footnoteHandlerName = "footnoteActivated"
        private static let chapterCachePurgeInterval = 12

        private enum RulesState {
            case pending, installed, failed
        }

        private struct Loaded {
            let chapter: Int
            let mode: EPUBRenderMode
            let url: URL
            var token: Int
            var style: EPUBReaderStyle
            var pageTurn: EPUBPageTurn
            var pageKeys: [String: Bool]
            var navigation: WKNavigation?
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
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            configuration.dataDetectorTypes = []
            configuration.allowsInlineMediaPlayback = false
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.allowsAirPlayForMediaPlayback = false
            configuration.allowsPictureInPictureMediaPlayback = false
            let proxy = EPUBScriptMessageProxy(target: self)
            for name in [Self.messageHandlerName, Self.footnoteHandlerName] {
                contentController.add(proxy, contentWorld: .defaultClient, name: name)
            }
            configuration.userContentController = contentController

            let webView = ReaderEPUBWebView(frame: .zero, configuration: configuration)
            webView.isPrivateDocument = model.selection.book.isSecretVault
            webView.navigationDelegate = self
            webView.uiDelegate = self
            webView.allowsLinkPreview = false
            webView.allowsBackForwardNavigationGestures = false
            webView.isOpaque = false
            webView.backgroundColor = background
            webView.scrollView.backgroundColor = background
            webView.underPageBackgroundColor = background
            appliedBackground = background
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            Self.configureScrolling(webView, paged: style.layout.paged)
            configurePinch(in: webView)
            self.webView = webView
            installSampler()
            installRules()
            return webView
        }

        static func configureScrolling(_ webView: WKWebView, paged: Bool) {
            let scrollView = webView.scrollView
            if scrollView.isScrollEnabled == paged { scrollView.isScrollEnabled = !paged }
            if scrollView.bounces == paged { scrollView.bounces = !paged }
        }

        private func configurePinch(in webView: WKWebView) {
            let scrollView = webView.scrollView
            let disablesWebZoom = style.layout.paged || style.pinchFontSizeEnabled
            if disablesWebZoom {
                if scrollView.minimumZoomScale < scrollView.maximumZoomScale {
                    webZoomBounds = scrollView.minimumZoomScale...scrollView.maximumZoomScale
                } else if webZoomBounds == nil {
                    webZoomBounds = 1...4
                }
                if scrollView.zoomScale != 1 { scrollView.setZoomScale(1, animated: false) }
                scrollView.minimumZoomScale = 1
                scrollView.maximumZoomScale = 1
            } else if let bounds = webZoomBounds {
                webZoomBounds = nil
                if scrollView.minimumZoomScale == 1, scrollView.maximumZoomScale == 1 {
                    scrollView.maximumZoomScale = bounds.upperBound
                    scrollView.minimumZoomScale = bounds.lowerBound
                }
            }
            scrollView.pinchGestureRecognizer?.isEnabled = !disablesWebZoom
        }

        private var pageProgression: EPUBPageProgressionDirection { server.content.pageProgressionDirection }

        func syncAutoScroll(in webView: WKWebView, paged: Bool) {
            guard !paged else {
                releaseAutoScroll()
                setAutoScrollFlag(false, in: webView)
                return
            }
            if autoScrollLease != nil, autoScrollBridged != wantsBridgedAutoScroll { releaseAutoScroll() }
            setAutoScrollFlag(model.autoScroll.isActive, in: webView)
            guard autoScrollLease == nil, autoScrollToken == nil else { return }
            autoScrollToken = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, !Task.isCancelled else { return }
                autoScrollToken = nil
                guard !style.layout.paged else { return }
                attachAutoScroll(in: webView)
            }
        }

        // The shown document's own axis decides: a standalone SVG chapter of a vertical book still scrolls along Y.
        private var wantsBridgedAutoScroll: Bool {
            if let loaded, let extent = flowExtent, extent.token == loaded.token { return extent.horizontal }
            return style.layout.verticalWriting
        }

        private func attachAutoScroll(in webView: WKWebView) {
            autoScrollBridged = wantsBridgedAutoScroll
            autoScrollLease = model.autoScroll.attach(autoScrollBridged ? bridgeTarget(webView) : .webView(webView))
        }

        private func releaseAutoScroll() {
            autoScrollToken?.cancel()
            autoScrollToken = nil
            if let id = autoScrollLease {
                let oldModel = model
                Task { oldModel.autoScroll.detach(id) }
            }
            autoScrollLease = nil
        }

        // Continuous vertical-rl overflows along negative X, which UIKit's Y-only driver cannot follow.
        private func bridgeTarget(_ webView: WKWebView) -> SmoothAutoScrollTarget {
            .bridge(webView.scrollView, extent: { [weak self] in
                guard let self, let loaded, loaded.bridgeReady, loaded.token == model.display?.token,
                      let extent = flowExtent, extent.token == loaded.token, extent.horizontal else { return nil }
                return (extent.offset, extent.maximum)
            }, drive: { [weak self] run in
                guard let self else { return }
                autoScrollRun = run
                if let webView = self.webView { sendAutoScroll(in: webView) }
            })
        }

        func isBound(to candidate: EPUBContentServer) -> Bool {
            server === candidate
        }

        func invalidateForServerMismatch(in webView: WKWebView) {
            invalidated = true
            modelGeneration &+= 1
            stableLoad?.cancel()
            stableLoad = nil
            releaseAutoScroll()
            loaded = nil
            flowExtent = nil
            appliedToken = nil
            renderedAnnotations = nil
            purgedGeneration = nil
            model.positionSampler = nil
            model.pageTurner = nil
            model.flowSettler = nil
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
            releaseAutoScroll()
            model.positionSampler = nil
            model.pageTurner = nil
            model.flowSettler = nil
            model = nextModel
            pendingClearToken = nil
            loaded = nil
            flowExtent = nil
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
            model.flowSettler = { [weak self] in await self?.awaitFlowSettled() ?? false }
        }

        func turnPage(_ step: Int) -> Bool {
            guard let webView, let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return false }
            webView.callAsyncJavaScript(
                "if (window.__tvTurn) { window.__tvTurn(step); } return null;",
                arguments: ["step": step < 0 ? -1 : 1], in: nil, in: .defaultClient
            )
            return true
        }

        // Fail closed for book markup; only app-generated text may load without blocking rules.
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
            if let loaded, loaded.bridgeReady { setPageAutoScroll(active: false, run: nil, token: loaded.token, in: webView) }
            autoScrollRun = nil
            autoScrollScriptActive = false
            releaseAutoScroll()
            model.webViewWillTearDown(beginSample())
            dropCurl()
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            for name in [Self.messageHandlerName, Self.footnoteHandlerName] {
                contentController.removeScriptMessageHandler(forName: name, contentWorld: .defaultClient)
            }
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
            if !style.differsOnlyInColors(from: self.style) || pageTurn != self.pageTurn { dropCurl() }
            let pinchChanged = style.pinchFontSizeEnabled != self.style.pinchFontSizeEnabled
                || style.layout.paged != self.style.layout.paged
            let flowChanged = style.layout.verticalWriting != self.style.layout.verticalWriting
            self.style = style
            self.pageTurn = pageTurn
            if pinchChanged { configurePinch(in: webView) }
            if flowChanged { syncAutoScroll(in: webView, paged: style.layout.paged) }
            guard let loaded, loaded.bridgeReady else { return }
            if style.differsOnlyInColors(from: loaded.style), pageTurn == loaded.pageTurn {
                recolor(webView)
            } else {
                restyle(webView)
            }
        }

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

        // May run inside a SwiftUI update; defer writes to the model.
        func show(_ display: EPUBDisplayRequest?, in webView: WKWebView) {
            (webView as? ReaderEPUBWebView)?.isPrivateDocument = model.selection.book.isSecretVault
            guard !invalidated, let display else { return }
            if display.token == appliedToken {
                syncPageKeys(in: webView)
                return
            }
            dropCurl()
            switch rules {
            case .pending:
                return
            case .failed where display.mode == .richWithImages:
                guard rulesFailedToken == display.token else {
                    installRules()
                    return
                }
                appliedToken = display.token
                let token = display.token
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
                    token: token, style: style, pageTurn: pageTurn, pageProgression: pageProgression,
                    target: display.target, pageKeys: pageKeys,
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
            pendingClearToken = model.display?.token
            clearSelectionIfNeeded(in: webView)
        }

        private func clearSelectionIfNeeded(in webView: WKWebView) {
            guard let loaded, loaded.bridgeReady, loaded.token == model.display?.token,
                  pendingClearToken == loaded.token else { return }
            pendingClearToken = nil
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
                    "layout": pageTurn.layoutObject(style, pageProgression: pageProgression),
                    "colors": style.colors.object
                ],
                in: nil, in: .defaultClient
            )
        }

        private func setAutoScrollFlag(_ active: Bool, in webView: WKWebView) {
            guard active != autoScrollScriptActive else { return }
            autoScrollScriptActive = active
            sendAutoScroll(in: webView)
        }

        private func sendAutoScroll(in webView: WKWebView) {
            guard let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return }
            setPageAutoScroll(active: autoScrollScriptActive || autoScrollRun != nil, run: autoScrollRun,
                              token: loaded.token, in: webView)
        }

        private func setPageAutoScroll(active: Bool, run: SmoothAutoScrollTarget.Run?, token: Int, in webView: WKWebView) {
            var arguments: [String: Any] = ["active": active, "token": token, "run": NSNull()]
            if let run { arguments["run"] = ["id": run.id, "speed": run.pointsPerSecond] as [String: Any] }
            webView.callAsyncJavaScript(
                "window.__tvSetAutoScroll?.(active, token, run); return null;", arguments: arguments,
                in: nil, in: .defaultClient
            )
        }

        private func noteFlowExtent(_ body: [String: Any], token: Int) {
            guard let offset = (body["flowOffset"] as? NSNumber)?.doubleValue,
                  let maximum = (body["flowMax"] as? NSNumber)?.doubleValue, offset.isFinite, maximum.isFinite,
                  let horizontal = (body["flowHorizontal"] as? NSNumber)?.boolValue else { return }
            flowExtent = (token, CGFloat(offset), CGFloat(maximum), horizontal)
            // Re-attached synchronously, before this report starts the next chapter's run.
            guard autoScrollLease != nil, autoScrollBridged != horizontal, token == loaded?.token,
                  !style.layout.paged, let webView else { return }
            autoScrollToken?.cancel()
            autoScrollToken = nil
            attachAutoScroll(in: webView)
        }

        func awaitFlowSettled() async -> Bool {
            guard let webView, let loaded, loaded.bridgeReady, loaded.token == model.display?.token else { return false }
            let token = loaded.token
            let (settled, continuation) = AsyncStream<Bool>.makeStream()
            webView.callAsyncJavaScript(
                "return window.__tvFlowSettled ? await window.__tvFlowSettled(token) : null;",
                arguments: ["token": token], in: nil, in: .defaultClient
            ) { [weak self] result in
                if let self, case let .success(value) = result, let body = value as? [String: Any],
                   token == self.loaded?.token {
                    noteFlowExtent(body, token: token)
                    continuation.yield(true)
                }
                continuation.finish()
            }
            return await settled.first(where: { _ in true }) ?? false
        }

        func beginSample() -> Task<EPUBPositionSample?, Never>? {
            guard let webView, let loaded, loaded.bridgeReady else { return nil }
            let request = EPUBPositionRequest<EPUBPositionSample>()
            webView.callAsyncJavaScript(
                "return window.__tvSample ? window.__tvSample() : null;", arguments: [:], in: nil, in: .defaultClient
            ) { result in
                guard case let .success(value) = result, let body = value as? [String: Any],
                      let token = (body["token"] as? NSNumber)?.intValue,
                      let progress = (body["progress"] as? NSNumber)?.doubleValue, progress.isFinite else {
                    request.receive(nil)
                    return
                }
                let text = String(((body["text"] as? String) ?? "").prefix(200))
                request.receive(EPUBPositionSample(token: token, progress: min(max(progress, 0), 1), text: text))
            }
            return Task { await request.value() }
        }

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
            guard !invalidated, message.frameInfo.isMainFrame, origin.`protocol`.lowercased() == EPUBContentServer.scheme,
                  [server.contentHost, server.textHost].contains(origin.host.lowercased()),
                  let body = message.body as? [String: Any],
                  let token = (body["token"] as? NSNumber)?.intValue else { return }
            if message.name == Self.footnoteHandlerName {
                guard let url = message.frameInfo.request.url else { return }
                activateFootnote(body, token: token, source: url)
                return
            }
            guard message.name == Self.messageHandlerName, let type = body["type"] as? String else { return }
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
            case "pageTurn":
                guard token == loaded?.token, token == model.display?.token,
                      let step = (body["step"] as? NSNumber)?.intValue, step == -1 || step == 1 else { return }
                model.didTurnPage(step: step)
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
                noteFlowExtent(body, token: token)
                reportPages(body, token: token)
            case "position":
                guard token == loaded?.token, token == model.display?.token,
                      let progress = (body["progress"] as? NSNumber)?.doubleValue, progress.isFinite else { return }
                noteFlowExtent(body, token: token)
                let ready = (body["ready"] as? NSNumber)?.boolValue ?? false
                if ready, var current = loaded, current.token == token {
                    current.bridgeReady = true
                    loaded = current
                    if let webView {
                        if current.style != style || current.pageTurn != pageTurn { restyle(webView) }
                        syncPageKeys(in: webView)
                        clearSelectionIfNeeded(in: webView)
                        paintAnnotations(in: webView)
                        if autoScrollScriptActive || autoScrollRun != nil { sendAutoScroll(in: webView) }
                    }
                }
                let text = String(((body["text"] as? String) ?? "").prefix(200))
                let missed = (body["missed"] as? NSNumber)?.boolValue ?? false
                model.didReport(
                    token: token, progress: min(max(progress, 0), 1), text: text, ready: ready, missed: missed,
                    paged: ((body["pageCount"] as? NSNumber)?.intValue ?? 0) > 0
                )
                reportPages(body, token: token)
            case "autoScrollEnd":
                guard token == loaded?.token, token == model.display?.token, loaded?.bridgeReady == true,
                      let run = (body["run"] as? NSNumber)?.intValue else { return }
                model.autoScroll.bridgeRunDidEnd(run)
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
                let occurrence = (body["occurrence"] as? NSNumber)?.intValue ?? 0
                let catalogSource = body["catalogSrc"] as? String
                let scale = webView.traitCollection.displayScale
                let size = webView.window?.bounds.size ?? webView.bounds.size
                let longest = max(size.width, size.height) * max(scale, 1) * 2
                let maxPixelSize = Int(min(max(longest, 512), ComicImageDecoder.maxDecodedSide))
                confirmLongPress(body)
                model.showImage(
                    source: source, catalogSource: catalogSource, occurrence: occurrence,
                    maxPixelSize: maxPixelSize, scale: max(scale, 1)
                )
            default:
                break
            }
        }

        private func activateFootnote(_ body: [String: Any], token: Int, source: URL) {
            guard let loaded, loaded.token == token, token == model.display?.token,
                  Self.sameDocument(source, loaded.url),
                  let href = body["href"] as? String, !href.isEmpty,
                  let relative = URLComponents(string: href), relative.scheme == nil, relative.host == nil,
                  let fragment = relative.percentEncodedFragment, !fragment.isEmpty,
                  let url = URL(string: href, relativeTo: loaded.url)?.absoluteURL,
                  url.scheme == EPUBContentServer.scheme, url.host == loaded.url.host else { return }
            guard style.footnotePopupEnabled,
                  let label = body["label"] as? String,
                  let text = body["bodyText"] as? String, text.utf16.count <= 32_000,
                  let truncated = body["isTruncated"] as? Bool,
                  let crossChapter = body["needsCrossChapterLookup"] as? Bool else {
                model.followLink(url, from: loaded.chapter)
                return
            }
            model.activateFootnote(
                href: href, url: url, fragment: fragment, chapter: loaded.chapter, label: String(label.prefix(256)),
                bodyText: text, isTruncated: truncated, needsCrossChapterLookup: crossChapter,
                requiresFootnoteContext: (body["requiresFootnoteContext"] as? Bool) ?? false
            )
        }

        private func matchesZoomSetting(_ body: [String: Any]) -> Bool {
            let longPress = (body["longPress"] as? NSNumber)?.boolValue == true
            return style.layout.imageZoom == (longPress ? .longPress : .tap)
        }

        private func confirmLongPress(_ body: [String: Any]) {
            guard (body["longPress"] as? NSNumber)?.boolValue == true, model.zoom == nil, model.canNavigate else { return }
            ReaderHaptics.play(.quickAction, enabled: style.hapticsEnabled)
        }

        private func reportPages(_ body: [String: Any], token: Int) {
            guard let index = (body["pageIndex"] as? NSNumber)?.intValue,
                  let count = (body["pageCount"] as? NSNumber)?.intValue else { return }
            let size = webView?.bounds.size ?? .zero
            let currentStyle = loaded?.style ?? style
            let currentTurn = loaded?.pageTurn ?? pageTurn
            let layoutKey = EPUBPageLayoutKey(
                width: (body["layoutWidth"] as? NSNumber)?.intValue ?? Int(size.width.rounded()),
                height: (body["layoutHeight"] as? NSNumber)?.intValue ?? Int(size.height.rounded()),
                css: currentStyle.css,
                customFontFamily: currentStyle.customFontFamily,
                paged: currentStyle.layout.paged,
                verticalWriting: currentStyle.layout.verticalWriting,
                horizontalMargin: currentStyle.layout.horizontalMargin,
                verticalMargin: currentStyle.layout.verticalMargin,
                renderMode: loaded?.mode ?? model.renderMode,
                spread: currentTurn.showsSpread(in: size)
            )
            let perScreen = (body["screenColumns"] as? NSNumber)?.intValue ?? 1
            model.didReportPages(
                token: token, index: index, count: count, perScreen: perScreen, layoutKey: layoutKey,
                settled: (body["pagesSettled"] as? NSNumber)?.boolValue ?? true,
                contentReflowed: (body["contentReflowed"] as? NSNumber)?.boolValue ?? false,
                matchPage: (body["matchPageIndex"] as? NSNumber)?.intValue,
                matchY: (body["matchY"] as? NSNumber)?.doubleValue
            )
        }

        private func curl(step: Int, id: Int, token: Int, in webView: WKWebView) {
            let page = PageCurlView(
                capturing: webView, liftsRightEdge: (step > 0) != style.layout.pageRTL(pageProgression),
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

        private func dropCurl() {
            curlView?.removeFromSuperview()
            curlView = nil
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences
        ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            preferences.allowsContentJavaScript = false
            guard let url = navigationAction.request.url, navigationAction.targetFrame?.isMainFrame == true else {
                return (.cancel, preferences)
            }
            if let loaded, Self.sameDocument(url, loaded.url) {
                if navigationAction.navigationType == .linkActivated,
                   style.layout.paged || style.layout.verticalWriting {
                    model.followLink(url, from: loaded.chapter)
                    return (.cancel, preferences)
                }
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
            configurePinch(in: webView)
            model.didFinishLoading(token: loaded.token)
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

@MainActor
private final class ReaderEPUBWebView: WKWebView {
    var isPrivateDocument = false {
        didSet { if isPrivateDocument != oldValue { syncDrags() } }
    }
    private let suppressedDrags = NSHashTable<UIDragInteraction>.weakObjects()

    override func layoutSubviews() {
        super.layoutSubviews()
        if isPrivateDocument { syncDrags() }
    }

    private func syncDrags() {
        ReaderPrivateSelection.syncDrags(in: self, isPrivate: isPrivateDocument, suppressed: suppressedDrags)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if isPrivateDocument, ReaderPrivateSelection.blocks(action) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        guard isPrivateDocument else {
            super.copy(sender)
            return
        }
        callAsyncJavaScript(
            "return window.getSelection()?.toString() ?? '';", arguments: [:], in: nil, in: .defaultClient
        ) { result in
            guard case let .success(value) = result, let text = value as? String, !text.isEmpty else { return }
            Task { @MainActor in ReaderClipboard.copy(text, isSensitive: true) }
        }
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        if isPrivateDocument { ReaderPrivateSelection.strip(builder) }
    }
}

// The user content controller retains its handlers; this proxy keeps that from retaining the coordinator.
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
