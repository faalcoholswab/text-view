import CoreGraphics
import Foundation
import Observation
import PDFKit
import ReaderCore

struct PDFOutlineRow: Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let level: Int
    let pageIndex: Int?
}

struct PDFPageRequest: Equatable {
    let index: Int
    let token: Int
    let searchRange: NSRange?
    let showsSearchHighlight: Bool
    let turnOrigin: Int?
}

struct PDFPageSpread: Equatable {
    let displaysAsBook: Bool

    func anchor(for page: Int) -> Int {
        let firstPair = displaysAsBook ? 1 : 0
        return page < firstPair ? page : page - (page - firstPair) % 2
    }

    func companion(for page: Int, pageCount: Int) -> Int? {
        let first = anchor(for: page)
        guard !displaysAsBook || first != 0 else { return nil }
        let other = page == first ? first + 1 : first
        return other < pageCount ? other : nil
    }

    func slot(for page: Int) -> Int {
        (page + (displaysAsBook ? 1 : 0)) / 2
    }

    func firstPage(forSlot slot: Int) -> Int {
        max(0, slot * 2 - (displaysAsBook ? 1 : 0))
    }

    func position(at page: Int, pageCount: Int) -> ReaderPageReadout {
        let first = anchor(for: page)
        return ReaderPageReadout(
            index: first, count: pageCount, isExact: true, pagesPerScreen: displaysAsBook && first == 0 ? 1 : 2
        )
    }

    func turnTarget(from page: Int, step: Int) -> Int {
        let first = anchor(for: page)
        return step < 0 ? anchor(for: first - 1) : first + (displaysAsBook && first == 0 ? 1 : 2)
    }
}

@MainActor
@Observable
final class PDFViewerViewModel {
    let session: PageReaderSession
    private(set) var document: PDFDocument?
    private(set) var pageCount = 0
    private(set) var currentPage = 0
    private(set) var pageSwipeRevision = 0
    private(set) var pageRequest: PDFPageRequest?
    private(set) var zoomScale: Double?
    private(set) var turnSpread: PDFPageSpread?
    private(set) var fitResetRevision = 0
    private(set) var outline: [PDFOutlineRow] = []
    private(set) var isLoading = true
    private(set) var loadError: String?
    private(set) var marginCrop: PDFMarginCropScanner.PreparedCrop?
    let search = ReaderSearchController<PDFSearchLocation>()
    var inlineSearch = ReaderInlineSearchState()
    let thumbnails = PDFThumbnailLoader()
    let autoScroll = SmoothAutoScrollController()

    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var marginCropSource: PDFMarginCropScanner.Source?
    @ObservationIgnored private var marginCropRetryNeeded = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var requestToken = 0
    @ObservationIgnored private var displayConfirmed = false

    private nonisolated static let maxOutlineRows = 5_000
    private nonisolated static let maxOutlineDepth = 12

    // The PDFKit document is handed off once; only the main actor uses it afterward.
    private final class OpenedPDF: @unchecked Sendable {
        let document: PDFDocument
        let fileSize: UInt64
        let outline: [PDFOutlineRow]
        let marginCropSource: PDFMarginCropScanner.Source

        init(document: PDFDocument, fileSize: UInt64, outline: [PDFOutlineRow], marginCropSource: PDFMarginCropScanner.Source) {
            self.document = document
            self.fileSize = fileSize
            self.outline = outline
            self.marginCropSource = marginCropSource
        }
    }

    init(selection: ReadingSelection, library: LibrarySession) {
        session = PageReaderSession(selection: selection, library: library)
    }

    var selection: ReadingSelection { session.selection }
    var canNavigate: Bool { active && document != nil && pageCount > 0 }

    func resetFit() {
        if canNavigate { fitResetRevision &+= 1 }
    }

    func didZoom(to scale: CGFloat) {
        let rounded = (Double(scale) * 100).rounded() / 100
        if scale > 0, rounded.isFinite, rounded != zoomScale { zoomScale = rounded }
    }

    func start() {
        guard !active else { return }
        active = true
        open()
    }

    func retry() {
        if active, document == nil { open() }
    }

    func prepareMarginCrop(_ mode: ViewerSettings.PDF.MarginCropMode) async {
        guard mode != .off, marginCrop?.mode != mode || marginCropRetryNeeded,
              let document, let marginCropSource else { return }
        if marginCrop?.mode == mode { marginCrop = nil }
        let crop = try? await PDFMarginCropScanner.prepare(
            marginCropSource, mode: mode, pageCount: pageCount
        )
        guard !Task.isCancelled, document === self.document else { return }
        marginCropRetryNeeded = crop == nil
        marginCrop = crop ?? .init(mode: mode, document: nil)
    }

    private(set) var jumpReturn = ReaderJumpReturn<Int>()

    var jumpReturnDirection: ReaderJumpDirection? {
        canNavigate && jumpReturn.isAvailable ? jumpReturn.direction : nil
    }

    func returnFromJump() {
        guard canNavigate, let target = jumpReturn.take(current: currentPage) else { return }
        go(to: target)
    }

    func selectJumpHistory(_ index: Int) {
        guard canNavigate, let target = jumpReturn.takeHistory(at: index, current: currentPage) else { return }
        go(to: target)
    }

    func clearJumpHistory() { jumpReturn.clearHistory() }

    private func noteJump(to page: Int, minimumDistance: Int = 0) {
        guard canNavigate, abs(page - currentPage) > minimumDistance else { return }
        jumpReturn.willJump(from: currentPage, at: ProcessInfo.processInfo.systemUptime)
    }

    func scrub(to page: Int) {
        noteJump(to: page)
        go(to: page)
    }

    var visiblePages: ReaderPageReadout {
        turnSpread?.position(at: currentPage, pageCount: pageCount)
            ?? ReaderPageReadout(index: currentPage, count: pageCount, isExact: true)
    }

    func slot(for page: Int) -> Int {
        turnSpread?.slot(for: page) ?? page
    }

    func firstPage(forSlot slot: Int) -> Int {
        turnSpread?.firstPage(forSlot: slot) ?? slot
    }

    func pageSpan(forSlot slot: Int) -> PageReaderSpan {
        let page = firstPage(forSlot: slot)
        let visible = turnSpread?.position(at: page, pageCount: pageCount)
        return PageReaderSpan(first: page, last: visible?.lastIndex ?? page, pageCount: pageCount)
    }

    func updateTurnSpread(_ spread: PDFPageSpread?) {
        if turnSpread != spread { turnSpread = spread }
    }

    func turnTarget(_ step: Int) -> Int? {
        guard canNavigate, step != 0 else { return nil }
        let target = turnSpread?.turnTarget(from: currentPage, step: step) ?? currentPage + step
        return (0..<pageCount).contains(target) ? target : nil
    }

    func turnPage(_ step: Int) -> Bool {
        guard let target = turnTarget(step) else { return false }
        go(to: target, turnOrigin: currentPage)
        return true
    }

    func jump(toPage page: Int) {
        noteJump(to: page)
        go(to: page)
    }

    func jump(to hit: PDFSearchLocation) {
        noteJump(to: hit.pageIndex)
        go(to: hit)
    }

    func jump(to annotation: BookAnnotation) {
        if case let .pdfPage(index, _) = annotation.anchor { noteJump(to: index) }
        go(to: annotation)
    }

    func go(to page: Int, turnOrigin: Int? = nil) {
        guard canNavigate else { return }
        autoScroll.stop()
        let clamped = min(max(page, 0), pageCount - 1)
        if clamped != currentPage { currentPage = clamped }
        request(clamped, turnOrigin: turnOrigin)
    }

    func go(to hit: PDFSearchLocation) {
        guard canNavigate, (0..<pageCount).contains(hit.pageIndex) else { return }
        autoScroll.stop()
        currentPage = hit.pageIndex
        request(hit.pageIndex, searchRange: hit.range)
    }

    func go(to annotation: BookAnnotation) {
        guard canNavigate, case let .pdfPage(index, _) = annotation.anchor,
              (0..<pageCount).contains(index), let page = document?.page(at: index) else { return }
        autoScroll.stop()
        currentPage = index
        let range = PDFReaderAnchor.range(for: annotation.anchor, quote: annotation.selectedText, on: page)
        request(index, searchRange: range, showsSearchHighlight: false)
        if range == nil {
            session.notice = String(localized: "저장한 구절을 정확히 찾지 못해 해당 쪽을 보여 드려요.")
        }
    }

    func didLand(_ request: PDFPageRequest) {
        guard canNavigate, request == pageRequest else { return }
        if currentPage != request.index { currentPage = request.index }
        if let origin = request.turnOrigin, request.index != origin {
            jumpReturn.didTurnPage()
        }
        session.pageDidChange(request.index, pageCount: pageCount)
        guard !displayConfirmed else { return }
        displayConfirmed = true
        session.didConfirmDisplay(page: request.index, pageCount: pageCount)
    }

    func didGiveUp(_ request: PDFPageRequest, showing page: Int?) {
        guard canNavigate, request == pageRequest, let page, (0..<pageCount).contains(page) else { return }
        if page != currentPage { currentPage = page }
        if let origin = request.turnOrigin, page != origin {
            jumpReturn.didTurnPage()
        }
        session.pageDidChange(page, pageCount: pageCount)
    }

    func didScroll(to page: Int, after request: PDFPageRequest?) {
        guard canNavigate, request == pageRequest, (0..<pageCount).contains(page), page != currentPage else { return }
        currentPage = page
        jumpReturn.didTurnPage()
        session.pageDidChange(page, pageCount: pageCount)
    }

    func didFinishSwipe() {
        pageSwipeRevision &+= 1
    }

    func didShowFinalPage(after request: PDFPageRequest) {
        guard canNavigate, request == pageRequest else { return }
        session.didShowEnd()
    }

    func addBookmark() {
        guard canNavigate, let page = document?.page(at: currentPage) else { return }
        var preview = String(localized: "\(currentPage + 1)쪽")
        if let label = page.label, !label.isEmpty, label != String(currentPage + 1) { preview += " (\(label))" }
        let words = (page.string ?? "").split(whereSeparator: \.isWhitespace).prefix(24).joined(separator: " ")
        if !words.isEmpty { preview += " · " + String(words.prefix(80)) }
        session.addBookmark(page: currentPage, preview: preview)
    }

    func flushProgress() { session.flushProgress() }

    func close() {
        jumpReturn.clear()
        autoScroll.stop()
        search.reset()
        thumbnails.close()
        guard active else { return }
        active = false
        if let fileURL = document?.documentURL {
            Task { await PDFTextSearch.shared.invalidate(fileURL: fileURL) }
        }
        openTask?.cancel()
        openTask = nil
        session.close()
        pageRequest = nil
        zoomScale = nil
        outline = []
        marginCropSource = nil
        marginCropRetryNeeded = false
        marginCrop = nil
        document = nil
    }

    private func open() {
        openTask?.cancel()
        isLoading = true
        loadError = nil
        openTask = Task {
            do {
                let latest = try await session.latestSelection()
                let opened = try await Self.openDocument(latest)
                try Task.checkCancellation()
                try await session.markOpened(fileSize: opened.fileSize)
                try Task.checkCancellation()
                let document = opened.document
                pageCount = document.pageCount
                outline = opened.outline
                currentPage = session.restoredPage(pageCount: pageCount)
                displayConfirmed = false
                if let url = document.documentURL {
                    thumbnails.open(fileURL: url, fileAccess: latest.fileAccess)
                    marginCropSource = opened.marginCropSource
                }
                self.document = document
                request(currentPage)
                isLoading = false
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                let message = await session.openFailureMessage(for: error)
                guard !Task.isCancelled else { return }
                isLoading = false
                loadError = message
            }
        }
    }

    private func request(
        _ page: Int, searchRange: NSRange? = nil, showsSearchHighlight: Bool = true, turnOrigin: Int? = nil
    ) {
        requestToken += 1
        pageRequest = PDFPageRequest(
            index: page, token: requestToken, searchRange: searchRange,
            showsSearchHighlight: showsSearchHighlight, turnOrigin: turnOrigin
        )
    }

    private nonisolated static func openDocument(_ selection: ReadingSelection) async throws -> OpenedPDF {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            defer { withExtendedLifetime(selection.fileAccess) {} }
            let file = try PageReaderFile.locate(selection)
            let beforeOpen = try? FileIdentity(of: file.url)
            guard let document = PDFDocument(url: file.url) else { throw FileImportError.damagedPDF }
            if document.isLocked { throw FileImportError.passwordProtectedPDF }
            guard document.pageCount > 0 else { throw FileImportError.emptyPDF }
            let outline = try Self.outlineRows(of: document)
            try Task.checkCancellation()
            let source = PDFMarginCropScanner.Source(
                url: file.url, fileAccess: selection.fileAccess,
                geometry: .init(beforeOpen: beforeOpen, afterOpen: try? FileIdentity(of: file.url), pageCount: document.pageCount)
            )
            return OpenedPDF(document: document, fileSize: file.size, outline: outline, marginCropSource: source)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private nonisolated static func outlineRows(of document: PDFDocument) throws -> [PDFOutlineRow] {
        guard let root = document.outlineRoot else { return [] }
        var rows: [PDFOutlineRow] = []
        func visit(_ node: PDFOutline, level: Int) throws {
            for childIndex in 0..<node.numberOfChildren {
                if rows.count.isMultiple(of: 64) { try Task.checkCancellation() }
                guard rows.count < maxOutlineRows, let child = node.child(at: childIndex) else { return }
                let page = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
                let index = page.map { document.index(for: $0) }
                let title = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                rows.append(PDFOutlineRow(
                    id: rows.count, title: title.isEmpty ? String(localized: "제목 없음") : title, level: level,
                    pageIndex: index.flatMap { (0..<document.pageCount).contains($0) ? $0 : nil }
                ))
                if level < maxOutlineDepth { try visit(child, level: level + 1) }
            }
        }
        try visit(root, level: 0)
        return rows
    }
}
