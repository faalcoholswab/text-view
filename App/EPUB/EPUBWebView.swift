import ReaderCore
import SwiftUI
import UIKit
import WebKit

/// The only bridge to WebKit: one `WKWebView` that shows one chapter at a time from this book's
/// scheme handler. The view model owns all state; this view applies its display requests and
/// reports positions, link taps, and image taps back.
@MainActor
struct EPUBWebView: UIViewRepresentable {
    let model: EPUBViewerViewModel
    let server: EPUBContentServer
    let style: EPUBReaderStyle
    let pageTurn: EPUBPageTurn
    let background: UIColor
    let nativeKeyFocus: ReaderNativeKeyFocus
    let annotations: [BookAnnotation]
    let clearSelectionRevision: Int
    let onAnnotationSelection: (ReaderAnnotationSelection?) -> Void
    let onAnnotationTap: (UUID) -> Void
    /// The script reached a chapter edge: -1 opens the previous chapter at its end, 1 the next at its start.
    let onChapterTurn: (Int) -> Bool
    /// A tap in the middle of the page.
    let onToggleChrome: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            model: model, server: server, style: style, pageTurn: pageTurn, onChapterTurn: onChapterTurn,
            onToggleChrome: onToggleChrome
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let view = context.coordinator.makeWebView(background: background)
        nativeKeyFocus.surface = view
        return view
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onChapterTurn = onChapterTurn
        coordinator.onToggleChrome = onToggleChrome
        coordinator.onAnnotationSelection = onAnnotationSelection
        coordinator.onAnnotationTap = onAnnotationTap
        if !coordinator.isBound(to: server) {
            // A WKWebView's scheme handler is fixed at creation; never display or report progress
            // for a different book/server through an old coordinator.
            coordinator.invalidateForServerMismatch(in: webView)
            return
        }
        if coordinator.model !== model {
            coordinator.rebind(model: model, in: webView)
        }
        // Runs on every position and page report; WebKit forwards each background change to the
        // web process, so only an actual change is applied.
        if coordinator.appliedBackground != background {
            coordinator.appliedBackground = background
            webView.backgroundColor = background
            webView.scrollView.backgroundColor = background
            webView.underPageBackgroundColor = background
        }
        Coordinator.configureScrolling(webView, paged: style.layout.paged)
        coordinator.syncAutoScroll(in: webView, paged: style.layout.paged)
        coordinator.apply(style: style, pageTurn: pageTurn, in: webView)
        coordinator.purge(generation: model.cacheGeneration)
        coordinator.syncAnnotations(annotations, clearRevision: clearSelectionRevision, in: webView)
        coordinator.show(model.display, in: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.detach(webView)
    }
}
