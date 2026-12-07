import CoreGraphics
import Foundation
import ReaderCore
import TextEngine
import UIKit

@MainActor
final class TextViewport: UITextView, UITextViewDelegate {
    struct DisplayEffects: Equatable {
        var highlightDialogue = false
        var bionicReadingEnabled = false
        var edgeBrightnessSwipeEnabled = false
        var isSecretVault = false

        var hasTextStyling: Bool { highlightDialogue || bionicReadingEnabled }
    }

    private enum InitialPosition { case start, end, character(Int) }
    private struct ScrollGeometry: Equatable {
        let viewportSize: CGSize
        let contentSize: CGSize
        let insets: UIEdgeInsets
    }
    private struct AutoScrollLineLayout: Equatable {
        let geometry: ScrollGeometry
        let containerWidth: CGFloat
        let textInsets: UIEdgeInsets
        let textRevision: Int
    }
    private struct PageGeometry: Equatable {
        let width: CGFloat
        let height: CGFloat
        let textRevision: Int
    }

    private let readerStorage: NSTextStorage
    private let pageLayout: PageLayoutManager
    let displayID: Int
    private var style: TextViewportStyle?
    private var displayEffects = DisplayEffects()
    private var document: TextViewerDocument?
    private var paged = false
    private var pendingPosition: InitialPosition?
    private var readingCharacter: Int?
    private var spokenBytes: Range<UInt64>?
    private var speechHighlight: NSRange?
    private var annotations: [BookAnnotation] = []
    private var scrollReference: (offset: CGFloat, geometry: ScrollGeometry)?
    private var autoScrollLine = TextScrollLineCache<AutoScrollLineLayout>()
    private var isUpdatingScrollGeometry = false
    private var lastReport: (offset: UInt64, atEnd: Bool)?
    private var pendingReport: (offset: UInt64, userMoved: Bool, atEnd: Bool)?
    private var reportedPagination: TextWindowPagination?
    private var bookPagePosition: TextPagePosition?
    private var isStepping = false
    private var speechCover: CGFloat = 0
    private var shownBottomCover: CGFloat = 0
    var progressCover: CGFloat = 0
    private var shownTopCover: CGFloat = 0
    private var chromeVisible = true
    private var retainedChrome = false
    private var editMenuPresented = false
    private var editMenuRevision = 0
    private var lastInteraction = false
    private var textRevision = 0
    private var pageGeometry: PageGeometry?
    private var pager: TextWindowPager?
    private var paginationTask: Task<Void, Never>?
    private var pageIndex = 0
    private var shownPage: NSRange?
    private var storageBase = 0
    private var storageHoldsWindow = false
    private var preparedText: (typesetting: TextPageTypesetting, color: UIColor)?
    var preparedPages: TextPreparedPages?
    private var shownPageOversized = false
    private var pageTop: CGFloat = 0
    private var pageLimit: CGFloat = 0
    var outgoingPage: UIView?
    private var transitionCover: UIView?
    private var arrivalTransition = 0
    private var announcesArrival = false
    private var spreadPairing = 0
    var hasPrecedingWindow = false
    var hasFollowingWindow = false
    private(set) var windowBoundary: UInt64?
    var pageCurl = false
    private var companion: TextViewport?
    private var companionFrame = CGRect.zero
    private weak var leader: TextViewport?
    private var pagesPerScreen: Int { companion == nil ? 1 : 2 }
    private static let edgePull: CGFloat = 32
    private let readerTap = UITapGestureRecognizer()
    private let pageSwipes = [UISwipeGestureRecognizer(), UISwipeGestureRecognizer()]
    private let tapDelegate = TextViewportTapDelegate()
    var onPosition: ((UInt64, Bool, Bool) -> Void)?
    var onPage: ((TextWindowPagination) -> TextPagePosition?)?
    var onEdge: ((Int, UInt64, UInt64) -> Void)?
    var onManualNavigation: (() -> Void)?
    var onTap: ((CGPoint) -> Void)?
    var onSwipe: ((Bool) -> Void)?
    var onInteraction: ((Bool) -> Void)?
    var onToggleChrome: (() -> Bool)?
    var onTurn: ((Int) -> Bool)?
    var onSpeechSpread: ((UInt64) -> Void)?
    var onHighlight: ((ReaderAnnotationSelection, HighlightColor) -> Void)?
    var onNote: ((ReaderAnnotationSelection) -> Void)?
    var onLookup: ((String) -> Void)?
    var onSearchSelection: ((String) -> Void)?

    var hasTextInteraction: Bool {
        selectedRange.length > 0 || editMenuPresented || companion?.hasTextInteraction == true
    }
    private static let pageSlideKey = "pageSlide"
    private static let pageSlideDuration: CFTimeInterval = 0.28

    init(displayID: Int, prepared: TextPreparedScroll? = nil) {
        self.displayID = displayID
        let container: NSTextContainer
        if let prepared, let parts = prepared.take() {
            readerStorage = parts.storage
            pageLayout = parts.manager
            container = parts.container
            preparedText = (prepared.typesetting, prepared.color)
            storageHoldsWindow = true
        } else {
            let storage = NSTextStorage()
            readerStorage = storage
            let manager = PageLayoutManager()
            pageLayout = manager
            container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
            storage.addLayoutManager(manager)
            manager.addTextContainer(container)
            container.widthTracksTextView = true
            container.lineFragmentPadding = 0
        }
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        backgroundColor = .clear
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        delegate = self
        accessibilityCustomActions = (accessibilityCustomActions ?? []) + [
            UIAccessibilityCustomAction(name: String(localized: "메뉴 보기/숨기기")) { [weak self] _ in self?.onToggleChrome?() ?? false },
            UIAccessibilityCustomAction(name: String(localized: "다음 쪽")) { [weak self] _ in self?.onTurn?(1) ?? false },
            UIAccessibilityCustomAction(name: String(localized: "이전 쪽")) { [weak self] _ in self?.onTurn?(-1) ?? false }
        ]

        readerTap.addTarget(self, action: #selector(tapped(_:)))
        readerTap.cancelsTouchesInView = true
        readerTap.delegate = tapDelegate
        addGestureRecognizer(readerTap)
        for (swipe, direction) in zip(pageSwipes, [UISwipeGestureRecognizer.Direction.left, .right]) {
            swipe.direction = direction
            swipe.addTarget(self, action: #selector(swiped(_:)))
            swipe.delegate = tapDelegate
            swipe.isEnabled = false
            addGestureRecognizer(swipe)
        }
        tapDelegate.shouldReceive = { [weak self] gesture in
            guard let self else { return false }
            let interacting = (leader ?? self).hasTextInteraction
            if gesture === readerTap { return !interacting && !isDecelerating }
            if pageSwipes.contains(where: { $0 === gesture }) { return paged && !interacting }
            return true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func stopPagination() {
        paginationTask?.cancel()
        paginationTask = nil
    }

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture is UITapGestureRecognizer, gesture !== readerTap, !hasTextInteraction { return false }
        if gesture === panGestureRecognizer, displayEffects.edgeBrightnessSwipeEnabled {
            let velocity = panGestureRecognizer.velocity(in: self)
            let origin = gesture.location(in: self).x - bounds.minX - panGestureRecognizer.translation(in: self).x
            if abs(velocity.y) > abs(velocity.x) * 1.5,
               EdgeSwipeBrightnessMath.isInLeftEdgeZone(
                   x: Double(origin), width: Double(bounds.width), edgeFraction: EdgeSwipeBrightnessMath.defaultEdgeFraction
               ) {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    func prepareForManualPageTurn(chromeVisible: Bool, chromePinned: Bool) {
        setObstructions(
            speechActive: false, speech: 0, shownBottom: progressCover, shownTop: shownTopCover,
            chromeVisible: chromeVisible, chromePinned: chromePinned
        )
        layoutIfNeeded()
    }

    func setObstructions(
        speechActive: Bool, speech: CGFloat, shownBottom: CGFloat, shownTop: CGFloat,
        chromeVisible: Bool, chromePinned: Bool
    ) {
        let nextRetained = chromeVisible && (chromePinned || speechActive)
        let changed = speechCover != speech
            || shownBottomCover != shownBottom
            || shownTopCover != shownTop
            || self.chromeVisible != chromeVisible
            || retainedChrome != nextRetained
        speechCover = speech
        shownBottomCover = shownBottom
        shownTopCover = shownTop
        self.chromeVisible = chromeVisible
        setRetainedChrome(nextRetained)
        companion.map(shareObstructions)
        if paged && changed { setNeedsLayout() }
    }

    func setRetainedChrome(_ retained: Bool) {
        if paged {
            guard retainedChrome != retained else { return }
            retainedChrome = retained
            companion.map(shareObstructions)
            setNeedsLayout()
            return
        }
        retainedChrome = retained
        var insets = contentInset
        insets.top = retained ? shownTopCover : 0
        insets.bottom = retained ? max(speechCover, shownBottomCover) : speechCover
        guard insets != contentInset else { return }
        let position = clampedOffset
        let wasAtEnd = endOffset > 0 && endOffset - position < 0.5
        let wasUpdating = isUpdatingScrollGeometry
        isUpdatingScrollGeometry = true
        defer { isUpdatingScrollGeometry = wasUpdating }
        isStepping = false
        contentInset = insets
        setReadingOffset(wasAtEnd ? endOffset : position, animated: false)
        reportPosition()
    }

    func setDisplayEffects(_ effects: DisplayEffects) {
        let needsStyling = effects.highlightDialogue != displayEffects.highlightDialogue
            || effects.bionicReadingEnabled != displayEffects.bionicReadingEnabled
        displayEffects = effects
        companion?.displayEffects = effects
        guard needsStyling, let document, let style else { return }
        self.style = nil
        configure(document, style: style, opening: .start, arrival: 0, announcesArrival: false)
    }

    func configure(
        _ document: TextViewerDocument, style: TextViewportStyle, opening: TextOpening, arrival: Int,
        announcesArrival: Bool
    ) {
        guard self.style != style else { return }
        if let current = self.style, self.document != nil, current.hasSameLayout(as: style),
           !displayEffects.hasTextStyling {
            applyColors(style)
            companion?.applyColors(style)
            return
        }
        let existing = self.document != nil
        let initial: InitialPosition
        switch opening {
        case .start: initial = .start
        case .end: initial = .end
        case .offset(let offset): initial = .character(document.character(atOrAfter: offset))
        }
        let position = pendingPosition ?? (existing ? .character(readingCharacter ?? currentCharacter()) : initial)
        pendingPosition = position
        if !existing {
            arrivalTransition = arrival
            self.announcesArrival = announcesArrival
        }
        self.document = document
        self.style = style
        setSpeechHighlight(nil)
        tintColor = style.tint
        pageLayout.overrideTextColor = nil
        if paged != style.paged || !existing {
            paged = style.paged
            isStepping = false
            isScrollEnabled = true
            panGestureRecognizer.isEnabled = !paged
            scrollsToTop = !paged
            pageSwipes.forEach { $0.isEnabled = paged }
            shownPage = nil
            pageTop = 0
            pageLimit = 0
            contentInset = .zero
            contentOffset = .zero
            drawOnly(paged ? NSRange(location: 0, length: 0) : nil)
            if !paged { retainedChrome = false }
        }
        stopPagination()
        pager = nil
        if !style.paged {
            if !displayEffects.hasTextStyling, let preparedText, preparedText.typesetting == TextPageTypesetting(
                style: style, vertical: false, pageSize: preparedText.typesetting.pageSize
            ) {
                if preparedText.color != style.text { pageLayout.overrideTextColor = style.text }
            } else {
                let attributes = style.attributes
                readerStorage.beginEditing()
                if !storageHoldsWindow {
                    readerStorage.replaceCharacters(in: NSRange(location: 0, length: readerStorage.length), with: document.text)
                    storageHoldsWindow = true
                    storageBase = 0
                    shownPage = nil
                }
                readerStorage.setAttributes(attributes, range: NSRange(location: 0, length: readerStorage.length))
                if let wordKern = style.wordSpacingPoints {
                    TextPageTypesetting.widenWordSpaces(readerStorage, by: wordKern, kern: attributes[.kern] as? CGFloat)
                }
                if let continuation = document.leadingContinuation,
                   let paragraph = attributes[.paragraphStyle] as? NSParagraphStyle, paragraph.firstLineHeadIndent != 0,
                   let unindented = paragraph.mutableCopy() as? NSMutableParagraphStyle {
                    unindented.firstLineHeadIndent = 0
                    readerStorage.addAttribute(.paragraphStyle, value: unindented, range: continuation)
                }
                applyDisplayStyling(to: readerStorage, style: style)
                readerStorage.endEditing()
            }
            updateAnnotationPaint()
        }
        preparedText = nil
        textRevision += 1
        pageGeometry = nil
        setNeedsLayout()
    }

    private func applyDisplayStyling(to attributed: NSMutableAttributedString, style: TextViewportStyle) {
        guard displayEffects.hasTextStyling, attributed.length > 0 else { return }
        let output = TextDisplayTransform.apply(to: attributed.string, options: .init(
            highlightDialogue: displayEffects.highlightDialogue,
            bionicReadingEnabled: displayEffects.bionicReadingEnabled
        ))

        func safeRange(_ span: TextDisplayTransform.UTF16Span) -> NSRange? {
            guard span.location >= 0, span.location < attributed.length, span.length > 0,
                  span.length <= attributed.length - span.location else { return nil }
            return NSRange(location: span.location, length: span.length)
        }

        if !output.dialogueSpans.isEmpty {
            let color = dialogueColor(style)
            for span in output.dialogueSpans {
                guard let range = safeRange(span) else { continue }
                attributed.addAttribute(.foregroundColor, value: color, range: range)
            }
        }

        if !output.bionicBoldSpans.isEmpty {
            let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
            let boldFont = paged ? nil : font.flatMap { font -> UIFont? in
                let traits = font.fontDescriptor.symbolicTraits.union(.traitBold)
                guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else { return nil }
                let bold = UIFont(descriptor: descriptor, size: font.pointSize)
                return bold.familyName == font.familyName ? bold : nil
            }
            for span in output.bionicBoldSpans {
                guard let range = safeRange(span) else { continue }
                if let boldFont {
                    attributed.addAttribute(.font, value: boldFont, range: range)
                } else {
                    // The exact page index uses the original font's glyph advances.
                    attributed.addAttribute(.strokeWidth, value: -2.0, range: range)
                }
            }
        }
    }

    private func dialogueColor(_ style: TextViewportStyle) -> UIColor {
        let text = style.text.resolvedColor(with: traitCollection)
        let accent = style.tint.resolvedColor(with: traitCollection)
        var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (tintRed, tintGreen, tintBlue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        guard text.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              accent.getRed(&tintRed, green: &tintGreen, blue: &tintBlue, alpha: nil) else { return text }
        return UIColor(
            red: red * 0.7 + tintRed * 0.3, green: green * 0.7 + tintGreen * 0.3,
            blue: blue * 0.7 + tintBlue * 0.3, alpha: alpha
        )
    }

    private func applyColors(_ style: TextViewportStyle) {
        self.style = style
        tintColor = style.tint
        pageLayout.overrideTextColor = style.text
        if let speechHighlight { pageLayout.speechHighlight = (speechHighlight, style.highlight) }
        let total = layoutManager.numberOfGlyphs
        guard total > 0 else { return }
        let all = NSRange(location: 0, length: total)
        let drawn = pageLayout.drawnGlyphs.map { NSIntersectionRange($0, all) } ?? all
        if drawn.length > 0 { layoutManager.invalidateDisplay(forGlyphRange: drawn) }
    }

    override func layoutSubviews() {
        if leader != nil {
            super.layoutSubviews()
            pinPage()
            return
        }
        let previousOffset = clampedOffset
        let wasUpdating = isUpdatingScrollGeometry
        isUpdatingScrollGeometry = true
        defer { isUpdatingScrollGeometry = wasUpdating }
        if let style, bounds.width > 0 {
            let top = paged && retainedChrome ? shownTopCover : 0
            let layout = Self.columnInsets(style, width: bounds.width, top: top)
            let insets = layout.insets
            if textContainerInset != insets { textContainerInset = insets }
            if !paged, !textContainer.widthTracksTextView {
                let width = Self.textArea(insets: insets, size: bounds.size, bottom: 0).width
                if textContainer.size.width != width {
                    textContainer.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
                }
            }
            arrangeCompanion(layout.columns.count == 2 ? layout.columns : nil, column: 1 - layout.own, top: top)
        }
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        defer { updateSpeechFollowing() }
        if paged {
            layoutPages()
            pinPage()
            return
        }
        guard let position = pendingPosition else {
            if clampedOffset != previousOffset || scrollReference?.geometry != scrollGeometry { reportPosition() }
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let y: CGFloat
        switch position {
        case .start: y = 0
        case .end: y = endOffset
        case .character(let character):
            if character < textStorage.length {
                let glyph = layoutManager.glyphIndexForCharacter(at: character)
                y = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            } else {
                y = endOffset
            }
        }
        isStepping = false
        setReadingOffset(y, animated: false)
        pendingPosition = nil
        reportPosition()
    }

    private func layoutPages() {
        guard let document, let style else { return }
        let area = Self.textArea(insets: textContainerInset, size: bounds.size, bottom: pageBottomCover)
        let geometry = PageGeometry(width: area.width, height: area.height, textRevision: textRevision)
        let position = pendingPosition
        guard geometry != pageGeometry || position != nil else { return }
        let kept = readingCharacter ?? currentCharacter()
        if textContainer.size.width != geometry.width {
            textContainer.size = CGSize(width: geometry.width, height: CGFloat.greatestFiniteMagnitude)
        }
        let typesetting = TextPageTypesetting(
            style: style, vertical: false, pageSize: CGSize(width: geometry.width, height: geometry.height)
        )
        let recut = pager?.typesetting != typesetting
        if recut {
            stopPagination()
            let pager = TextWindowPager(document: document, typesetting: typesetting, prepared: preparedPages)
            self.pager = pager
            shownPage = nil
        }
        guard let pager else { return }
        pageGeometry = geometry
        if recut || position != nil { spreadPairing = Self.pairing(of: pager) }
        switch position {
        case .start: pageIndex = leadingPage(showing: 0)
        case .end:
            while pager.cutNext() {}
            if !pager.isExact { spreadPairing = SpreadPaging.pairing(endingWith: pager.count) }
            pageIndex = leadingPage(showing: pager.count - 1)
        case .character(let character):
            pageIndex = leadingPage(showing: pager.page(containing: character))
            readingCharacter = character
        case nil: pageIndex = leadingPage(showing: pager.page(containing: kept))
        }
        pendingPosition = nil
        showPage(transition: position != nil ? arrivalTransition : 0)
        reportPosition()
        if recut {
            paginationTask = pager.finish { [weak self] in self?.reportPosition() }
        }
        if position != nil {
            arrivalTransition = 0
            if announcesArrival {
                announcesArrival = false
                if UIAccessibility.isVoiceOverRunning {
                    Task { @MainActor [weak self] in self?.announcePage() }
                }
            }
        }
    }

    private var pageBottomCover: CGFloat { retainedChrome ? max(speechCover, shownBottomCover) : speechCover }

    static func columnInsets(
        _ style: TextViewportStyle, width: CGFloat, top: CGFloat
    ) -> (insets: UIEdgeInsets, columns: TextSpreadLayout.Columns, own: Int) {
        let columns = style.columns(forWidth: width)
        let own = columns.count == 2 && style.rightToLeft ? 1 : 0
        let left = CGFloat(columns.columnX(own))
        let insets = UIEdgeInsets(top: top, left: left, bottom: 0, right: width - left - CGFloat(columns.columnWidth))
        return (insets, columns, own)
    }

    static func textArea(insets: UIEdgeInsets, size: CGSize, bottom: CGFloat) -> CGSize {
        CGSize(width: max(1, size.width - insets.left - insets.right), height: max(1, size.height - insets.top - bottom))
    }

    static func pairing(of pager: TextWindowPager) -> Int {
        guard pager.isExact, let exact = pager.document.exactPages else { return 0 }
        return SpreadPaging.pairing(firstBookPage: exact.firstPageIndex)
    }

    private func leadingPage(showing page: Int) -> Int {
        SpreadPaging.leadingPage(showing: page, pagesPerScreen: pagesPerScreen, pairing: spreadPairing)
    }

    func setSpokenBytes(_ bytes: Range<UInt64>?) {
        guard bytes != spokenBytes else { return }
        spokenBytes = bytes
        if bytes == nil {
            setSpeechHighlight(nil)
            companion?.highlightSpokenWord(nil)
        } else if layer.needsLayout() || pendingPosition != nil || bounds.width <= 0 || bounds.height <= 0
                    || (paged && pageGeometry == nil) {
            setNeedsLayout()
        } else {
            updateSpeechFollowing()
        }
    }

    private var speechTextBand: (top: CGFloat, bottom: CGFloat) {
        let top = max(contentInset.top, chromeVisible ? shownTopCover : 0)
        let bottom = max(contentInset.bottom, chromeVisible ? shownBottomCover : speechCover)
        let y = contentOffset.y - textContainerInset.top
        return (y + top, y + bounds.height - bottom)
    }

    func visibleSpeechStart() -> UInt64? {
        guard pendingPosition == nil, let fragment = line(at: speechTextBand.top + 0.01) else { return nil }
        var character = storageBase
            + layoutManager.characterRange(forGlyphRange: fragment.glyphs, actualGlyphRange: nil).location
        if paged, let shownPage, shownPage.length > 0 {
            character = min(max(character, shownPage.location), NSMaxRange(shownPage) - 1)
        }
        return document?.byteOffset(at: character)
    }

    private func setSpeechHighlight(_ range: NSRange?) {
        guard range != speechHighlight else { return }
        let totalLength = textStorage.length
        let old = speechHighlight.flatMap {
            let clamped = NSIntersectionRange($0, NSRange(location: 0, length: totalLength))
            return clamped.length > 0 ? clamped : nil
        }
        let next = range.flatMap {
            let clamped = NSIntersectionRange($0, NSRange(location: 0, length: totalLength))
            return clamped.length > 0 ? clamped : nil
        }
        speechHighlight = next
        guard old != nil || next != nil else { return }
        if let next, let highlight = style?.highlight {
            pageLayout.speechHighlight = (next, highlight)
        } else {
            pageLayout.speechHighlight = nil
        }
        if let old {
            layoutManager.invalidateDisplay(forCharacterRange: old)
        }
        if let next {
            layoutManager.invalidateDisplay(forCharacterRange: next)
        }
    }

    private func updateSpeechFollowing() {
        guard pendingPosition == nil, let bytes = spokenBytes, let word = document?.characterRange(for: bytes) else {
            setSpeechHighlight(nil)
            companion?.highlightSpokenWord(nil)
            return
        }
        let shown: NSRange
        if paged {
            guard let pager, let page = shownPage else { return }
            let follows = !isDragging && !isDecelerating && !hasTextInteraction
            let screen = companion?.shownPage.map { NSUnionRange(page, $0) } ?? page
            if follows, NSIntersectionRange(word, screen).length == 0, pager.shows(word.location) {
                switch SpreadPaging.follow(
                    page: pager.page(containing: word.location), pagesPerScreen: pagesPerScreen,
                    pairing: spreadPairing, hasFollowing: hasFollowingWindow, hasPage: pager.hasPage
                ) {
                case let .show(leading):
                    pageIndex = leading
                    showPage(transition: 0)
                    reportPosition(followingSpeech: true)
                case let .followingWindow(from: leading):
                    if let boundary = document?.byteOffset(at: pager.range(leading).location) {
                        onSpeechSpread?(boundary)
                    }
                default:
                    break
                }
            }
            companion?.highlightSpokenWord(word)
            guard let current = shownPage else { return }
            let visible = NSIntersectionRange(word, current)
            guard visible.length > 0 else {
                setSpeechHighlight(nil)
                return
            }
            let local = readerStorage.mutableString.rangeOfComposedCharacterSequences(
                for: NSRange(location: visible.location - storageBase, length: visible.length)
            )
            setSpeechHighlight(local)
            guard follows, shownPageOversized else { return }
            shown = local
        } else {
            let range = readerStorage.mutableString.rangeOfComposedCharacterSequences(for: word)
            setSpeechHighlight(range)
            guard !isDragging, !isDecelerating, !hasTextInteraction else { return }
            shown = range
        }
        let glyphs = layoutManager.glyphRange(forCharacterRange: shown, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let band = speechTextBand
        guard !rect.isEmpty, band.bottom > band.top,
              rect.maxY <= band.top || rect.minY >= band.bottom else { return }

        let topClearance = band.top - contentOffset.y
        let wanted = rect.minY - topClearance
        let y = paged ? min(max(wanted, pageTop), pageLimit)
            : min(max(wanted + contentInset.top, 0), endOffset) - contentInset.top
        guard abs(y - contentOffset.y) > 0.5 else { return }
        setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
        reportPosition(followingSpeech: true)
    }

    private func takeManualNavigation() {
        setSpokenBytes(nil)
        onManualNavigation?()
    }

    private func announcePage() {
        guard paged, shownPage != nil, let resolved = bookPagePosition else { return }
        UIAccessibility.post(notification: .pageScrolled, argument: Self.pageAnnouncement(resolved))
    }

    static func pageAnnouncement(_ position: TextPagePosition) -> String {
        position.isExact
            ? String(localized: "\(position.index + 1) / \(position.count)쪽")
            : String(localized: "약 \(position.index + 1)쪽")
    }

    private func currentCharacter() -> Int {
        guard paged else { return topCharacter() }
        return shownPage?.location ?? 0
    }

    private func showPage(transition: Int) {
        guard let pager, let style, let pageGeometry, pager.hasPage(pageIndex) else { return }
        let range = pager.range(pageIndex)
        guard range.length > 0 else { return }
        if selectedRange.length > 0, shownPage != range {
            selectedRange = NSRange(location: 0, length: 0)
        }
        let outgoing: UIView?
        if transition != 0, let pendingOutgoing = outgoingPage {
            outgoing = pendingOutgoing
        } else if transition != 0, shownPage != nil {
            outgoing = outgoingPicture(turning: transition)
        } else {
            outgoing = nil
        }
        endPageSlide()
        outgoingPage = nil
        if shownPage != range || storageHoldsWindow {
            setSpeechHighlight(nil)
            storageHoldsWindow = false
            storageBase = range.location
            readerStorage.beginEditing()
            readerStorage.setAttributedString(pager.typesetting.attributedString(
                pager.text(pager.layoutRange(pageIndex)), beginsParagraph: pager.beginsParagraph(at: range.location),
                color: style.text
            ))
            applyDisplayStyling(to: readerStorage, style: style)
            readerStorage.endEditing()
            pageLayout.overrideTextColor = nil
        }
        shownPage = range
        updateAnnotationPaint()
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else { return }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: 0, length: range.length), actualCharacterRange: nil)
        drawOnly(glyphs)
        let firstLine = layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let oversized = firstLine.maxY > firstLine.minY + pageGeometry.height
        shownPageOversized = oversized
        pageTop = firstLine.minY
        pageLimit = oversized
            ? max(pageTop, textContainerInset.top + firstLine.maxY + pageBottomCover - bounds.height)
            : pageTop
        if panGestureRecognizer.isEnabled != oversized { panGestureRecognizer.isEnabled = oversized }
        let insets = oversized ? UIEdgeInsets(top: -pageTop, left: 0, bottom: pageBottomCover, right: 0) : .zero
        if contentInset != insets { contentInset = insets }
        contentOffset = CGPoint(x: 0, y: pageTop)
        showCompanionPage()
        guard let outgoing, transition != 0, bounds.width > 0 else { return }
        if let curl = outgoing as? PageCurlView {
            startPageCurl(curl)
        } else {
            startPageSlide(outgoing, forward: (transition > 0) != style.rightToLeft)
        }
    }

    func outgoingPicture(turning direction: Int) -> UIView? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        if pageCurl, let style {
            return PageCurlView(capturing: self, liftsRightEdge: (direction > 0) != style.rightToLeft, paper: style.paper)
        }
        return snapshotView(afterScreenUpdates: false)
    }

    private func startPageCurl(_ curl: PageCurlView) {
        curl.frame = bounds
        addSubview(curl)
        transitionCover = curl
        curl.run { [weak self, weak curl] in
            guard let self, let curl, transitionCover === curl else { return }
            transitionCover = nil
        }
    }

    private func arrangeCompanion(_ columns: TextSpreadLayout.Columns?, column: Int, top: CGFloat) {
        guard let columns else {
            if let companion {
                companion.removeFromSuperview()
                self.companion = nil
            }
            return
        }
        let companion = self.companion ?? makeCompanion()
        let halfGutter = CGFloat(columns.gutter) / 2
        let x = CGFloat(columns.columnX(column))
        let width = CGFloat(columns.columnWidth)
        let frame: CGRect
        let insets: UIEdgeInsets
        if column == 1 {
            frame = CGRect(x: x - halfGutter, y: 0, width: bounds.width - x + halfGutter, height: bounds.height)
            insets = UIEdgeInsets(top: top, left: halfGutter, bottom: 0, right: bounds.width - x - width)
        } else {
            frame = CGRect(x: 0, y: 0, width: x + width + halfGutter, height: bounds.height)
            insets = UIEdgeInsets(top: top, left: x, bottom: 0, right: halfGutter)
        }
        companionFrame = frame
        companion.frame = frame.offsetBy(dx: bounds.minX, dy: bounds.minY)
        if companion.textContainerInset != insets { companion.textContainerInset = insets }
    }

    private func makeCompanion() -> TextViewport {
        let view = TextViewport(displayID: displayID)
        view.leader = self
        view.displayEffects = displayEffects
        view.paged = true
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = false
        view.scrollsToTop = false
        view.readerTap.isEnabled = false
        view.pageSwipes.forEach { $0.isEnabled = false }
        view.accessibilityElementsHidden = true
        view.drawOnly(NSRange(location: 0, length: 0))
        view.onInteraction = { [weak self] _ in self?.reportTextInteraction() }
        view.onManualNavigation = { [weak self] in self?.onManualNavigation?() }
        view.onToggleChrome = { [weak self] in self?.onToggleChrome?() ?? false }
        view.onTurn = { [weak self] in self?.onTurn?($0) ?? false }
        view.onHighlight = { [weak self] in self?.onHighlight?($0, $1) }
        view.onNote = { [weak self] in self?.onNote?($0) }
        view.onLookup = { [weak self] in self?.onLookup?($0) }
        view.onSearchSelection = { [weak self] in self?.onSearchSelection?($0) }
        view.setAnnotations(annotations)
        shareObstructions(with: view)
        addSubview(view)
        companion = view
        return view
    }

    private func shareObstructions(with page: TextViewport) {
        page.speechCover = speechCover
        page.shownBottomCover = shownBottomCover
        page.shownTopCover = shownTopCover
        page.chromeVisible = chromeVisible
        page.retainedChrome = retainedChrome
    }

    private func showCompanionPage() {
        guard let companion, let pager, let style, let document, let pageGeometry else { return }
        let next = pageIndex + 1
        companion.showSpreadPage(
            pager.hasPage(next) ? next : nil, of: pager, document: document, style: style, geometry: pageGeometry
        )
    }

    private func showSpreadPage(
        _ index: Int?, of pager: TextWindowPager, document: TextViewerDocument, style: TextViewportStyle,
        geometry: PageGeometry
    ) {
        if self.style != style {
            self.style = style
            tintColor = style.tint
        }
        self.document = document
        pageGeometry = geometry
        if textContainer.size.width != geometry.width {
            textContainer.size = CGSize(width: geometry.width, height: CGFloat.greatestFiniteMagnitude)
        }
        if self.pager !== pager {
            self.pager = pager
            shownPage = nil
        }
        guard let index else {
            if selectedRange.length > 0 { selectedRange = NSRange(location: 0, length: 0) }
            setSpeechHighlight(nil)
            shownPage = nil
            shownPageOversized = false
            drawOnly(NSRange(location: 0, length: 0))
            updateAnnotationPaint()
            return
        }
        pageIndex = index
        showPage(transition: 0)
    }

    private func highlightSpokenWord(_ word: NSRange?) {
        guard let word, let shownPage else {
            setSpeechHighlight(nil)
            return
        }
        let visible = NSIntersectionRange(word, shownPage)
        guard visible.length > 0 else {
            setSpeechHighlight(nil)
            return
        }
        setSpeechHighlight(readerStorage.mutableString.rangeOfComposedCharacterSequences(
            for: NSRange(location: visible.location - storageBase, length: visible.length)
        ))
    }

    private var shownPageText: String? {
        guard paged, let shownPage, shownPage.length <= textStorage.length else { return nil }
        return readerStorage.mutableString.substring(with: NSRange(location: 0, length: shownPage.length))
    }

    private func startPageSlide(_ outgoing: UIView, forward: Bool) {
        let width = bounds.width
        let direction: CGFloat = forward ? 1 : -1
        outgoing.frame = bounds.offsetBy(dx: -direction * width, dy: 0)
        outgoing.isUserInteractionEnabled = false
        addSubview(outgoing)
        transitionCover = outgoing
        let slide = CABasicAnimation(keyPath: "sublayerTransform.translation.x")
        slide.fromValue = direction * width
        slide.toValue = 0
        slide.duration = Self.pageSlideDuration
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.3, 1)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak outgoing] in
            MainActor.assumeIsolated {
                guard let self, let outgoing, self.transitionCover === outgoing else { return }
                self.endPageSlide()
            }
        }
        layer.add(slide, forKey: Self.pageSlideKey)
        CATransaction.commit()
    }

    private func endPageSlide() {
        layer.removeAnimation(forKey: Self.pageSlideKey)
        transitionCover?.removeFromSuperview()
        transitionCover = nil
    }

    private func drawOnly(_ glyphs: NSRange?) {
        let previous = pageLayout.drawnGlyphs
        guard previous != glyphs else { return }
        pageLayout.drawnGlyphs = glyphs
        let total = layoutManager.numberOfGlyphs
        guard total > 0 else { return }
        guard let previous, let glyphs else {
            layoutManager.invalidateDisplay(forGlyphRange: NSRange(location: 0, length: total))
            return
        }
        let fullRange = NSRange(location: 0, length: total)
        let prevClamped = NSIntersectionRange(previous, fullRange)
        if prevClamped.length > 0 {
            layoutManager.invalidateDisplay(forGlyphRange: prevClamped)
        }
        let nextClamped = NSIntersectionRange(glyphs, fullRange)
        if nextClamped.length > 0 {
            layoutManager.invalidateDisplay(forGlyphRange: nextClamped)
        }
    }

    private func pinPage() {
        if let companion {
            let frame = companionFrame.offsetBy(dx: bounds.minX, dy: bounds.minY)
            if companion.frame != frame { companion.frame = frame }
        }
        guard paged, shownPage != nil else { return }
        let y = min(max(contentOffset.y, pageTop), pageLimit)
        if abs(contentOffset.y - y) > 0.5 || contentOffset.x != 0 { contentOffset = CGPoint(x: 0, y: y) }
    }

    private var showsWholePage: Bool {
        guard shownPageOversized else { return true }
        return contentOffset.y >= pageLimit - 1
    }

    private func turnPage(_ direction: Int, animated: Bool) -> TextPageStepResult {
        guard pendingPosition == nil, pageGeometry != nil, let pager else { return .blocked }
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
        readingCharacter = pager.range(target).location
        showPage(transition: animated ? direction : 0)
        reportPosition(settled: true)
        return .moved
    }

    private var readableHeight: CGFloat { max(0, bounds.height - contentInset.top - contentInset.bottom) }
    private var endOffset: CGFloat { max(0, contentSize.height - readableHeight) }
    private var clampedOffset: CGFloat { min(max(0, contentOffset.y + contentInset.top), endOffset) }
    private var scrollGeometry: ScrollGeometry {
        ScrollGeometry(viewportSize: bounds.size, contentSize: contentSize, insets: adjustedContentInset)
    }

    private func setReadingOffset(_ offset: CGFloat, animated: Bool) {
        let y = min(max(0, offset), endOffset) - contentInset.top
        setContentOffset(CGPoint(x: 0, y: y), animated: animated)
    }

    var autoScrollTarget: SmoothAutoScrollTarget {
        SmoothAutoScrollTarget(interactionView: { [weak self] in self }, snapshot: { [weak self] in
            guard let self, window != nil, !paged, pendingPosition == nil, readableHeight > 0 else { return nil }
            return .init(offset: clampedOffset, minimum: 0, maximum: endOffset,
                         isInteracting: isTracking || isDragging || isDecelerating || isStepping || hasTextInteraction)
        }, setOffset: { [weak self] offset in
            guard let self else { return }
            setReadingOffset(offset, animated: false)
            reportPosition(autoScrolling: true)
        })
    }

    func autoScrollBoundary() -> (top: UInt64, end: UInt64)? {
        guard pendingPosition == nil, !paged, endOffset - clampedOffset < 1, let document,
              let top = document.byteOffset(at: topCharacter()), top < document.nextWindowByteOffset else { return nil }
        return (top, document.nextWindowByteOffset)
    }

    func step(_ direction: Int, animated: Bool, revealingChrome: Bool) -> TextPageStepResult {
        if paged { return turnPage(direction, animated: animated) }
        guard pendingPosition == nil, !isStepping, !isDragging, !isDecelerating,
              readableHeight > 0 else { return .blocked }
        let start = clampedOffset
        if direction < 0 ? start <= 1 : start >= endOffset - 1 { return .boundary }
        let transientCover = !revealingChrome ? 0
            : direction > 0 ? max(0, shownBottomCover - contentInset.bottom) : shownTopCover
        let span = readableHeight - transientCover
        guard span > 0 else { return .blocked }
        let target = min(max(0, start + CGFloat(direction) * span * 0.92), endOffset)
        reportPosition()
        isStepping = true
        setReadingOffset(target, animated: animated)
        if !animated || abs(clampedOffset - target) < 0.5 { settleScroll() }
        return .moved
    }

    private func line(at y: CGFloat) -> (rect: CGRect, glyphs: NSRange)? {
        let count = layoutManager.numberOfGlyphs
        guard count > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(
            for: CGPoint(x: 0, y: max(0, y)), in: textContainer
        )
        var range = NSRange()
        let rect = layoutManager.lineFragmentRect(forGlyphAt: min(glyph, count - 1), effectiveRange: &range)
        return (rect, range)
    }

    private func resolvedTopLine(at y: CGFloat) -> (rect: CGRect, character: Int)? {
        guard let line = line(at: y) else { return nil }
        return (line.rect, layoutManager.characterRange(forGlyphRange: line.glyphs, actualGlyphRange: nil).location)
    }

    private func topCharacter(reusing layout: AutoScrollLineLayout? = nil) -> Int {
        let y = clampedOffset + 0.01
        guard let layout else { return resolvedTopLine(at: y)?.character ?? 0 }
        return autoScrollLine.character(at: y, layout: layout) { resolvedTopLine(at: y) }
    }

    private func reportPosition(settled: Bool = false, followingSpeech: Bool = false, autoScrolling: Bool = false) {
        if let leader {
            leader.reportPosition(settled: settled, followingSpeech: followingSpeech)
            return
        }
        guard pendingPosition == nil, let document, !settled || !isUpdatingScrollGeometry else { return }
        let moved: Bool
        let atEnd: Bool
        if paged {
            guard let pager, let shownPage else { return }
            moved = settled
            if moved || followingSpeech || readingCharacter == nil { readingCharacter = shownPage.location }
            atEnd = pager.isComplete
                && SpreadPaging.screen(from: pageIndex, pagesPerScreen: pagesPerScreen, shows: pager.count - 1)
                && showsWholePage && companion?.showsWholePage != false
            let lower = min(document.firstByteOffset, document.nextWindowByteOffset)
            let upper = max(document.firstByteOffset, document.nextWindowByteOffset)
            publishPage(
                TextWindowPagination(
                    layout: pager.typesetting, byteRange: lower..<upper, pageIndex: pageIndex,
                    pageCount: pager.count, pageStartByte: document.byteOffset(at: shownPage.location),
                    isComplete: pager.isComplete, isExact: pager.isExact,
                    anchorByte: readingCharacter.flatMap { document.byteOffset(at: $0) }, pagesPerScreen: pagesPerScreen
                )
            )
        } else {
            let y = clampedOffset
            let geometry = scrollGeometry
            moved = settled && scrollReference.map {
                $0.geometry == geometry && abs(y - $0.offset) > 0.5
            } == true
            scrollReference = (y, geometry)
            if autoScrolling {
                readingCharacter = topCharacter(reusing: AutoScrollLineLayout(
                    geometry: geometry, containerWidth: textContainer.size.width,
                    textInsets: textContainerInset, textRevision: textRevision
                ))
            } else if moved || followingSpeech || readingCharacter == nil {
                readingCharacter = topCharacter()
            }
            atEnd = endOffset - y < 1
        }
        let saved = paged ? shownPage?.location : readingCharacter
        guard let saved, let offset = document.byteOffset(at: saved) else { return }
        if let pendingReport {
            self.pendingReport = (offset, pendingReport.userMoved || moved, atEnd)
            return
        }
        guard moved || lastReport.map({ $0.offset != offset || $0.atEnd != atEnd }) ?? true else { return }
        pendingReport = (offset, moved, atEnd)
        // Layout may be running inside updateUIView; publish after that update.
        Task { @MainActor [weak self] in
            guard let self, let report = pendingReport else { return }
            pendingReport = nil
            lastReport = (report.offset, report.atEnd)
            onPosition?(report.offset, report.userMoved, report.atEnd)
        }
    }

    private func publishPage(_ pagination: TextWindowPagination) {
        guard pagination != reportedPagination else { return }
        reportedPagination = pagination
        Task { @MainActor [weak self] in
            guard let self, reportedPagination == pagination else { return }
            if let resolved = onPage?(pagination) {
                bookPagePosition = resolved
            }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if paged { pinPage() }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        takeManualNavigation()
        isStepping = false
        reportPosition()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settleScroll() }
        if !paged { continuePastEdge() }
    }

    private func continuePastEdge() {
        guard pendingPosition == nil, !hasTextInteraction, let document, textStorage.length > 0 else { return }
        let y = contentOffset.y + contentInset.top
        let direction = y < -Self.edgePull ? -1 : (y > endOffset + Self.edgePull ? 1 : 0)
        guard direction != 0, let top = document.byteOffset(at: topCharacter()) else { return }
        var end = document.nextWindowByteOffset
        if let bottom = line(at: clampedOffset + readableHeight - 0.01) {
            let next = NSMaxRange(layoutManager.characterRange(forGlyphRange: bottom.glyphs, actualGlyphRange: nil))
            if next < textStorage.length, let offset = document.byteOffset(at: next) { end = offset }
        }
        onEdge?(direction, top, end)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        settleScroll()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        let start = clampedOffset
        guard !paged, pendingPosition == nil, !hasTextInteraction, start > 0.5 else { return false }
        takeManualNavigation()
        isStepping = false
        reportPosition()
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        settleScroll()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        settleScroll()
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if paged {
            let step: Int
            switch direction {
            case .up, .left, .next: step = 1
            case .down, .right, .previous: step = -1
            @unknown default: return false
            }
            let pages = [self] + (companion.map { [$0] } ?? [])
            for page in step > 0 ? pages : pages.reversed() where page.scrollOversizedPage(step) { return true }
            let before = pageIndex
            guard onTurn?(step) == true else { return false }
            if pageIndex != before {
                Task { @MainActor [weak self] in self?.announcePage() }
            }
            return true
        }
        reportPosition()
        let handled = super.accessibilityScroll(direction)
        if handled {
            takeManualNavigation()
            reportPosition(settled: true)
        }
        return handled
    }

    private func scrollOversizedPage(_ step: Int) -> Bool {
        guard shownPageOversized,
              (step > 0 && contentOffset.y < pageLimit - 1) || (step < 0 && contentOffset.y > pageTop + 1) else {
            return false
        }
        let targetY = step > 0 ? pageLimit : pageTop
        let span = max(1, bounds.height - textContainerInset.top - pageBottomCover) * 0.85
        let nextY = step > 0 ? min(pageLimit, contentOffset.y + span) : max(pageTop, contentOffset.y - span)
        let y = abs(nextY - contentOffset.y) > 0.5 ? nextY : targetY
        guard abs(y - contentOffset.y) > 0.5 else { return false }
        takeManualNavigation()
        contentOffset = CGPoint(x: 0, y: y)
        reportPosition(settled: true)
        return true
    }

    private func settleScroll() {
        isStepping = false
        reportPosition(settled: true)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        if paged, let shownPage, shownPage.length <= textStorage.length {
            let selected = selectedRange
            let lower = min(selected.location, shownPage.length)
            let upper = min(max(NSMaxRange(selected), lower), shownPage.length)
            let clamped = NSRange(location: lower, length: upper - lower)
            if clamped != selected { selectedRange = clamped }
        }
        if selectedRange.length > 0, let other = leader ?? companion, other.selectedRange.length > 0 {
            other.selectedRange = NSRange(location: 0, length: 0)
        }
        reportTextInteraction()
    }

    func setAnnotations(_ values: [BookAnnotation]) {
        companion?.setAnnotations(values)
        guard annotations != values else { return }
        annotations = values
        updateAnnotationPaint()
    }

    private func updateAnnotationPaint() {
        let length = paged ? min(shownPage?.length ?? 0, textStorage.length) : textStorage.length
        let shown = NSRange(location: storageBase, length: length)
        let previous = pageLayout.annotationHighlights
        pageLayout.annotationHighlights = annotations.compactMap { annotation in
            guard case let .textByteRange(start, end) = annotation.anchor, start < end,
                  let characters = document?.characterRange(for: start..<end) else { return nil }
            let visible = NSIntersectionRange(characters, shown)
            guard visible.length > 0 else { return nil }
            return (NSRange(location: visible.location - storageBase, length: visible.length),
                    annotation.color.annotationColor.withAlphaComponent(0.32))
        }
        let storageRange = NSRange(location: 0, length: textStorage.length)
        for highlight in previous + pageLayout.annotationHighlights {
            let range = NSIntersectionRange(highlight.characters, storageRange)
            if range.length > 0 { layoutManager.invalidateDisplay(forCharacterRange: range) }
        }
    }

    func textView(
        _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        let visibleLength = paged ? min(shownPage?.length ?? 0, textStorage.length) : textStorage.length
        guard range.location != NSNotFound, range.location < visibleLength, range.length > 0 else { return nil }
        let local = NSRange(location: range.location, length: min(range.length, visibleLength - range.location))
        let text = textStorage.mutableString.substring(with: local)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let lookup = UIAction(title: String(localized: "사전 찾기"), image: UIImage(systemName: "book")) { [weak self] _ in
            self?.selectedRange = NSRange(location: local.location, length: 0)
            self?.onLookup?(text)
        }
        var actions: [UIMenuElement] = [lookup]
        if onSearchSelection != nil, let query = ReaderSelectionSearch.query(from: text) {
            actions.append(UIAction(
                title: String(localized: "이 책에서 찾기"), image: UIImage(systemName: "magnifyingglass")
            ) { [weak self] _ in
                self?.selectedRange = NSRange(location: local.location, length: 0)
                self?.onSearchSelection?(query)
            })
        }
        let windowRange = NSRange(location: storageBase + local.location, length: local.length)
        if let bytes = document?.annotationBytes(for: windowRange) {
            let selection = ReaderAnnotationSelection(
                anchor: .textByteRange(start: bytes.lowerBound, end: bytes.upperBound), text: text
            )
            let colors = HighlightColor.allCases.map { color in
                UIAction(title: color.annotationLabel) { [weak self] _ in
                    self?.selectedRange = NSRange(location: local.location, length: 0)
                    self?.onHighlight?(selection, color)
                }
            }
            actions.insert(UIMenu(title: String(localized: "형광펜"), image: UIImage(systemName: "highlighter"), children: colors), at: 0)
            actions.insert(UIAction(title: String(localized: "메모 추가"), image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
                self?.selectedRange = NSRange(location: local.location, length: 0)
                self?.onNote?(selection)
            }, at: 1)
        }
        return UIMenu(children: actions + suggestedActions)
    }

    override func copy(_ sender: Any?) {
        let range = NSIntersectionRange(selectedRange, NSRange(location: 0, length: textStorage.length))
        guard displayEffects.isSecretVault, range.length > 0 else {
            super.copy(sender)
            return
        }
        ReaderClipboard.copy(textStorage.mutableString.substring(with: range), isSensitive: true)
    }

    override var accessibilityValue: String? {
        get {
            guard let page = shownPageText else { return super.accessibilityValue }
            guard let next = companion?.shownPageText else { return page }
            return page + "\n" + next
        }
        set { super.accessibilityValue = newValue }
    }

    func textView(_ textView: UITextView, willPresentEditMenuWith animator: any UIEditMenuInteractionAnimating) {
        editMenuRevision += 1
        editMenuPresented = true
        reportTextInteraction()
    }

    func textView(_ textView: UITextView, willDismissEditMenuWith animator: any UIEditMenuInteractionAnimating) {
        let revision = editMenuRevision
        animator.addCompletion { [weak self] in
            guard let self, editMenuRevision == revision else { return }
            editMenuPresented = false
            reportTextInteraction()
        }
    }

    private func reportTextInteraction() {
        let active = hasTextInteraction
        guard active != lastInteraction else { return }
        lastInteraction = active
        Task { @MainActor [weak self] in
            guard let self, lastInteraction == active else { return }
            onInteraction?(active)
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard !(leader ?? self).hasTextInteraction, !isDragging, !isDecelerating else { return }
        isStepping = false
        let point = gesture.location(in: self)
        onTap?(CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY))
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        guard paged, !(leader ?? self).hasTextInteraction else { return }
        onSwipe?(gesture.direction == .left)
    }
}

// TextKit 1 permits an off-main layout only while one thread owns the entire stack.
final class TextPreparedScroll: @unchecked Sendable {
    let typesetting: TextPageTypesetting
    let color: UIColor
    private var parts: (storage: NSTextStorage, manager: PageLayoutManager, container: NSTextContainer)?

    init(_ document: TextViewerDocument, typesetting: TextPageTypesetting, color: UIColor) throws {
        self.typesetting = typesetting
        self.color = color
        let storage = NSTextStorage(attributedString: typesetting.attributedString(
            document.text, beginsParagraph: document.leadingContinuation == nil, color: color
        ))
        let manager = PageLayoutManager()
        let container = NSTextContainer(
            size: CGSize(width: typesetting.pageSize.width, height: CGFloat.greatestFiniteMagnitude)
        )
        // Width tracking can invalidate the prepared layout before the view applies its insets.
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        try Task.checkCancellation()
        manager.ensureLayout(for: container)
        parts = (storage, manager, container)
    }

    @MainActor
    fileprivate func take() -> (storage: NSTextStorage, manager: PageLayoutManager, container: NSTextContainer)? {
        defer { parts = nil }
        return parts
    }
}

private final class PageLayoutManager: NSLayoutManager {
    var drawnGlyphs: NSRange?
    var annotationHighlights: [(characters: NSRange, color: UIColor)] = []
    var speechHighlight: (characters: NSRange, color: UIColor)?
    var overrideTextColor: UIColor?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        guard let shown = shown(glyphsToShow) else { return }
        super.drawBackground(forGlyphRange: shown, at: origin)
        for highlight in annotationHighlights { drawHighlight(highlight, within: shown, at: origin) }
        if let speechHighlight { drawHighlight(speechHighlight, within: shown, at: origin) }
    }

    private func drawHighlight(_ highlight: (characters: NSRange, color: UIColor), within glyphs: NSRange, at origin: CGPoint) {
        guard let container = textContainers.first,
              let context = UIGraphicsGetCurrentContext(),
              NSMaxRange(highlight.characters) <= (textStorage?.length ?? 0) else { return }
        let highlightGlyphs = glyphRange(forCharacterRange: highlight.characters, actualCharacterRange: nil)
        let visible = NSIntersectionRange(highlightGlyphs, glyphs)
        guard visible.length > 0 else { return }
        context.saveGState()
        context.setFillColor(highlight.color.cgColor)
        enumerateLineFragments(forGlyphRange: visible) { _, used, _, lineGlyphs, _ in
            let part = NSIntersectionRange(lineGlyphs, visible)
            guard part.length > 0 else { return }
            let span = self.boundingRect(forGlyphRange: part, in: container)
            let rect = CGRect(x: span.minX, y: used.minY, width: span.width, height: used.height)
            context.fill(rect.offsetBy(dx: origin.x, dy: origin.y))
        }
        context.restoreGState()
    }

    override func showCGGlyphs(
        _ glyphs: UnsafePointer<CGGlyph>, positions: UnsafePointer<CGPoint>, count glyphCount: Int, font: UIFont,
        textMatrix: CGAffineTransform, attributes: [NSAttributedString.Key: Any] = [:], in context: CGContext
    ) {
        guard let overrideTextColor else {
            super.showCGGlyphs(
                glyphs, positions: positions, count: glyphCount, font: font, textMatrix: textMatrix,
                attributes: attributes, in: context
            )
            return
        }
        var recolored = attributes
        recolored[.foregroundColor] = overrideTextColor
        context.setFillColor(overrideTextColor.cgColor)
        super.showCGGlyphs(
            glyphs, positions: positions, count: glyphCount, font: font, textMatrix: textMatrix,
            attributes: recolored, in: context
        )
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        if let shown = shown(glyphsToShow) { super.drawGlyphs(forGlyphRange: shown, at: origin) }
    }

    private func shown(_ glyphs: NSRange) -> NSRange? {
        guard let drawnGlyphs else { return glyphs }
        let shown = NSIntersectionRange(glyphs, drawnGlyphs)
        return shown.length > 0 ? shown : nil
    }
}

@MainActor
private final class TextViewportTapDelegate: NSObject, UIGestureRecognizerDelegate {
    var shouldReceive: ((UIGestureRecognizer) -> Bool)?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        shouldReceive?(gestureRecognizer) ?? true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { !(other is UITapGestureRecognizer) || other.delegate === self }
}
