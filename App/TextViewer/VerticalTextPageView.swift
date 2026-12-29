import CoreText
import Foundation
import ReaderCore
import SwiftUI
import TextEngine
import UIKit

enum TextPageStepResult {
    case moved
    case blocked
    case boundary
}

@MainActor
protocol TextReaderPageSurface: UIView {
    var displayID: Int { get }
    var hasTextInteraction: Bool { get }
    func step(_ direction: Int, animated: Bool, revealingChrome: Bool) -> TextPageStepResult
    func setSpokenBytes(_ bytes: Range<UInt64>?)
    func visibleSpeechStart() -> UInt64?
    func searchMatchY(in bytes: Range<UInt64>) -> Double?
    func keepSearchAnchor(at offset: UInt64)
    func prepareForManualPageTurn(chromeVisible: Bool, chromePinned: Bool)
    func setRetainedChrome(_ retained: Bool)
    func outgoingPicture(turning direction: Int) -> UIView?
    var windowBoundary: UInt64? { get }
}

extension TextViewport: TextReaderPageSurface {}

@MainActor
private final class VerticalPageCanvas: UIView {
    struct Highlight: Equatable {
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

    func verticalPosition(of character: Int) -> CGFloat? {
        guard let page, let lines = CTFrameGetLines(page.frame) as? [CTLine] else { return nil }
        for (index, line) in lines.enumerated() {
            let range = CTLineGetStringRange(line)
            guard character >= range.location, character < range.location + range.length else { continue }
            var origin = CGPoint.zero
            CTFrameGetLineOrigins(page.frame, CFRange(location: index, length: 1), &origin)
            let distance = CTLineGetOffsetForStringIndex(line, character, nil)
            let y = CTFrameGetPath(page.frame).boundingBoxOfPath.minY + origin.y - distance
            return bounds.height - page.anchor.y - (y - page.anchor.y) * page.scale
        }
        return nil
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

@MainActor
final class VerticalTextPageView: UIView, TextReaderPageSurface {
    let displayID: Int
    private var document: TextViewerDocument?
    private var style: TextViewportStyle?
    private var needsTypesetting = true
    private var pager: TextWindowPager?
    var preparedPages: TextPreparedPages?
    private var pageRects: [CGRect] = []
    private var pageIndex = 0
    private var pendingOpening: TextOpening?
    private var readingCharacter: Int?
    private var spokenBytes: Range<UInt64>?
    private var annotations: [BookAnnotation] = []
    private var searchRange: Range<UInt64>?
    private var needsSpeechRedraw = false
    private let canvas = VerticalPageCanvas()
    private var spreadCanvas: VerticalPageCanvas?
    private var slideCover: UIView?
    private var spreadPairing = 0
    var hasPrecedingWindow = false
    var hasFollowingWindow = false
    private(set) var windowBoundary: UInt64?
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
    private var pageFrameHold = ReaderPageFrameHold<TextPageFrame>()
    var progressCover: CGFloat = 0
    var outgoingPage: UIView?
    private let readerTap = UITapGestureRecognizer()
    private let pageSwipes = [UISwipeGestureRecognizer(), UISwipeGestureRecognizer()]

    var onPosition: ((UInt64, Bool, Bool) -> Void)?
    var onPage: ((TextWindowPagination) -> TextPagePosition?)?
    var onTap: ((CGPoint) -> Void)?
    var onSwipe: ((Bool) -> Void)?
    var onToggleChrome: (() -> Bool)?
    var onTurn: ((Int) -> Bool)?
    var onSpeechSpread: ((UInt64) -> Void)?
    var onLookup: ((String) -> Void)?

    var hasTextInteraction: Bool { false }

    private static let transitionKey = "verticalPageTurn"

    init(displayID: Int) {
        self.displayID = displayID
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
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
        if existing { pageFrameHold.recapture() }
        setNeedsLayout()
    }

    func stopPagination() {
        paginationTask?.cancel()
        paginationTask = nil
    }

    func setPageFrameHold(_ hold: ReaderPageFrameHold<TextPageFrame>, holding: Bool) {
        pageFrameHold = hold
        if hold.setHolding(holding), !holding { setNeedsLayout() }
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

    private func textRects(_ style: TextViewportStyle) -> [CGRect] {
        let frame = pageFrameHold.resolve(TextPageFrame(
            size: bounds.size, top: retainedChrome ? shownTopCover : 0,
            bottom: retainedChrome ? max(speechCover, shownBottomCover) : speechCover
        ))
        return Self.textRects(style, size: frame.size, top: frame.top, bottom: frame.bottom)
    }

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
        let spoken = spokenCharacters()
        if let spoken { readingCharacter = spoken.location }
        if recut || opening != nil {
            spreadPairing = TextViewport.pairing(of: pager)
            if opening == .end, !pager.isExact { spreadPairing = SpreadPaging.pairing(endingWith: pager.count) }
        }
        let shownPage = pager.page(containing: readingCharacter ?? 0)
        pageIndex = SpreadPaging.leadingPage(showing: shownPage, pagesPerScreen: pagesPerScreen, pairing: spreadPairing)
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

    private func showPage(transition: Int) {
        guard let pager, pager.hasPage(pageIndex) else { return }
        let outgoing: UIView?
        if transition != 0, bounds.width > 0 {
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
        if pageCurl, let style { return PageCurlView(capturing: self, liftsRightEdge: direction < 0, paper: style.paper) }
        return pageRects.count > 1 ? snapshotView(afterScreenUpdates: false) : canvas.snapshotView(afterScreenUpdates: false)
    }

    private var shownCanvases: [(canvas: VerticalPageCanvas, page: Int)] {
        [(canvas, pageIndex)] + (spreadCanvas.map { [($0, pageIndex + 1)] } ?? [])
    }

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

    private func renderPage() {
        for (index, shown) in shownCanvases.enumerated() {
            guard let pager, let style, index < pageRects.count, pager.hasPage(shown.page) else {
                shown.canvas.page = nil
                shown.canvas.highlights = []
                shown.canvas.spoken = nil
                continue
            }
            let rect = pageRects[index].offsetBy(dx: -shown.canvas.frame.minX, dy: -shown.canvas.frame.minY)
            let range = pager.range(shown.page)
            let beginsParagraph = pager.beginsParagraph(at: range.location)
            let origin = CGPoint(x: rect.minX, y: shown.canvas.bounds.height - rect.maxY)
            var page = pager.typesetting.verticalPage(
                pager.typesetting.attributedString(
                    pager.text(pager.layoutRange(shown.page)), beginsParagraph: beginsParagraph, color: style.text
                ),
                origin: origin
            )
            if page.length > range.length {
                // Core Text may fit context beyond the window edge; drawing it would repeat text.
                page = pager.typesetting.verticalPage(
                    pager.typesetting.attributedString(pager.text(range), beginsParagraph: beginsParagraph, color: style.text),
                    origin: origin
                )
            }
            shown.canvas.page = page
        }
        updateHighlights()
    }

    private func updateHighlights() {
        needsSpeechRedraw = false
        for shown in shownCanvases {
            guard let pager, let style, shown.canvas.page != nil, pager.hasPage(shown.page) else {
                shown.canvas.highlights = []
                shown.canvas.spoken = nil
                continue
            }
            let range = pager.range(shown.page)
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
            if let searchRange, let characters = document?.characterRange(for: searchRange), let part = local(characters) {
                shown.canvas.highlights.append(VerticalPageCanvas.Highlight(characters: part, color: style.highlight))
            }
        }
    }

    func setAnnotations(_ values: [BookAnnotation], searchRange: Range<UInt64>?) {
        guard annotations != values || self.searchRange != searchRange else { return }
        self.searchRange = searchRange
        annotations = values
        updateHighlights()
    }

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

    func step(_ direction: Int, animated: Bool, revealingChrome: Bool) -> TextPageStepResult {
        guard let pager, pendingOpening == nil else { return .blocked }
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
        case .adjacentWindow: return .boundary
        case let .followingWindow(from: page), let .precedingWindow(endingAt: page):
            windowBoundary = document?.byteOffset(at: pager.range(page).location)
            return .boundary
        }
        pageIndex = target
        resetAutoScrollPage()
        readingCharacter = pager.range(target).location
        showPage(transition: animated ? direction : 0)
        reportPosition(userMoved: true)
        return .moved
    }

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
            anchorByte: readingCharacter.flatMap { document.byteOffset(at: $0) }, pagesPerScreen: pagesPerScreen,
            lastPageStartByte: pager.starts.last.flatMap { document.byteOffset(at: $0) }
        )
        let report = userMoved || lastReport.map { $0.offset != offset || $0.atEnd != atEnd } ?? true
        if report { lastReport = (offset, atEnd) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if report { onPosition?(offset, userMoved && !followingSpeech, atEnd) }
            if pagination != reportedPagination {
                reportedPagination = pagination
                if let resolved = onPage?(pagination) { bookPagePosition = resolved }
            }
        }
    }

    func keepSearchAnchor(at offset: UInt64) {
        readingCharacter = document?.character(atOrAfter: offset)
    }

    func searchMatchY(in bytes: Range<UInt64>) -> Double? {
        guard bounds.height > 0, let pager, let hit = document?.characterRange(for: bytes) else { return nil }
        for shown in shownCanvases where pager.hasPage(shown.page) {
            let page = pager.range(shown.page)
            if NSLocationInRange(hit.location, page),
               let y = shown.canvas.verticalPosition(of: hit.location - page.location) {
                return Double((shown.canvas.frame.minY + y) / bounds.height)
            }
        }
        return nil
    }

    func visibleSpeechStart() -> UInt64? {
        guard let pager, pager.hasPage(pageIndex) else { return nil }
        return document?.byteOffset(at: pager.range(pageIndex).location)
    }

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
            if let boundary = document?.byteOffset(at: pager.range(leading).location) { onSpeechSpread?(boundary) }
            return false
        default: return false
        }
        readingCharacter = characters.location
        showPage(transition: 0)
        reportPosition(userMoved: false, followingSpeech: true)
        return true
    }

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
    let holdsPageFrame: Bool
    let style: TextViewportStyle
    let annotations: [BookAnnotation]
    let searchRange: Range<UInt64>?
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
        view.setPageFrameHold(handle.pageFrameHold, holding: holdsPageFrame)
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
        view.setAnnotations(annotations, searchRange: searchRange)
        view.setObstructions(
            speechActive: speechActive, speech: speechCover, shownBottom: shownBottomCover, shownTop: shownTopCover,
            chromeVisible: chromeVisible, chromePinned: chromePinned
        )
        view.progressCover = progressCover
        view.setSpokenBytes(handle.spokenBytes)
        context.coordinator.update(view.autoScrollTarget, for: view, handle: handle, controller: autoScroll)
    }
}
