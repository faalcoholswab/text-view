import Foundation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
final class TextViewportHandle {
    weak var view: (any TextReaderPageSurface)?
    var outgoingPage: UIView?
    var spokenBytes: Range<UInt64>?
    weak var autoScrollView: UIView?
    var autoScrollID: UUID?
}

@MainActor
final class TextAutoScrollLease {
    private var id: UUID?
    private var pending: Task<Void, Never>?
    private weak var controller: SmoothAutoScrollController?

    func update(_ target: SmoothAutoScrollTarget?, for view: UIView, handle: TextViewportHandle,
                controller: SmoothAutoScrollController) {
        if let target {
            guard id == nil, pending == nil else { return }
            self.controller = controller
            pending = Task { [weak self, weak view, weak handle] in
                guard let self, !Task.isCancelled else { return }
                pending = nil
                guard let view, let handle, handle.view === view else { return }
                id = controller.attach(target)
                handle.autoScrollView = view
                handle.autoScrollID = id
            }
        } else {
            detach()
        }
    }

    func detach() {
        pending?.cancel()
        pending = nil
        if let id, let controller { Task { controller.detach(id) } }
        id = nil
    }
}

struct TextViewportStyle: Equatable {
    let settings: ViewerSettings.Text
    let scale: CGFloat
    let rightToLeft: Bool
    let paged: Bool
    let text: UIColor
    let tint: UIColor
    let highlight: UIColor
    let paper: UIColor
    let landscape: Bool
    let highlightDialogue: Bool
    let bionicReadingEnabled: Bool
    let importedFontID: UUID?

    @MainActor
    init(settings: ViewerSettings.Text, scale: CGFloat, rightToLeft: Bool, paged: Bool,
         text: UIColor, tint: UIColor, highlight: UIColor, paper: UIColor, landscape: Bool,
         highlightDialogue: Bool = false, bionicReadingEnabled: Bool = false) {
        self.settings = settings
        self.scale = scale
        self.rightToLeft = rightToLeft
        self.paged = paged
        self.text = text
        self.tint = tint
        self.highlight = highlight
        self.paper = paper
        self.landscape = landscape
        self.highlightDialogue = highlightDialogue
        self.bionicReadingEnabled = bionicReadingEnabled
        importedFontID = ReaderFont.importedRecord(for: settings.customFontName)?.id
    }

    var hasTextStyling: Bool { highlightDialogue || bionicReadingEnabled }
    var pageColors: TextPageColors { TextPageColors(text: text, tint: tint, paper: paper) }

    func columns(forWidth width: CGFloat) -> TextSpreadLayout.Columns {
        TextSpreadLayout.columns(
            paged ? settings.pageSpread : .off, width: Double(width), landscape: landscape,
            horizontalMargin: settings.horizontalMargin, fontSize: settings.fontSize * Double(scale)
        )
    }

    var wordSpacingPoints: CGFloat? {
        settings.wordSpacing == 0 ? nil : CGFloat(settings.wordSpacing) * CGFloat(settings.fontSize) * scale
    }

    func hasSameLayout(as other: TextViewportStyle) -> Bool {
        settings == other.settings && scale == other.scale && rightToLeft == other.rightToLeft
            && paged == other.paged && importedFontID == other.importedFontID && landscape == other.landscape
            && highlightDialogue == other.highlightDialogue && bionicReadingEnabled == other.bionicReadingEnabled
    }

    @MainActor
    var attributes: [NSAttributedString.Key: Any] {
        let size = CGFloat(settings.fontSize) * scale
        let font = ReaderFont.resolvedUIFont(for: settings, size: size)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = settings.alignment == .justified ? .justified : (rightToLeft ? .right : .left)
        paragraph.lineHeightMultiple = CGFloat(settings.lineHeightMultiple)
        paragraph.paragraphSpacing = CGFloat(settings.paragraphSpacing)
        paragraph.firstLineHeadIndent = CGFloat(settings.firstLineIndent) * size
        paragraph.hyphenationFactor = settings.hyphenation ? 1 : 0
        // TextKit's default breaks Hangul between any two syllables.
        paragraph.lineBreakStrategy = .hangulWordPriority
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: text, .paragraphStyle: paragraph
        ]
        if settings.letterSpacing != 0 { attributes[.kern] = CGFloat(settings.letterSpacing) * size }
        return attributes
    }
}

@MainActor
struct TextViewportRepresentable: UIViewRepresentable {
    let handle: TextViewportHandle
    let autoScroll: SmoothAutoScrollController
    let document: TextViewerDocument
    let displayID: Int
    let prepared: TextPreparedWindow?
    let opening: TextOpening
    let arrival: Int
    let announcesArrival: Bool
    let hasPreceding: Bool
    let hasFollowing: Bool
    let curl: Bool
    let speechActive: Bool
    let speechCover: CGFloat
    let shownBottomCover: CGFloat
    let progressCover: CGFloat
    let shownTopCover: CGFloat
    let chromeVisible: Bool
    let chromePinned: Bool
    let style: TextViewportStyle
    let displayEffects: TextViewport.DisplayEffects
    let annotations: [BookAnnotation]
    let onHighlight: (ReaderAnnotationSelection, HighlightColor) -> Void
    let onNote: (ReaderAnnotationSelection) -> Void
    let onLookup: (String) -> Void
    let onPosition: (UInt64, Bool, Bool) -> Void
    let onPage: (TextWindowPagination) -> TextPagePosition?
    let onEdge: (Int, UInt64, UInt64) -> Void
    let onManualNavigation: () -> Void
    let onTap: (CGPoint) -> Void
    let onSwipe: (Bool) -> Void
    let onInteraction: (Bool) -> Void
    let onToggleChrome: () -> Bool
    let onTurn: (Int) -> Bool
    let onSpeechSpread: (UInt64) -> Void

    func makeCoordinator() -> TextAutoScrollLease { TextAutoScrollLease() }
    func makeUIView(context: Context) -> TextViewport {
        let view = TextViewport(displayID: displayID, prepared: prepared?.scroll)
        view.setDisplayEffects(displayEffects)
        return view
    }
    static func dismantleUIView(_ view: TextViewport, coordinator: TextAutoScrollLease) {
        view.stopPagination()
        coordinator.detach()
    }

    func updateUIView(_ view: TextViewport, context: Context) {
        if handle.view !== view {
            if arrival != 0 { view.outgoingPage = handle.outgoingPage }
            handle.outgoingPage = nil
        }
        handle.view = view
        view.onPosition = onPosition
        view.onPage = onPage
        view.preparedPages = prepared?.pages
        view.onEdge = onEdge
        view.onManualNavigation = onManualNavigation
        view.onTap = onTap
        view.onSwipe = onSwipe
        view.onInteraction = onInteraction
        view.onToggleChrome = onToggleChrome
        view.onTurn = onTurn
        view.onSpeechSpread = onSpeechSpread
        view.onHighlight = onHighlight
        view.onNote = onNote
        view.onLookup = onLookup
        view.pageCurl = curl
        view.hasPrecedingWindow = hasPreceding
        view.hasFollowingWindow = hasFollowing
        view.setDisplayEffects(displayEffects)
        view.configure(
            document, style: style, opening: opening, arrival: arrival, announcesArrival: announcesArrival
        )
        view.setAnnotations(annotations)
        view.setObstructions(
            speechActive: speechActive, speech: speechCover, shownBottom: shownBottomCover, shownTop: shownTopCover,
            chromeVisible: chromeVisible, chromePinned: chromePinned
        )
        view.progressCover = progressCover
        view.setSpokenBytes(handle.spokenBytes)
        context.coordinator.update(style.paged ? nil : view.autoScrollTarget, for: view, handle: handle, controller: autoScroll)
    }
}
