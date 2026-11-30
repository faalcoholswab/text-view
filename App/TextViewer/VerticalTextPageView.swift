import CoreText
import Foundation
import ReaderCore
import SwiftUI
import TextEngine
import UIKit

/// What the reader's turn, read-aloud and key paths need from a page view, horizontal or vertical.
@MainActor
protocol TextReaderPageSurface: UIView {
    var displayID: Int { get }
    var hasTextInteraction: Bool { get }
    func step(_ direction: Int, animated: Bool, revealingChrome: Bool) -> Bool
    func setSpokenBytes(_ bytes: Range<UInt64>?)
    func visibleSpeechStart() -> UInt64?
    func prepareForManualPageTurn(chromeVisible: Bool, chromePinned: Bool)
    func setRetainedChrome(_ retained: Bool)
    /// What a turn in `direction` into another window leaves for that window to animate away.
    func outgoingPicture(turning direction: Int) -> UIView?
    /// Set when `step` returned false: the source byte the adjacent window starts at (forward) or
    /// ends at (backward) so spreads stay whole; nil means the window's own edge.
    var windowBoundary: UInt64? { get }
}

extension TextViewport: TextReaderPageSurface {}

/// Draws one vertical page's Core Text frame, laid out in this view's coordinates (flipped), at
/// the page's scale (below 1 only for a column larger than the page). Highlights (saved ones and
/// the word read aloud) are painted behind the glyphs from the frame's own line geometry, so they
/// change without typesetting the page again.
@MainActor
private final class VerticalPageCanvas: UIView {
    struct Highlight: Equatable {
        /// UTF-16 units of the frame's string.
        let characters: NSRange
        let color: UIColor
    }

    var page: TextPageTypesetting.VerticalPage? {
        didSet { setNeedsDisplay() }
    }
    var highlights: [Highlight] = [] {
        didSet { if highlights != oldValue { setNeedsDisplay() } }
    }
    var spoken: Highlight? {
        didSet { if spoken != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), let page else { return }
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        if page.scale != 1 {
            context.translateBy(x: page.anchor.x, y: page.anchor.y)
            context.scaleBy(x: page.scale, y: page.scale)
            context.translateBy(x: -page.anchor.x, y: -page.anchor.y)
        }
        for highlight in highlights + (spoken.map { [$0] } ?? []) { fill(highlight, of: page, in: context) }
        CTFrameDraw(page.frame, context)
        context.restoreGState()
    }

    /// Fills the glyphs of each column that show `highlight`'s characters, from the frame's own
    /// glyph runs (so a run laid out in the other direction marks its own glyphs, not the span
    /// between two carets). A vertical line runs down from its origin (Core Text coordinates,
    /// origins relative to the frame path's box), glyph positions measure along it, and its
    /// glyphs lie between `descent` left and `ascent` right of the origin.
    private func fill(_ highlight: Highlight, of page: TextPageTypesetting.VerticalPage, in context: CGContext) {
        guard highlight.characters.length > 0, let lines = CTFrameGetLines(page.frame) as? [CTLine], !lines.isEmpty else {
            return
        }
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(page.frame, CFRange(location: 0, length: 0), &origins)
        let box = CTFrameGetPath(page.frame).boundingBoxOfPath
        context.setFillColor(highlight.color.cgColor)
        for (line, origin) in zip(lines, origins) {
            let lineRange = CTLineGetStringRange(line)
            guard NSIntersectionRange(highlight.characters, NSRange(location: lineRange.location, length: lineRange.length)).length > 0,
                  let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            var spans: [(start: CGFloat, end: CGFloat)] = []
            for run in runs { spans += Self.spans(of: run, showing: highlight.characters) }
            guard !spans.isEmpty else { continue }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let x = box.minX + origin.x
            let y = box.minY + origin.y
            // Overlapping spans (kerning) are merged so a translucent color is not painted twice.
            spans.sort { $0.start < $1.start }
            var merged: [(start: CGFloat, end: CGFloat)] = []
            for span in spans {
                if let last = merged.last, span.start <= last.end {
                    merged[merged.count - 1].end = max(last.end, span.end)
                } else {
                    merged.append(span)
                }
            }
            for span in merged where span.end > span.start {
                context.fill(CGRect(x: x - descent, y: y - span.end, width: ascent + descent, height: span.end - span.start))
            }
        }
    }

    /// The extents along the line of `run`'s glyphs whose clusters hold any of `characters`.
    private static func spans(of run: CTRun, showing characters: NSRange) -> [(start: CGFloat, end: CGFloat)] {
        let count = CTRunGetGlyphCount(run)
        let runRange = CTRunGetStringRange(run)
        guard count > 0,
              NSIntersectionRange(characters, NSRange(location: runRange.location, length: runRange.length)).length > 0 else {
            return []
        }
        var indices = Array(repeating: CFIndex(0), count: count)
        var positions = Array(repeating: CGPoint.zero, count: count)
        var advances = Array(repeating: CGSize.zero, count: count)
        CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
        CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
        CTRunGetAdvances(run, CFRange(location: 0, length: 0), &advances)
        // A glyph's cluster runs from its string index to the run's next larger one (glyph order
        // follows the visual order, which is reversed in a right-to-left run).
        let starts = Array(Set(indices)).sorted()
        var clusterEnds: [CFIndex: CFIndex] = [:]
        var nextStarts: [CFIndex] = Array(starts.dropFirst())
        nextStarts.append(runRange.location + runRange.length)
        for (start, next) in zip(starts, nextStarts) {
            clusterEnds[start] = next
        }
        var spans: [(start: CGFloat, end: CGFloat)] = []
        for glyph in 0..<count {
            let start = indices[glyph]
            let next = clusterEnds[start] ?? start + 1
            guard NSIntersectionRange(characters, NSRange(location: start, length: max(1, next - start))).length > 0 else {
                continue
            }
            let a = positions[glyph].x
            let b = a + advances[glyph].width
            spans.append((min(a, b), max(a, b)))
        }
        return spans
    }

    func character(at point: CGPoint) -> Int? {
        guard let page, page.length > 0,
              let lines = CTFrameGetLines(page.frame) as? [CTLine], !lines.isEmpty else { return nil }
        let x = page.anchor.x + (point.x - page.anchor.x) / page.scale
        let y = page.anchor.y + (bounds.height - point.y - page.anchor.y) / page.scale
        var origins = Array(repeating: CGPoint.zero, count: lines.count)
        CTFrameGetLineOrigins(page.frame, CFRange(location: 0, length: 0), &origins)
        let rect = CTFrameGetPath(page.frame).boundingBoxOfPath
        let localX = x - rect.minX
        let localY = y - rect.minY
        guard let column = origins.indices.min(by: { abs(origins[$0].x - localX) < abs(origins[$1].x - localX) }) else {
            return nil
        }
        let line = lines[column]
        let distance = origins[column].y - localY
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        guard abs(origins[column].x - localX) <= max(ascent + descent, 12),
              distance >= 0, distance < width else { return nil }
        let index = CTLineGetStringIndexForPosition(line, CGPoint(x: distance, y: 0))
        return (0..<page.length).contains(index) ? index : nil
    }
}

/// One loaded window as CJK vertical writing: Core Text columns run top to bottom and stack from
/// right to left (`kCTFrameProgressionAttributeName` = right to left, `kCTVerticalFormsAttributeName`),
/// and pages turn right to left. Each page is laid out and drawn by
/// `TextPageTypesetting.verticalPage`, the function the index measures with, and pages come from
/// `TextWindowPager` (the book index's once it is ready). Always paged; there is no scrolling.
///
/// Core Text has no range selection; a long press looks up the word at that point.
/// Read-aloud turns to the spoken word's page and paints that word behind its glyphs, as saved
/// highlights are painted (read-only); VoiceOver reads the shown page and turns pages.
@MainActor
final class VerticalTextPageView: UIView, TextReaderPageSurface {
    let displayID: Int
    private var document: TextViewerDocument?
    private var style: TextViewportStyle?
    private var needsTypesetting = true
    private var pager: TextWindowPager?
    /// This document's first pages, cut off the main thread.
    var preparedPages: TextPreparedPages?
    /// The text areas of the shown pages, in reading order (a spread's first page on the right).
    private var pageRects: [CGRect] = []
    private var pageIndex = 0
    private var pendingOpening: TextOpening?
    /// The reader's place in the window. Only the opening, an explicit turn and following the
    /// spoken word move it; every cut (a new page size or style) shows the page holding it.
    private var readingCharacter: Int?
    private var spokenBytes: Range<UInt64>?
    private var annotations: [BookAnnotation] = []
    /// A spoken word arrived while a layout was due; the next layout paints it whatever it changes.
    private var needsSpeechRedraw = false
    private let canvas = VerticalPageCanvas()
    /// The second page of a two-page spread, left of the first: only while a spread shows, and
    /// only as large as its column.
    private var spreadCanvas: VerticalPageCanvas?
    private var slideCover: UIView?
    /// Spreads start at pages of this parity (`SpreadPaging`).
    private var spreadPairing = 0
    var hasPrecedingWindow = false
    var hasFollowingWindow = false
    private(set) var windowBoundary: UInt64?
    /// Turns curl the page away (`PageCurlView`) instead of sliding.
    var pageCurl = false
    private var pagesPerScreen: Int { max(1, pageRects.count) }
    private var paginationTask: Task<Void, Never>?
    private var lastReport: (offset: UInt64, atEnd: Bool)?
    private var reportedPagination: TextWindowPagination?
    private var bookPagePosition: TextPagePosition?
    private var arrivalTransition = 0
    private var announcesArrival = false
    private var speechCover: CGFloat = 0
    private var shownBottomCover: CGFloat = 0
    private var shownTopCover: CGFloat = 0
    private var chromeVisible = true
    private var retainedChrome = false
    var progressCover: CGFloat = 0
    /// The picture of the page a turn left, pushed out by this window's first page.
    var outgoingPage: UIView?
    private let readerTap = UITapGestureRecognizer()
    private let pageSwipes = [UISwipeGestureRecognizer(), UISwipeGestureRecognizer()]

    var onPosition: ((UInt64, Bool, Bool) -> Void)?
    var onPage: ((TextWindowPagination) -> TextPagePosition?)?
    var onTap: ((CGPoint) -> Void)?
    /// Called with true for a swipe toward the left.
    var onSwipe: ((Bool) -> Void)?
    var onToggleChrome: (() -> Bool)?
    var onTurn: ((Int) -> Bool)?
    /// Read-aloud reached a spread this window ends inside; the window from this page start shows it.
    var onSpeechSpread: ((UInt64) -> Void)?
    var onLookup: ((String) -> Void)?

    /// No selection exists in vertical pages.
    var hasTextInteraction: Bool { false }

    private static let transitionKey = "verticalPageTurn"

    init(displayID: Int) {
        self.displayID = displayID
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        // A page turn slides both pages side by side; neither shows outside the page.
        clipsToBounds = true
        addSubview(canvas)
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "본문")
        accessibilityTraits = [.staticText, .causesPageTurn]
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "메뉴 보기/숨기기")) { [weak self] _ in self?.onToggleChrome?() ?? false },
            UIAccessibilityCustomAction(name: String(localized: "다음 쪽")) { [weak self] _ in self?.onTurn?(1) ?? false },
            UIAccessibilityCustomAction(name: String(localized: "이전 쪽")) { [weak self] _ in self?.onTurn?(-1) ?? false },
            UIAccessibilityCustomAction(name: String(localized: "사전 찾기")) { [weak self] _ in self?.lookUpCurrentWord() ?? false }
        ]
        readerTap.addTarget(self, action: #selector(tapped(_:)))
        addGestureRecognizer(readerTap)
        let lookup = UILongPressGestureRecognizer(target: self, action: #selector(lookUpWord(_:)))
        addGestureRecognizer(lookup)
        readerTap.require(toFail: lookup)
        for (swipe, direction) in zip(pageSwipes, [UISwipeGestureRecognizer.Direction.left, .right]) {
            swipe.direction = direction
            swipe.addTarget(self, action: #selector(swiped(_:)))
            addGestureRecognizer(swipe)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func lookUpWord(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, slideCover == nil else { return }
        for (shown, page) in shownCanvases where shown.page != nil {
            if let index = shown.character(at: gesture.location(in: shown)), let word = term(at: index, page: page) {
                onLookup?(word)
                return
            }
        }
    }

    private func lookUpCurrentWord() -> Bool {
        guard let onLookup, slideCover == nil, let pager, pager.hasPage(pageIndex) else { return false }
        let range = pager.range(pageIndex)
        guard range.length > 0 else { return false }
        let offset = readingCharacter.flatMap { NSLocationInRange($0, range) ? $0 - range.location : nil } ?? 0
        let string = pager.text(range) as NSString
        var target = offset
        while target < string.length {
            let sequence = string.rangeOfComposedCharacterSequence(at: target)
            let piece = string.substring(with: sequence)
            if piece.rangeOfCharacter(from: .whitespacesAndNewlines.union(.punctuationCharacters)) == nil { break }
            target = NSMaxRange(sequence)
        }
        guard let word = term(at: target < string.length ? target : offset, page: pageIndex) else { return false }
        onLookup(word)
        return true
    }

    private func term(at index: Int, page: Int) -> String? {
        guard let pager, pager.hasPage(page) else { return nil }
        let string = pager.text(pager.range(page)) as NSString
        guard index >= 0, index < string.length else { return nil }
        var match: String?
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byWords) {
            word, range, _, stop in
            if NSLocationInRange(index, range) {
                match = word
                stop.pointee = true
            }
        }
        if let match { return match }
        let fallback = string.substring(with: string.rangeOfComposedCharacterSequence(at: index))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    func configure(
        _ document: TextViewerDocument, style: TextViewportStyle, opening: TextOpening, arrival: Int,
        announcesArrival: Bool
    ) {
        guard self.style != style else { return }
        let existing = self.document != nil
        let colorsOnly = existing && self.style.map { $0.hasSameLayout(as: style) } == true
        self.style = style
        if !existing {
            self.document = document
            pendingOpening = opening
            arrivalTransition = arrival
            self.announcesArrival = announcesArrival
        }
        if colorsOnly {
            renderPage()
            return
        }
        needsTypesetting = true
        setNeedsLayout()
    }

    func stopPagination() {
        paginationTask?.cancel()
        paginationTask = nil
    }

    func setObstructions(
        speechActive: Bool, speech: CGFloat, shownBottom: CGFloat, shownTop: CGFloat,
        chromeVisible: Bool, chromePinned: Bool
    ) {
        let retained = chromeVisible && (chromePinned || speechActive)
        let changed = speechCover != speech || shownBottomCover != shownBottom || shownTopCover != shownTop
            || retainedChrome != retained
        speechCover = speech
        shownBottomCover = shownBottom
        shownTopCover = shownTop
        self.chromeVisible = chromeVisible
        retainedChrome = retained
        if changed { setNeedsLayout() }
    }

    func setRetainedChrome(_ retained: Bool) {
        guard retainedChrome != retained else { return }
        retainedChrome = retained
        setNeedsLayout()
    }

    func prepareForManualPageTurn(chromeVisible: Bool, chromePinned: Bool) {
        setObstructions(
            speechActive: false, speech: 0, shownBottom: progressCover, shownTop: shownTopCover,
            chromeVisible: chromeVisible, chromePinned: chromePinned
        )
        layoutIfNeeded()
    }

    // MARK: Layout

    /// The shown pages' text areas in reading order: the reader's side margins (a spread's
    /// columns, its first page on the right, as vertical pages lie), clear of the bars that stay up.
    private func textRects(_ style: TextViewportStyle) -> [CGRect] {
        Self.textRects(
            style, size: bounds.size, top: retainedChrome ? shownTopCover : 0,
            bottom: retainedChrome ? max(speechCover, shownBottomCover) : speechCover
        )
    }

    /// The text areas of a view of `size` whose pages clear `top` and `bottom`.
    static func textRects(_ style: TextViewportStyle, size: CGSize, top: CGFloat, bottom: CGFloat) -> [CGRect] {
        let columns = style.columns(forWidth: size.width)
        let height = max(1, size.height - top - bottom)
        return (0..<columns.count).reversed().map {
            CGRect(x: CGFloat(columns.columnX($0)), y: top, width: CGFloat(columns.columnWidth), height: height)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if canvas.frame != bounds { canvas.frame = bounds }
        if bounds.width != autoScrollMeasuredWidth {
            // The dwell measures one page width: a rotation or Split View resize waits out the rest
            // of the progress made so far against the new width.
            autoScrollMeasuredWidth = bounds.width
            autoScrollMaximumChanged?()
        }
        guard let style, let document, bounds.width > 0, bounds.height > 0 else { return }
        let rects = textRects(style)
        let size = rects[0].size
        let opening = pendingOpening
        var recut = false
        if needsTypesetting || pager?.typesetting.pageSize != size {
            needsTypesetting = false
            // The page area exactly as it is drawn: the index is keyed and cut to it.
            let typesetting = TextPageTypesetting(style: style, vertical: true, pageSize: size)
            if pager?.typesetting != typesetting {
                stopPagination()
                pager = TextWindowPager(document: document, typesetting: typesetting, prepared: preparedPages)
                recut = true
            }
        }
        let moved = pageRects != rects
        let spreadChanged = pageRects.count != rects.count
        pageRects = rects
        arrangeSpreadCanvas(rects)
        guard let pager, recut || opening != nil || spreadChanged else {
            // A spoken word deferred to this layout is painted even when nothing else changed.
            if !followSpokenWord() {
                if moved { renderPage() } else if needsSpeechRedraw { updateHighlights() }
            }
            return
        }
        pendingOpening = nil
        switch opening {
        case .start?: readingCharacter = 0
        case .end?:
            while pager.cutNext() {}
            readingCharacter = pager.starts.last ?? 0
        case .offset(let offset)?: readingCharacter = document.character(atOrAfter: offset)
        case nil: break
        }
        // Every cut is resolved against the anchor; while read aloud, the spoken word is the anchor.
        let spoken = spokenCharacters()
        if let spoken { readingCharacter = spoken.location }
        if recut || opening != nil {
            spreadPairing = TextViewport.pairing(of: pager)
            // A turn back arrived: the window's last page closes its spread.
            if opening == .end, !pager.isExact { spreadPairing = SpreadPaging.pairing(endingWith: pager.count) }
        }
        let shownPage = pager.page(containing: readingCharacter ?? 0)
        pageIndex = SpreadPaging.leadingPage(showing: shownPage, pagesPerScreen: pagesPerScreen, pairing: spreadPairing)
        // A spoken spread this window cannot fill reloads from its start, as following the word does.
        if spoken != nil, case let .followingWindow(from: leading) = SpreadPaging.follow(
            page: shownPage, pagesPerScreen: pagesPerScreen, pairing: spreadPairing,
            hasFollowing: hasFollowingWindow, hasPage: pager.hasPage
        ), let boundary = document.byteOffset(at: pager.range(leading).location) {
            onSpeechSpread?(boundary)
        }
        let transition = opening != nil ? arrivalTransition : 0
        arrivalTransition = 0
        showPage(transition: transition)
        reportPosition(userMoved: false, followingSpeech: spoken != nil)
        if recut {
            paginationTask = pager.finish { [weak self] in self?.reportPosition(userMoved: false) }
        }
        if opening != nil, announcesArrival {
            announcesArrival = false
            if UIAccessibility.isVoiceOverRunning {
                Task { @MainActor [weak self] in self?.announcePage() }
            }
        }
    }

    private func spokenCharacters() -> NSRange? {
        spokenBytes.flatMap { document?.characterRange(for: $0) }
    }

    // MARK: Pages

    /// Shows the current page; a nonzero `transition` slides the previous page out beside it.
    private func showPage(transition: Int) {
        guard let pager, pager.hasPage(pageIndex) else { return }
        let outgoing: UIView?
        if transition != 0, bounds.width > 0 {
            // A turn into this window brings the previous window's picture; a turn inside it
            // pictures the pages shown now.
            outgoing = outgoingPage ?? (canvas.page != nil ? outgoingPicture(turning: transition) : nil)
        } else {
            outgoing = nil
        }
        outgoingPage = nil
        endSlide()
        renderPage()
        if let curl = outgoing as? PageCurlView {
            curl.frame = bounds
            addSubview(curl)
            slideCover = curl
            curl.run { [weak self, weak curl] in
                guard let self, let curl, slideCover === curl else { return }
                slideCover = nil
            }
        } else if let outgoing {
            startSlide(outgoing, forward: transition > 0)
        }
    }

    func outgoingPicture(turning direction: Int) -> UIView? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        // Pages lie right to left: a forward turn lifts the left edge.
        if pageCurl, let style { return PageCurlView(capturing: self, liftsRightEdge: direction < 0, paper: style.paper) }
        return pageRects.count > 1 ? snapshotView(afterScreenUpdates: false) : canvas.snapshotView(afterScreenUpdates: false)
    }

    /// The canvases of the shown pages, in reading order, with the page index each shows.
    private var shownCanvases: [(canvas: VerticalPageCanvas, page: Int)] {
        [(canvas, pageIndex)] + (spreadCanvas.map { [($0, pageIndex + 1)] } ?? [])
    }

    /// Adds, places or removes the second page's canvas: it covers the second column and half
    /// the gutter on each side, never the whole view.
    private func arrangeSpreadCanvas(_ rects: [CGRect]) {
        guard rects.count > 1 else {
            spreadCanvas?.removeFromSuperview()
            spreadCanvas = nil
            return
        }
        let gutter = max(0, rects[0].minX - rects[1].maxX)
        let frame = CGRect(x: rects[1].minX - gutter / 2, y: 0, width: rects[1].width + gutter, height: bounds.height)
        let spread = spreadCanvas ?? {
            let made = VerticalPageCanvas()
            insertSubview(made, aboveSubview: canvas)
            spreadCanvas = made
            return made
        }()
        if spread.frame != frame { spread.frame = frame }
    }

    /// Lays each shown page out with `TextPageTypesetting.verticalPage`, as the cutter measured
    /// it, from the page start through its paragraph. The frame depends only on the page, its
    /// area and the style; the spoken word and saved highlights are painted over it
    /// (`updateHighlights`).
    private func renderPage() {
        for (index, shown) in shownCanvases.enumerated() {
            guard let pager, let style, index < pageRects.count, pager.hasPage(shown.page) else {
                shown.canvas.page = nil
                shown.canvas.highlights = []
                shown.canvas.spoken = nil
                continue
            }
            // The page area in the canvas's own coordinates.
            let rect = pageRects[index].offsetBy(dx: -shown.canvas.frame.minX, dy: -shown.canvas.frame.minY)
            let range = pager.range(shown.page)
            let beginsParagraph = pager.beginsParagraph(at: range.location)
            // Core Text's origin is bottom-left; the canvas flips its context, so the page area is flipped here.
            let origin = CGPoint(x: rect.minX, y: shown.canvas.bounds.height - rect.maxY)
            var page = pager.typesetting.verticalPage(
                pager.typesetting.attributedString(
                    pager.text(pager.layoutRange(shown.page)), beginsParagraph: beginsParagraph, color: style.text
                ),
                origin: origin
            )
            if page.length > range.length {
                // A page cut here at the window's end: what fits after it is the next window's text.
                page = pager.typesetting.verticalPage(
                    pager.typesetting.attributedString(pager.text(range), beginsParagraph: beginsParagraph, color: style.text),
                    origin: origin
                )
            }
            shown.canvas.page = page
        }
        updateHighlights()
    }

    /// Paints the spoken word and the saved highlights on the shown pages, without typesetting them.
    private func updateHighlights() {
        needsSpeechRedraw = false
        for shown in shownCanvases {
            guard let pager, let style, shown.canvas.page != nil, pager.hasPage(shown.page) else {
                shown.canvas.highlights = []
                shown.canvas.spoken = nil
                continue
            }
            let range = pager.range(shown.page)
            // The frame's string starts at the page start.
            func local(_ characters: NSRange) -> NSRange? {
                let visible = NSIntersectionRange(characters, range)
                return visible.length > 0 ? NSRange(location: visible.location - range.location, length: visible.length) : nil
            }
            shown.canvas.spoken = spokenCharacters().flatMap(local).map {
                VerticalPageCanvas.Highlight(characters: $0, color: style.highlight)
            }
            shown.canvas.highlights = annotations.compactMap { annotation -> VerticalPageCanvas.Highlight? in
                guard case let .textByteRange(start, end) = annotation.anchor, start < end,
                      let characters = document?.characterRange(for: start..<end), let part = local(characters) else {
                    return nil
                }
                return VerticalPageCanvas.Highlight(
                    characters: part, color: annotation.color.annotationColor.withAlphaComponent(0.32)
                )
            }
        }
    }

    /// Saved highlights of this book, painted read-only (vertical pages have no selection).
    func setAnnotations(_ values: [BookAnnotation]) {
        guard annotations != values else { return }
        annotations = values
        updateHighlights()
    }

    /// Both pages move together, side by side, in this clipped view: one render-server animation of
    /// `sublayerTransform` carries the canvas and the outgoing picture. Pages lie right to left, so a
    /// forward turn brings the next page in from the left.
    private func startSlide(_ outgoing: UIView, forward: Bool) {
        let width = bounds.width
        let direction: CGFloat = forward ? -1 : 1
        outgoing.frame = bounds.offsetBy(dx: -direction * width, dy: 0)
        outgoing.isUserInteractionEnabled = false
        addSubview(outgoing)
        slideCover = outgoing
        let slide = CABasicAnimation(keyPath: "sublayerTransform.translation.x")
        slide.fromValue = direction * width
        slide.toValue = 0
        slide.duration = 0.28
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.3, 1)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak outgoing] in
            MainActor.assumeIsolated {
                guard let self, let outgoing, self.slideCover === outgoing else { return }
                self.endSlide()
            }
        }
        layer.add(slide, forKey: Self.transitionKey)
        CATransaction.commit()
    }

    private func endSlide() {
        layer.removeAnimation(forKey: Self.transitionKey)
        slideCover?.removeFromSuperview()
        slideCover = nil
    }

    /// Returns false only at a window edge, where the model loads the adjacent window (from
    /// `windowBoundary` when a spread would otherwise be split).
    func step(_ direction: Int, animated: Bool, revealingChrome: Bool) -> Bool {
        guard let pager, pendingOpening == nil else { return true }
        windowBoundary = nil
        let target: Int
        switch SpreadPaging.turn(
            from: pageIndex, direction: direction, pagesPerScreen: pagesPerScreen,
            hasPreceding: hasPrecedingWindow, hasFollowing: hasFollowingWindow, hasPage: pager.hasPage
        ) {
        case let .show(page): target = page
        case .restartPairing:
            spreadPairing = 0
            target = 0
        case .adjacentWindow: return false
        case let .followingWindow(from: page), let .precedingWindow(endingAt: page):
            windowBoundary = document?.byteOffset(at: pager.range(page).location)
            return false
        }
        pageIndex = target
        resetAutoScrollPage()
        readingCharacter = pager.range(target).location
        showPage(transition: animated ? direction : 0)
        reportPosition(userMoved: true)
        return true
    }

    // This Core Text surface has real pages, not a scrollable canvas. Use one page-width of
    // travel as its dwell interval, then let the existing pager advance the column layout. Nothing
    // moves meanwhile, so the controller waits on a deadline rather than display frames.
    private var autoScrollPageProgress: CGFloat = 0
    private var autoScrollMeasuredWidth: CGFloat = 0
    private var autoScrollMaximumChanged: (@MainActor () -> Void)?

    func resetAutoScrollPage() { autoScrollPageProgress = 0 }

    var canAutoAdvance: Bool {
        guard pendingOpening == nil, let pager else { return false }
        return !pager.isComplete || pageIndex + pagesPerScreen < pager.count
    }

    var autoScrollTarget: SmoothAutoScrollTarget {
        SmoothAutoScrollTarget(interactionView: { [weak self] in self }, snapshot: { [weak self] in
            guard let self, window != nil, pendingOpening == nil, pager != nil, bounds.width > 0 else { return nil }
            return .init(offset: autoScrollPageProgress, minimum: 0, maximum: bounds.width, isInteracting: hasTextInteraction)
        }, setOffset: { [weak self] in self?.autoScrollPageProgress = $0 }, dwells: true,
        observeMaximum: { [weak self] in self?.autoScrollMaximumChanged = $0 })
    }

    // MARK: Position

    private func reportPosition(userMoved: Bool, followingSpeech: Bool = false) {
        guard let document, let pager, pager.hasPage(pageIndex),
              let offset = document.byteOffset(at: pager.range(pageIndex).location) else { return }
        let atEnd = pager.isComplete
            && SpreadPaging.screen(from: pageIndex, pagesPerScreen: pagesPerScreen, shows: pager.count - 1)
        let lower = min(document.firstByteOffset, document.nextWindowByteOffset)
        let upper = max(document.firstByteOffset, document.nextWindowByteOffset)
        let pagination = TextWindowPagination(
            layout: pager.typesetting, byteRange: lower..<upper, pageIndex: pageIndex, pageCount: pager.count,
            pageStartByte: offset, isComplete: pager.isComplete, isExact: pager.isExact,
            // The stable source place, not the page start: relayouts and replacements reopen there.
            anchorByte: readingCharacter.flatMap { document.byteOffset(at: $0) }, pagesPerScreen: pagesPerScreen
        )
        let report = userMoved || lastReport.map { $0.offset != offset || $0.atEnd != atEnd } ?? true
        if report { lastReport = (offset, atEnd) }
        // Layout may run inside a SwiftUI update; publish after it.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if report { onPosition?(offset, userMoved && !followingSpeech, atEnd) }
            if pagination != reportedPagination {
                reportedPagination = pagination
                if let resolved = onPage?(pagination) { bookPagePosition = resolved }
            }
        }
    }

    func visibleSpeechStart() -> UInt64? {
        guard let pager, pager.hasPage(pageIndex) else { return nil }
        return document?.byteOffset(at: pager.range(pageIndex).location)
    }

    /// Follows the spoken word to its page. Before the first layout (or while a new cut is due)
    /// it is only kept; `layoutSubviews` resolves it against the pages it cuts.
    func setSpokenBytes(_ bytes: Range<UInt64>?) {
        guard bytes != spokenBytes else { return }
        spokenBytes = bytes
        guard pager != nil, pendingOpening == nil, !layer.needsLayout() else {
            needsSpeechRedraw = true
            setNeedsLayout()
            return
        }
        if !followSpokenWord() { updateHighlights() }
    }

    /// Turns to the spoken word's page if it is on another one; true when it turned (and drew).
    /// A word past the last page (layout context) is the next window's, which the model loads.
    private func followSpokenWord() -> Bool {
        guard let pager, let characters = spokenCharacters(), pager.shows(characters.location) else { return false }
        let page = pager.page(containing: characters.location)
        guard !SpreadPaging.screen(from: pageIndex, pagesPerScreen: pagesPerScreen, shows: page) else { return false }
        switch SpreadPaging.follow(
            page: page, pagesPerScreen: pagesPerScreen, pairing: spreadPairing,
            hasFollowing: hasFollowingWindow, hasPage: pager.hasPage
        ) {
        case let .show(leading): pageIndex = leading
        case let .followingWindow(from: leading):
            // The window ends inside the word's spread: the model reloads from it.
            if let boundary = document?.byteOffset(at: pager.range(leading).location) { onSpeechSpread?(boundary) }
            return false
        default: return false
        }
        readingCharacter = characters.location
        showPage(transition: 0)
        reportPosition(userMoved: false, followingSpeech: true)
        return true
    }

    // MARK: Interaction and accessibility

    override var accessibilityValue: String? {
        get {
            guard let pager, pager.hasPage(pageIndex) else { return nil }
            let shown = (pageIndex..<(pageIndex + pagesPerScreen)).filter { pager.hasPage($0) }
            return shown.map { pager.text(pager.range($0)) }.joined(separator: "\n")
        }
        set { super.accessibilityValue = newValue }
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let step: Int
        switch direction {
        // Pages lie right to left: content to the left is the next page.
        case .up, .right, .next: step = 1
        case .down, .left, .previous: step = -1
        @unknown default: return false
        }
        let before = pageIndex
        guard onTurn?(step) == true else { return false }
        if pageIndex != before {
            Task { @MainActor [weak self] in self?.announcePage() }
        }
        return true
    }

    /// The book page from the model: with the total only once the index is ready.
    private func announcePage() {
        guard pager != nil, let resolved = bookPagePosition else { return }
        UIAccessibility.post(notification: .pageScrolled, argument: TextViewport.pageAnnouncement(resolved))
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        onTap?(point)
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        onSwipe?(gesture.direction == .left)
    }
}

@MainActor
struct VerticalTextPageRepresentable: UIViewRepresentable {
    let handle: TextViewportHandle
    let autoScroll: SmoothAutoScrollController
    let document: TextViewerDocument
    let displayID: Int
    /// This window's typesetting done off the main thread, if any.
    let prepared: TextPreparedWindow?
    let opening: TextOpening
    let arrival: Int
    let announcesArrival: Bool
    /// The book continues before or after this window.
    let hasPreceding: Bool
    let hasFollowing: Bool
    /// Turns curl instead of sliding.
    let curl: Bool
    let speechActive: Bool
    let speechCover: CGFloat
    let shownBottomCover: CGFloat
    let progressCover: CGFloat
    let shownTopCover: CGFloat
    let chromeVisible: Bool
    let chromePinned: Bool
    let style: TextViewportStyle
    let annotations: [BookAnnotation]
    let onLookup: (String) -> Void
    let onPosition: (UInt64, Bool, Bool) -> Void
    let onPage: (TextWindowPagination) -> TextPagePosition?
    let onTap: (CGPoint) -> Void
    let onSwipe: (Bool) -> Void
    let onToggleChrome: () -> Bool
    let onTurn: (Int) -> Bool
    let onSpeechSpread: (UInt64) -> Void

    func makeCoordinator() -> TextAutoScrollLease { TextAutoScrollLease() }
    func makeUIView(context: Context) -> VerticalTextPageView { VerticalTextPageView(displayID: displayID) }
    static func dismantleUIView(_ view: VerticalTextPageView, coordinator: TextAutoScrollLease) {
        view.stopPagination()
        coordinator.detach()
    }

    func updateUIView(_ view: VerticalTextPageView, context: Context) {
        if handle.view !== view {
            if arrival != 0 { view.outgoingPage = handle.outgoingPage }
            handle.outgoingPage = nil
        }
        handle.view = view
        view.onPosition = onPosition
        view.onPage = onPage
        view.onTap = onTap
        view.onSwipe = onSwipe
        view.onToggleChrome = onToggleChrome
        view.onTurn = onTurn
        view.onSpeechSpread = onSpeechSpread
        view.onLookup = onLookup
        view.preparedPages = prepared?.pages
        view.pageCurl = curl
        view.hasPrecedingWindow = hasPreceding
        view.hasFollowingWindow = hasFollowing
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
        context.coordinator.update(view.autoScrollTarget, for: view, handle: handle, controller: autoScroll)
    }
}
