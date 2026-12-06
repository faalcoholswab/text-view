import ReaderCore
import SwiftUI
import UIKit
import WebKit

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
    let onChapterTurn: (Int) -> Bool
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
            // A WKWebView cannot change its scheme handler after creation.
            coordinator.invalidateForServerMismatch(in: webView)
            return
        }
        if coordinator.model !== model {
            coordinator.rebind(model: model, in: webView)
        }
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
