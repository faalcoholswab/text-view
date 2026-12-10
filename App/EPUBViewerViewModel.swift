import ArchiveKit
import Foundation
import Observation
import ReaderCore
import TextEngine
import UIKit

struct EPUBTOCRow: Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let depth: Int
    let chapterIndex: Int?
    let fragment: String?
}

enum EPUBScrollTarget: Equatable, Sendable {
    case progress(Double)
    case fragment(String)
    case text(query: String, occurrence: Int, expectedCount: Int?)
    case annotation(start: Int, end: Int, quote: String, context: EPUBQuoteContext?)
    case image(source: String?, occurrence: Int, dataIndex: Int?)
}

struct EPUBDisplayRequest: Equatable {
    let token: Int
    let chapterIndex: Int
    let mode: EPUBRenderMode
    let target: EPUBScrollTarget
}

enum EPUBChapterStatus: Equatable {
    case loading, shown
    case failed(String)
}

struct EPUBSearchGroup: Identifiable {
    let id: Int
    let title: String
    var results: [EPUBSearchResult]
}

struct EPUBFootnotePresentation: Identifiable {
    let id = UUID()
    let preview: EPUBFootnotePreview
    let url: URL
    let sourceChapter: Int
}

struct EPUBVectorImage {
    let url: URL
    let server: EPUBContentServer
}

struct EPUBPageState: Equatable {
    var index = 0
    var count = 0
    var perScreen = 1

    func shows(_ page: Int) -> Bool { page >= index && page < index + max(1, perScreen) }

    var showsLastPage: Bool { count > 0 && shows(count - 1) }
}

struct EPUBPositionSample: Sendable {
    let token: Int
    let progress: Double
    let text: String
}

struct EPUBZoomItem: Identifiable {
    enum Phase {
        case loading
        case ready(UIImage)
        case vector(EPUBVectorImage)
        case failed(String)
    }

    let id = UUID()
    var phase: Phase
    var entries: [EPUBImageEntry] = []
    var initialIndex = 0
    var currentIndex = 0
    var phases: [Int: Phase] = [:]

    var isGallery: Bool { entries.count > 1 }
    var currentEntry: EPUBImageEntry? {
        entries.indices.contains(currentIndex) ? entries[currentIndex] : nil
    }

    func phase(at index: Int) -> Phase {
        phases[index] ?? .loading
    }
}

struct EPUBPageLayoutKey: Equatable, Sendable {
    let width: Int
    let height: Int
    let css: String
    let customFontFamily: String?
    let paged: Bool
    let verticalWriting: Bool
    let horizontalMargin: Double
    let verticalMargin: Double
    let renderMode: EPUBRenderMode
    let spread: Bool
}

struct EPUBOpenedBook: Sendable {
    let server: EPUBContentServer
    let linear: [Bool]
    let toc: [EPUBTOCRow]
    let fileSize: UInt64
    let chapterSizes: [UInt64]
    let chapterByteOffsets: [UInt64]
    let totalChapterBytes: UInt64
    let sectionStarts: [Int]
    let chapterStarts: [Double]
    let prePaginated: Set<Int>

    var chapterCount: Int { server.chapterCount }

    init(
        server: EPUBContentServer, linear: [Bool], toc: [EPUBTOCRow], fileSize: UInt64,
        chapterSizes: [UInt64] = [], prePaginated: Set<Int> = []
    ) {
        self.server = server
        self.linear = linear
        self.prePaginated = prePaginated
        self.toc = toc
        self.fileSize = fileSize
        let count = server.chapterCount
        chapterStarts = (0..<count).map { Double($0) / Double(count) }
        let resolvedSizes: [UInt64]
        if chapterSizes.count == count {
            resolvedSizes = chapterSizes.map { max(1, $0) }
        } else {
            let fallback = max(1, count > 0 ? fileSize / UInt64(count) : fileSize)
            resolvedSizes = Array(repeating: fallback, count: count)
        }
        self.chapterSizes = resolvedSizes
        var offsets: [UInt64] = [0]
        offsets.reserveCapacity(resolvedSizes.count + 1)
        var running: UInt64 = 0
        for size in resolvedSizes {
            running += size
            offsets.append(running)
        }
        self.chapterByteOffsets = offsets
        self.totalChapterBytes = running
        let anyLinear = linear.contains(true)
        var starts = Set(toc.compactMap(\.chapterIndex))
        for (chapter, isLinear) in linear.enumerated() where isLinear || !anyLinear { starts.insert(chapter) }
        sectionStarts = starts.sorted()
    }
}

struct EPUBQuickJump: Equatable {
    let location: EPUBLocation
    let bookmark: Bookmark?
}

extension EPUBLocation {
    init(bookFraction: Double, chapterCount: Int) {
        guard chapterCount > 0, bookFraction.isFinite else {
            self.init(chapterIndex: 0, chapterProgress: 0)
            return
        }
        var scaled = min(max(bookFraction, 0), 1) * Double(chapterCount)
        let boundary = scaled.rounded()
        if abs(scaled - boundary) <= 1e-9 * Double(chapterCount) { scaled = boundary }
        let chapter = min(Int(scaled.rounded(.down)), chapterCount - 1)
        self.init(chapterIndex: chapter, chapterProgress: scaled - Double(chapter))
    }
}

private struct EPUBPrefetchPlan: Equatable {
    let mode: EPUBRenderMode
    let chapters: [Int]
}

private struct EPUBDecodedImage: @unchecked Sendable {
    let image: UIImage
}

private enum EPUBZoomOutcome: Sendable {
    case image(EPUBDecodedImage)
    case vector(URL)
    case undecodable
}

@MainActor
@Observable
final class EPUBViewerViewModel {
    let session: PageReaderSession
    private(set) var book: EPUBOpenedBook?
    private(set) var isLoading = true
    private(set) var loadError: String?
    private(set) var display: EPUBDisplayRequest?
    private(set) var chapterStatus: EPUBChapterStatus = .loading
    private(set) var location = EPUBLocation(chapterIndex: 0, chapterProgress: 0)
    private(set) var renderMode: EPUBRenderMode = .richWithImages
    private(set) var cacheGeneration = 0
    private(set) var searchQuery = ""
    private(set) var searchGroups: [EPUBSearchGroup] = []
    private(set) var inlineSearch = ReaderInlineSearchState()
    private(set) var isSearching = false
    private(set) var searchMessage: String?
    var activeFootnote: EPUBFootnotePresentation?
    private(set) var zoom: EPUBZoomItem?
    private(set) var textFallbackOffered = false
    private(set) var showsRawMarkdown = false
    private(set) var rawMarkdownSource: String?
    private(set) var isLoadingRawMarkdown = false
    private(set) var rawMarkdownError: String?
    private(set) var page = EPUBPageState()
    private var pendingSeek: EPUBLocation?
    let speech = TTSReaderController()
    let autoScroll = SmoothAutoScrollController()
    @ObservationIgnored private var speechBridge: EPUBSpeechBridge?
    @ObservationIgnored private var rsvpBridge: EPUBSpeechBridge?
    @ObservationIgnored private var rsvpChapter: Int?
    @ObservationIgnored private var rsvpBaseOffset = 0
    @ObservationIgnored private var rsvpDisplayToken: Int?
    @ObservationIgnored private var speechDisplayWaiter: (Int, AsyncStream<Bool>.Continuation)?
    @ObservationIgnored private var manualMoveWaiter: (Int, AsyncStream<Bool>.Continuation)?
    @ObservationIgnored private var manualMoveToken: Int?
    @ObservationIgnored private var manualMoveAckedToken: Int?
    @ObservationIgnored private var manualMovePositionedToken: Int?
    private var autoScrollCarryFrom: Int?
    private var autoScrollDwell: Task<Void, Never>?
    @ObservationIgnored private var autoScrollDwellInterrupted = false
    @ObservationIgnored private var autoScrollSuspended = false
    private var isPagedMode: Bool { pageLayoutKey?.paged != false }
    var hasAutoScroll: Bool { autoScroll.isActive || autoScrollCarryFrom != nil || autoScrollDwell != nil }
    var hidesChromeForAutoScroll: Bool {
        autoScroll.isActive || (autoScrollCarryFrom != nil && chapterStatus == .loading)
    }
    var canAutoScroll: Bool {
        canNavigate && chapterStatus == .shown && !isPagedMode && autoScroll.isAttached
    }

    @ObservationIgnored var positionSampler: (@MainActor () -> Task<EPUBPositionSample?, Never>?)?
    @ObservationIgnored var pageTurner: (@MainActor (Int) -> Bool)?
    @ObservationIgnored var flowSettler: (@MainActor () async -> Bool)?
    @ObservationIgnored private var finalSample: Task<EPUBPositionSample?, Never>?
    @ObservationIgnored private var outgoingSample: Task<EPUBPositionSample?, Never>?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var rawMarkdownTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchResults: [EPUBSearchResult] = []
    @ObservationIgnored private var footnoteTask: Task<Void, Never>?
    @ObservationIgnored private var zoomTask: Task<Void, Never>?
    @ObservationIgnored private var zoomCatalogTask: Task<Void, Never>?
    @ObservationIgnored private var zoomPageTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var zoomDecodeSpec: (maxPixelSize: Int, scale: CGFloat) = (2048, 1)
    @ObservationIgnored private var linkTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchPlan: EPUBPrefetchPlan?
    @ObservationIgnored private var prefetchID = 0
    @ObservationIgnored private var navigationStep = 1
    @ObservationIgnored private var requestToken = 0
    @ObservationIgnored private var searchToken = 0
    @ObservationIgnored private var displayConfirmed = false
    @ObservationIgnored private var confirmedToken: Int?
    @ObservationIgnored private var missedNoticeToken: Int?
    @ObservationIgnored private var visibleText = ""
    @ObservationIgnored private var processRetries = 0
    @ObservationIgnored private var pageLayoutKey: EPUBPageLayoutKey?
    private var measuredChapterPages: [Int: Int] = [:]
    private var readingPace = ReadingPaceEstimator(unit: .pages)
    @ObservationIgnored private var paceSampleStart: TimeInterval?

    init(selection: ReadingSelection, library: LibrarySession) {
        session = PageReaderSession(selection: selection, library: library)
    }

    var selection: ReadingSelection { session.selection }
    var isMarkdownBook: Bool { selection.book.format == .markdown }
    var canJumpToSavedLocation: Bool { active && book != nil && loadError == nil }
    var canNavigate: Bool { canJumpToSavedLocation && !showsRawMarkdown }
    var shownChapter: Int? { display?.chapterIndex }

    var currentChapterTitle: String {
        guard let book, let chapter = shownChapter else { return "" }
        return book.server.chapterTitles[chapter]
    }

    var chapterProgress: Double {
        if let pendingSeek, pendingSeek.chapterIndex == shownChapter { return pendingSeek.chapterProgress }
        if page.count > 0 {
            if page.count <= page.perScreen { return 0 }
            return page.showsLastPage ? 1 : Double(page.index) / Double(page.count - 1)
        }
        if location.chapterIndex == shownChapter { return location.chapterProgress }
        if case let .progress(requested)? = display?.target, requested.isFinite { return min(max(requested, 0), 1) }
        return 0
    }

    var bookFraction: Double {
        guard let book, let chapter = shownChapter, book.chapterCount > 0 else { return 0 }
        return min(max((Double(chapter) + chapterProgress) / Double(book.chapterCount), 0), 1)
    }

    var previousChapter: Int? { adjacentChapter(step: -1) }
    var nextChapter: Int? { adjacentChapter(step: 1) }

    func expectedPage(forChapterProgress progress: Double) -> Int? {
        guard page.count > 0 else { return nil }
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        return min(Int((clamped * Double(page.count - 1)).rounded()), page.count - 1)
    }

    var bookPage: EPUBPageState? {
        guard let chapter = shownChapter else { return nil }
        if page.count > 0 {
            return resolveBookPage(chapter: chapter, localPageIndex: page.index, chapterProgress: chapterProgress)
        }
        guard pageLayoutKey?.paged == true, !measuredChapterPages.isEmpty else { return nil }
        return resolveBookPage(chapter: chapter, localPageIndex: nil, chapterProgress: chapterProgress)
    }

    func estimatedBookPage(for target: EPUBLocation) -> EPUBPageState? {
        guard page.count > 0 || (pageLayoutKey?.paged == true && !measuredChapterPages.isEmpty) else {
            return nil
        }
        let localIndex = target.chapterIndex == shownChapter
            ? expectedPage(forChapterProgress: target.chapterProgress)
            : nil
        return resolveBookPage(
            chapter: target.chapterIndex, localPageIndex: localIndex, chapterProgress: target.chapterProgress
        )
    }

    func estimatedReadingETA(for target: EPUBLocation) -> ReadingETADuration? {
        guard !measuredChapterPages.isEmpty,
              let position = resolveBookPage(chapter: target.chapterIndex, localPageIndex: nil,
                                             chapterProgress: target.chapterProgress) else { return nil }
        return readingPace.estimatedRemaining(units: Double(position.count - position.index - 1))
    }

    private func resolveBookPage(chapter: Int, localPageIndex: Int?, chapterProgress: Double) -> EPUBPageState? {
        guard let book, book.chapterSizes.indices.contains(chapter) else { return nil }
        var measuredTotalBytes: UInt64 = 0
        var measuredTotalPages = 0
        var exactPrefixPages = 0
        var exactPrefixBytes: UInt64 = 0
        var measuredPrefixChapters = 0
        var exactSuffixPages = 0
        var exactSuffixBytes: UInt64 = 0
        var measuredSuffixChapters = 0

        for (ch, pages) in measuredChapterPages where book.chapterSizes.indices.contains(ch) && pages > 0 {
            let size = book.chapterSizes[ch]
            measuredTotalBytes += size
            measuredTotalPages += pages
            if ch < chapter {
                exactPrefixPages += pages
                exactPrefixBytes += size
                measuredPrefixChapters += 1
            } else if ch > chapter {
                exactSuffixPages += pages
                exactSuffixBytes += size
                measuredSuffixChapters += 1
            }
        }

        let currentKnownPages: Int?
        if chapter == shownChapter, page.count > 0 {
            currentKnownPages = page.count
        } else if let measured = measuredChapterPages[chapter], measured > 0 {
            currentKnownPages = measured
        } else {
            currentKnownPages = nil
        }

        let fallbackPages = max(1, currentKnownPages ?? page.count)
        let bytesPerPage = (measuredTotalBytes > 0 && measuredTotalPages > 0)
            ? Double(measuredTotalBytes) / Double(measuredTotalPages)
            : Double(book.chapterSizes[chapter]) / Double(fallbackPages)

        let totalPrefixBytes = book.chapterByteOffsets[chapter]
        let unmeasuredPrefixBytes = totalPrefixBytes > exactPrefixBytes ? (totalPrefixBytes - exactPrefixBytes) : 0
        let unmeasuredPrefixChapters = max(0, chapter - measuredPrefixChapters)
        let estimatedPrefixPages = unmeasuredPrefixChapters == 0
            ? 0
            : max(unmeasuredPrefixChapters, Int((Double(unmeasuredPrefixBytes) / max(1, bytesPerPage)).rounded()))
        let precedingPages = exactPrefixPages + estimatedPrefixPages

        let totalSuffixBytes = book.totalChapterBytes > book.chapterByteOffsets[chapter + 1]
            ? (book.totalChapterBytes - book.chapterByteOffsets[chapter + 1])
            : 0
        let unmeasuredSuffixBytes = totalSuffixBytes > exactSuffixBytes ? (totalSuffixBytes - exactSuffixBytes) : 0
        let unmeasuredSuffixChapters = max(0, (book.chapterCount - 1 - chapter) - measuredSuffixChapters)
        let estimatedSuffixPages = unmeasuredSuffixChapters == 0
            ? 0
            : max(unmeasuredSuffixChapters, Int((Double(unmeasuredSuffixBytes) / max(1, bytesPerPage)).rounded()))
        let followingPages = exactSuffixPages + estimatedSuffixPages

        let currentChapterPages = currentKnownPages
            ?? max(1, Int((Double(book.chapterSizes[chapter]) / max(1, bytesPerPage)).rounded()))
        let resolvedLocalIndex: Int
        if let localPageIndex {
            resolvedLocalIndex = min(max(0, localPageIndex), currentChapterPages - 1)
        } else {
            let clamped = chapterProgress.isFinite ? min(max(chapterProgress, 0), 1) : 0
            resolvedLocalIndex = min(
                max(0, Int((clamped * Double(max(currentChapterPages - 1, 0))).rounded())),
                currentChapterPages - 1
            )
        }
        let totalBookPages = max(1, precedingPages + currentChapterPages + followingPages)
        let bookPageIndex = min(max(0, precedingPages + resolvedLocalIndex), totalBookPages - 1)
        return EPUBPageState(index: bookPageIndex, count: totalBookPages)
    }

    private func order(of point: EPUBLocation, tolerance: Double) -> Int {
        guard let chapter = shownChapter else { return 0 }
        if point.chapterIndex != chapter { return point.chapterIndex < chapter ? -1 : 1 }
        if let target = expectedPage(forChapterProgress: point.chapterProgress) {
            return page.shows(target) ? 0 : (target < page.index ? -1 : 1)
        }
        let delta = point.chapterProgress - chapterProgress
        return abs(delta) < tolerance ? 0 : (delta < 0 ? -1 : 1)
    }

    private(set) var jumpReturn = ReaderJumpReturn<EPUBLocation>()

    var jumpReturnDirection: ReaderJumpDirection? {
        canNavigate && jumpReturn.isAvailable ? jumpReturn.direction : nil
    }

    func returnFromJump() {
        guard canNavigate, displayConfirmed, let target = jumpReturn.take(current: location) else { return }
        go(to: target)
    }

    var jumpHistoryLabels: [String] {
        jumpReturn.history.map { entry in
            let percent = Int((min(max(entry.chapterProgress, 0), 1) * 100).rounded())
            return String(localized: "\(entry.chapterIndex + 1)장 · \(percent)%")
        }
    }

    func selectJumpHistory(_ index: Int) {
        guard canNavigate, displayConfirmed, let target = jumpReturn.takeHistory(at: index, current: location) else { return }
        go(to: target)
    }

    func clearJumpHistory() {
        jumpReturn.clearHistory()
    }

    private func noteJump() {
        guard canNavigate, displayConfirmed else { return }
        jumpReturn.willJump(from: location, at: ProcessInfo.processInfo.systemUptime)
    }

    func didTurnPage(step: Int) {
        guard canNavigate else { return }
        cancelFootnoteLookup()
        jumpReturn.didTurnPage()
        guard !speech.isActive, !hasAutoScroll else { resetReadingPaceSample(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if step > 0, let start = paceSampleStart {
            let units = page.count > 0 ? min(page.perScreen, page.count - page.index) : 1
            readingPace.recordSample(deltaUnits: Double(units), elapsedSeconds: now - start)
        }
        paceSampleStart = now
    }

    func resetReadingPaceSample() {
        paceSampleStart = nil
    }

    func go(toBookFraction fraction: Double) {
        guard canNavigate, let book else { return }
        let target = EPUBLocation(bookFraction: fraction, chapterCount: book.chapterCount)
        if target.chapterIndex == shownChapter, chapterStatus == .loading {
            noteJump()
            pendingSeek = target
            return
        }
        guard order(of: target, tolerance: 1e-6) != 0 || chapterStatus != .shown else { return }
        noteJump()
        go(chapter: target.chapterIndex, target: .progress(target.chapterProgress))
    }

    func adjustPosition(_ step: Int) {
        turnPage(step)
    }

    func quickJump(step: Int, bookmarks: [Bookmark]) -> EPUBQuickJump? {
        guard canNavigate, let book, shownChapter != nil else { return nil }
        let direction = step < 0 ? -1 : 1
        var best: EPUBQuickJump?
        func consider(_ candidate: EPUBQuickJump) {
            guard order(of: candidate.location, tolerance: 0.001) == direction else { return }
            guard let current = best else { best = candidate; return }
            let closer = direction < 0
                ? candidate.location.packed > current.location.packed
                : candidate.location.packed < current.location.packed
            if closer || (candidate.location.packed == current.location.packed && candidate.bookmark != nil) {
                best = candidate
            }
        }
        for chapter in book.sectionStarts {
            consider(EPUBQuickJump(location: EPUBLocation(chapterIndex: chapter, chapterProgress: 0), bookmark: nil))
        }
        for bookmark in bookmarks {
            consider(EPUBQuickJump(location: bookmark.epubLocation.clamped(chapterCount: book.chapterCount), bookmark: bookmark))
        }
        return best
    }

    func open(_ jump: EPUBQuickJump) {
        noteJump()
        go(to: jump.location)
    }

    func start(mode: EPUBRenderMode) {
        guard !active else { return }
        active = true
        renderMode = mode
        open()
    }

    func retry() {
        if active, book == nil { open() }
    }

    func setShowsRawMarkdown(_ show: Bool) {
        guard isMarkdownBook, show != showsRawMarkdown else { return }
        if show {
            stopAutoScroll()
            clearRSVP()
            if speech.isActive { speech.stop() }
            showsRawMarkdown = true
            if rawMarkdownSource == nil && !isLoadingRawMarkdown {
                loadRawMarkdown()
            }
        } else {
            leaveRawMarkdown()
            if display?.mode != renderMode || chapterStatus != .shown { reloadChapter() }
        }
    }

    private func leaveRawMarkdown() {
        showsRawMarkdown = false
        rawMarkdownTask?.cancel()
        rawMarkdownTask = nil
        rawMarkdownSource = nil
        isLoadingRawMarkdown = false
        rawMarkdownError = nil
    }

    func reloadRawMarkdown() {
        guard isMarkdownBook, showsRawMarkdown else { return }
        rawMarkdownSource = nil
        rawMarkdownError = nil
        loadRawMarkdown()
    }

    private func loadRawMarkdown() {
        rawMarkdownTask?.cancel()
        isLoadingRawMarkdown = true
        rawMarkdownError = nil
        let currentSelection = selection
        rawMarkdownTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () async throws -> String in
                try Task.checkCancellation()
                defer { withExtendedLifetime(currentSelection.fileAccess) {} }
                let file = try PageReaderFile.locate(currentSelection)
                guard file.size <= MarkdownDocumentLimits.maxBytes else { throw FileImportError.markdownTooLarge }
                let encoding = currentSelection.book.preferredEncodingID.flatMap(TextEncodingKind.init(rawValue:))
                return try await HTMLBookDocument.decode(file.url, encodingOverride: encoding)
            }
            do {
                let text = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                rawMarkdownSource = text
                isLoadingRawMarkdown = false
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                let message = await session.openFailureMessage(for: error)
                guard !Task.isCancelled else { return }
                isLoadingRawMarkdown = false
                rawMarkdownError = message
            }
        }
    }

    func prepareRSVP(focus: ReaderNativeKeyFocus) async -> (text: String, offset: Int)? {
        guard canNavigate, chapterStatus == .shown, let book, let chapter = shownChapter,
              let token = display?.token, confirmedToken == token else { return nil }
        stopAutoScroll()
        if speech.isActive { speech.stop() }
        let bridge = EPUBSpeechBridge(focus: focus)
        guard let segment = try? await bridge.rsvpSegment(
            title: book.server.chapterTitles[chapter], chapter: chapter, fromViewport: true
        ), !segment.text.isEmpty, display?.token == token, confirmedToken == token else {
            bridge.clear()
            return nil
        }
        rsvpBridge = bridge
        rsvpChapter = chapter
        rsvpBaseOffset = segment.sourceUTF16Offset
        rsvpDisplayToken = token
        return (segment.text, 0)
    }

    func commitRSVPExit(utf16Offset: Int) {
        let bridge = rsvpBridge
        let chapter = rsvpChapter
        let baseOffset = rsvpBaseOffset
        let token = rsvpDisplayToken
        rsvpBridge = nil
        rsvpChapter = nil
        rsvpBaseOffset = 0
        rsvpDisplayToken = nil
        guard let bridge else { return }
        Task { @MainActor [weak self] in
            defer { bridge.clear() }
            guard let self, let chapter, let token, canNavigate,
                  shownChapter == chapter, display?.token == token, confirmedToken == token else { return }
            _ = try? await bridge.revealRSVPPosition(utf16Offset: baseOffset + utf16Offset, token: token)
        }
    }

    private func clearRSVP() {
        rsvpBridge?.clear()
        rsvpBridge = nil
        rsvpChapter = nil
        rsvpBaseOffset = 0
        rsvpDisplayToken = nil
    }

    func go(chapter: Int, target: EPUBScrollTarget) {
        guard canNavigate, let book else { return }
        stopAutoScroll()
        clearRSVP()
        speech.stop()
        request(min(max(chapter, 0), book.chapterCount - 1), target, preservingSpeech: false)
    }

    func startAutoScroll(pointsPerSecond: Double) -> Bool {
        guard !autoScrollSuspended, !ReaderPowerPolicy.shared.critical, canAutoScroll else { return false }
        if speech.isActive { speech.stop() }
        cancelAutoScrollDwell()
        autoScrollDwellInterrupted = false
        let chapter = shownChapter
        if beginAutoScroll(pointsPerSecond: pointsPerSecond, in: chapter) { return true }
        guard nextChapter != nil else { return false }
        autoScroll.setSpeed(pointsPerSecond)
        autoScrollDwell = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            guard shownChapter == chapter, canAutoScroll, !ReaderPowerPolicy.shared.critical else {
                stopAutoScroll()
                return
            }
            if beginAutoScroll(pointsPerSecond: autoScroll.pointsPerSecond, in: chapter) {
                autoScrollDwell = nil
                return
            }
            let key = pageLayoutKey
            let span = Double((key?.verticalWriting == true ? key?.width : key?.height) ?? 0)
            let seconds = (span > 0 ? span : 600) / max(autoScroll.pointsPerSecond, 1)
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            // Late images or fonts can widen the chapter past the screen; its settled extent decides.
            guard let flowSettler, await flowSettler(), !Task.isCancelled else {
                autoScrollDwell = nil
                return
            }
            autoScrollDwell = nil
            if shownChapter == chapter, canAutoScroll,
               beginAutoScroll(pointsPerSecond: autoScroll.pointsPerSecond, in: chapter) { return }
            advanceAutoScroll(from: chapter)
        }
        return true
    }

    func turnsPagesRightToLeft(verticalWriting: Bool) -> Bool {
        (book?.server.content.pageProgressionDirection ?? .default).turnsPagesRightToLeft(verticalWriting: verticalWriting)
    }

    private func beginAutoScroll(pointsPerSecond: Double, in chapter: Int?) -> Bool {
        autoScroll.start(pointsPerSecond: pointsPerSecond, onEnd: { [weak self] in
            self?.advanceAutoScroll(from: chapter)
        })
    }

    private func cancelAutoScrollDwell() {
        autoScrollDwell?.cancel()
        autoScrollDwell = nil
    }

    @discardableResult
    func interruptAutoScrollDwell() -> Bool {
        guard autoScrollDwell != nil else { return false }
        stopAutoScroll()
        return true
    }

    func setAutoScrollSuspended(_ suspended: Bool) {
        autoScrollSuspended = suspended
        autoScroll.setSuspended(suspended)
        if suspended {
            if autoScrollDwell != nil {
                cancelAutoScrollDwell()
                autoScrollDwellInterrupted = true
            }
        } else if autoScrollDwellInterrupted {
            autoScrollDwellInterrupted = false
            _ = startAutoScroll(pointsPerSecond: autoScroll.pointsPerSecond)
        } else {
            resumeAutoScrollAfterChapter(speed: autoScroll.pointsPerSecond)
        }
    }

    func stopAutoScroll() {
        autoScrollCarryFrom = nil
        autoScrollDwellInterrupted = false
        cancelAutoScrollDwell()
        autoScroll.stop()
    }

    func resumeAutoScrollAfterChapter(speed: Double) {
        guard let previous = autoScrollCarryFrom, !autoScrollSuspended, chapterStatus != .loading else { return }
        autoScrollCarryFrom = nil
        guard let chapter = shownChapter, previous != chapter, chapterStatus == .shown,
              !ReaderPowerPolicy.shared.critical, canAutoScroll else { return }
        _ = startAutoScroll(pointsPerSecond: speed)
    }

    private func advanceAutoScroll(from chapter: Int?) {
        guard let chapter, chapter == shownChapter, let next = adjacentChapter(from: chapter, step: 1),
              !autoScrollSuspended else { return }
        guard ProcessInfo.processInfo.thermalState != .critical else {
            stopAutoScroll()
            return
        }
        autoScrollCarryFrom = chapter
        request(next, .progress(0), preservingSpeech: false)
    }

    func go(to location: EPUBLocation) {
        guard let book else { return }
        let clamped = location.clamped(chapterCount: book.chapterCount)
        go(chapter: clamped.chapterIndex, target: .progress(clamped.chapterProgress))
    }

    func jump(to annotation: BookAnnotation) {
        noteJump()
        go(to: annotation)
    }

    func go(to annotation: BookAnnotation) {
        guard case let .epubChapter(chapter, start, end, context) = annotation.anchor else { return }
        if showsRawMarkdown { leaveRawMarkdown() }
        go(chapter: chapter, target: .annotation(start: start, end: end, quote: annotation.selectedText, context: context))
    }

    @discardableResult
    func turnChapter(_ step: Int) -> Bool {
        guard canNavigate else { return false }
        if chapterStatus == .loading { return true }
        guard let chapter = step < 0 ? previousChapter : nextChapter else { return false }
        didTurnPage(step: step)
        if speech.isActive, speech.allowsManualPageTurn {
            restartSpeechOnChapter(chapter, progress: step < 0 ? 1 : 0)
        } else {
            go(chapter: chapter, target: .progress(step < 0 ? 1 : 0))
        }
        return true
    }

    @discardableResult
    func turnPage(_ step: Int) -> Bool {
        guard canNavigate else { return false }
        stopAutoScroll()
        if speech.isActive && !speech.allowsManualPageTurn { return false }
        if chapterStatus == .shown, let pageTurner, pageTurner(step) { return true }
        return turnChapter(step)
    }

    func startReadAloud(focus: ReaderNativeKeyFocus) {
        if speech.isActive { speech.toggle(); return }
        guard canNavigate, chapterStatus == .shown, let book, let chapter = shownChapter else { return }
        stopAutoScroll()
        rsvpBridge = nil
        let bridge = EPUBSpeechBridge(focus: focus)
        speechBridge = bridge
        speech.useBook(selection.book, library: session.library)
        let providers = speechProviders(
            startingAt: chapter, fromViewport: true, bridge: bridge, book: book,
            awaitMoveOnDisplay: nil
        )
        speech.start(
            title: selection.book.title, isPrivate: selection.book.isSecretVault, language: book.server.language,
            onPosition: { [weak self] position in
                guard let position else { bridge.clear(); return }
                guard let self, let display, position.sourceID == UInt64(display.chapterIndex),
                      confirmedToken == display.token else { return }
                bridge.follow(position, token: display.token)
            },
            previousSegment: providers.backward, provider: providers.forward
        ) { [weak self] in
            self?.session.notice = $0
        }
    }

    private func restartSpeechOnChapter(_ chapter: Int, progress: Double) {
        stopAutoScroll()
        guard let book else { return }
        request(chapter, .progress(progress), preservingSpeech: true)
        guard let bridge = speechBridge else { speech.stop(); return }
        let providers = speechProviders(
            startingAt: chapter, fromViewport: progress > 0, bridge: bridge, book: book,
            awaitMoveOnDisplay: nil
        )
        _ = speech.restartForManualPageTurn(using: providers.forward, previousSegment: providers.backward)
    }

    private func speechProviders(
        startingAt chapter: Int, fromViewport: Bool, bridge: EPUBSpeechBridge, book: EPUBOpenedBook,
        awaitMoveOnDisplay moveToken: Int?
    ) -> (forward: TTSReaderController.SegmentProvider, backward: TTSReaderController.SegmentProvider) {
        var next: Int? = chapter
        var current: Int?
        var currentStart = 0
        var resumeAt: Int?
        var first = true
        var movedToken = moveToken
        @MainActor func load(
            index: Int, fromViewport: Bool, progress: Double, from start: Int? = nil, upTo end: Int? = nil
        ) async throws -> TTSReaderSegment {
            if display?.chapterIndex != index {
                request(index, .progress(progress), preservingSpeech: true)
            }
            guard let token = display?.token, await waitForSpeechDisplay(token) else {
                try Task.checkCancellation()
                throw SpeechDisplayError.unavailable
            }
            if movedToken == token {
                movedToken = nil
                guard await waitForManualMoveSettled(token) else {
                    try Task.checkCancellation()
                    throw SpeechDisplayError.unavailable
                }
            }
            let segment = try await bridge.segment(
                title: book.server.chapterTitles[index], chapter: index, fromViewport: fromViewport,
                from: start, upTo: end
            )
            current = index
            currentStart = segment.sourceUTF16Offset
            return segment
        }
        let forward: TTSReaderController.SegmentProvider = { [weak self] in
            guard let self else { return nil }
            if let resume = resumeAt, let index = current {
                let segment = try await load(index: index, fromViewport: false, progress: 0, from: resume)
                resumeAt = nil
                return segment
            }
            guard let index = next else { return nil }
            let initial = first
            first = false
            let segment = try await load(index: index, fromViewport: initial && fromViewport, progress: 0)
            next = adjacentChapter(from: index, step: 1)
            return segment
        }
        let backward: TTSReaderController.SegmentProvider = { [weak self] in
            guard let self, let index = current else { return nil }
            if currentStart > 0 {
                let cut = currentStart
                let segment = try await load(index: index, fromViewport: false, progress: 0, from: 0, upTo: cut)
                resumeAt = cut
                return segment
            }
            guard let previous = adjacentChapter(from: index, step: -1) else { return nil }
            let segment = try await load(index: previous, fromViewport: false, progress: 1)
            resumeAt = nil
            next = index
            return segment
        }
        return (forward, backward)
    }

    private enum SpeechDisplayError: Error { case unavailable }

    private func waitForSpeechDisplay(_ token: Int) async -> Bool {
        guard !Task.isCancelled, display?.token == token else { return false }
        if confirmedToken == token { return true }
        let (ready, continuation) = AsyncStream<Bool>.makeStream()
        speechDisplayWaiter = (token, continuation)
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            continuation.finish()
        }
        defer {
            deadline.cancel()
            if speechDisplayWaiter?.0 == token { speechDisplayWaiter = nil }
        }
        return await ready.first(where: { _ in true }) == true
    }

    private func finishSpeechDisplay(_ token: Int, ready: Bool) {
        guard let (waiting, continuation) = speechDisplayWaiter, waiting == token else { return }
        speechDisplayWaiter = nil
        continuation.yield(ready)
        continuation.finish()
    }

    private func waitForManualMoveSettled(_ token: Int) async -> Bool {
        if manualMoveAckedToken == token && manualMovePositionedToken == token { return true }
        guard !Task.isCancelled, display?.token == token else { return false }
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        manualMoveWaiter = (token, continuation)
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            continuation.finish()
        }
        defer {
            deadline.cancel()
            if manualMoveWaiter?.0 == token { manualMoveWaiter = nil }
        }
        return await stream.first(where: { _ in true }) == true
    }

    private func finishWaiter(_ slot: inout (Int, AsyncStream<Bool>.Continuation)?, token: Int, ok: Bool) {
        guard let (waiting, continuation) = slot, waiting == token else { return }
        slot = nil
        continuation.yield(ok)
        continuation.finish()
    }

    func open(_ row: EPUBTOCRow) {
        guard let chapter = row.chapterIndex else { return }
        noteJump()
        go(chapter: chapter, target: row.fragment.map(EPUBScrollTarget.fragment) ?? .progress(0))
    }

    func jump(to bookmark: Bookmark) {
        if showsRawMarkdown { leaveRawMarkdown() }
        noteJump()
        go(to: bookmark.epubLocation)
    }

    func reloadChapter() {
        guard canNavigate, let display else { return }
        speech.stop()
        request(display.chapterIndex, reloadTarget(for: display))
    }

    private func reloadTarget(for display: EPUBDisplayRequest) -> EPUBScrollTarget {
        if displayConfirmed, location.chapterIndex == display.chapterIndex {
            return .progress(location.chapterProgress)
        }
        return display.target
    }

    func setRenderMode(_ mode: EPUBRenderMode) {
        guard mode != renderMode else { return }
        renderMode = mode
        reloadChapter()
    }

    func activateFootnote(
        href: String, url: URL, fragment: String, chapter: Int, label: String, bodyText: String,
        isTruncated: Bool, needsCrossChapterLookup: Bool, requiresFootnoteContext: Bool = false
    ) {
        guard canNavigate, let server = book?.server, let token = display?.token else { return }
        linkTask?.cancel()
        cancelFootnoteLookup()
        if !needsCrossChapterLookup {
            guard !bodyText.isEmpty else { followLink(url, from: chapter); return }
            presentFootnote(
                EPUBFootnotePreview(id: url.fragment ?? fragment, label: label, bodyText: bodyText,
                                    isTruncated: isTruncated, sourceHref: href),
                url: url, from: chapter
            )
            return
        }
        guard case let .epub(package) = server.content, server.chapterPaths.indices.contains(chapter) else {
            followLink(url, from: chapter)
            return
        }
        let basePath = server.chapterPaths[chapter]
        let worker = Task.detached(priority: .userInitiated) { () throws -> EPUBFootnotePreview? in
            try Task.checkCancellation()
            let path = try href.hasPrefix("/")
                ? package.resolve(String(href.dropFirst()), relativeTo: "")
                : package.resolve(href, relativeTo: basePath)
            guard let mime = package.mimeType(atPath: path),
                  ["application/xhtml+xml", "text/html"].contains(EPUBServePolicy.baseType(mime)) else { return nil }
            let resource = try package.resource(atPath: path, maxBytes: 2 * 1_024 * 1_024)
            try Task.checkCancellation()
            return EPUBFootnoteExtractor.extract(
                fragmentID: fragment, fromHTML: resource.data, sourceHref: href, label: label,
                requiresFootnoteContext: requiresFootnoteContext
            )
        }
        footnoteTask = Task { [weak self] in
            let preview = await withTaskCancellationHandler {
                try? await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, canNavigate, display?.token == token else { return }
            footnoteTask = nil
            if let preview {
                presentFootnote(preview, url: url, from: chapter)
            } else {
                followLink(url, from: chapter)
            }
        }
    }

    private func presentFootnote(_ preview: EPUBFootnotePreview, url: URL, from chapter: Int) {
        activeFootnote = EPUBFootnotePresentation(preview: preview, url: url, sourceChapter: chapter)
    }

    private func cancelFootnoteLookup() {
        footnoteTask?.cancel()
        footnoteTask = nil
    }

    func followLink(_ url: URL, from chapter: Int?) {
        guard canNavigate, let server = book?.server else { return }
        guard url.scheme?.lowercased() == EPUBContentServer.scheme else {
            session.notice = String(localized: "책 밖의 주소로 연결되는 링크는 열지 않아요.")
            return
        }
        cancelFootnoteLookup()
        linkTask?.cancel()
        linkTask = Task {
            let target = await Task.detached(priority: .userInitiated) {
                server.linkTarget(for: url, currentChapter: chapter)
            }.value
            guard !Task.isCancelled, canNavigate else { return }
            guard let target else {
                session.notice = String(localized: "링크가 가리키는 곳을 이 책 안에서 찾을 수 없어요.")
                return
            }
            noteJump()
            go(chapter: target.chapterIndex, target: target.fragment.map(EPUBScrollTarget.fragment) ?? .progress(0))
        }
    }

    func didMoveManually(token: Int, moveToken: Int) {
        guard canNavigate, display?.token == token else { return }
        cancelFootnoteLookup()
        manualMoveToken = moveToken
        interruptAutoScrollDwell()
        if speech.isActive, speech.allowsManualPageTurn, let book, let chapter = shownChapter,
           let bridge = speechBridge {
            manualMoveAckedToken = nil
            manualMovePositionedToken = nil
            let providers = speechProviders(
                startingAt: chapter, fromViewport: true, bridge: bridge, book: book,
                awaitMoveOnDisplay: token
            )
            if !speech.restartForManualPageTurn(using: providers.forward, previousSegment: providers.backward) {
                speech.stop()
            }
        } else {
            speech.stop()
        }
    }

    func didAcknowledgeManualMove(token: Int, moveToken: Int) {
        guard display?.token == token else {
            finishWaiter(&manualMoveWaiter, token: token, ok: false)
            return
        }
        guard moveToken == manualMoveToken else { return }
        manualMoveAckedToken = token
        if manualMovePositionedToken == token {
            finishWaiter(&manualMoveWaiter, token: token, ok: true)
        }
    }

    func didSettleManualMove(token: Int, moveToken: Int) {
        guard canNavigate, display?.token == token, moveToken == manualMoveToken else { return }
        manualMovePositionedToken = token
        if manualMoveAckedToken == token {
            finishWaiter(&manualMoveWaiter, token: token, ok: true)
        }
    }

    func didReport(
        token: Int, progress: Double, text: String, ready: Bool, missed: Bool = false, paged: Bool = false
    ) {
        guard canNavigate, let book, let display, display.token == token else { return }
        session.library.readerCompletesAtShownEnd(paged, for: session.bookID)
        if ready {
            outgoingSample = nil
            confirmedToken = token
            if paceSampleStart == nil, !speech.isActive, !hasAutoScroll {
                paceSampleStart = ProcessInfo.processInfo.systemUptime
            }
            finishSpeechDisplay(token, ready: true)
            if chapterStatus != .shown { chapterStatus = .shown }
            resumeAutoScrollAfterChapter(speed: autoScroll.pointsPerSecond)
            if missed, missedNoticeToken != token {
                missedNoticeToken = token
                if case .annotation = display.target {
                    session.notice = String(localized: "저장한 구절을 이 장에서 정확히 찾지 못해 장의 처음을 보여 드려요.")
                } else {
                    session.notice = String(localized: "검색한 곳을 이 장에서 정확히 찾지 못해 장의 처음을 보여 드려요.")
                }
            }
            schedulePrefetch()
        }
        guard confirmedToken == token else { return }
        let reported = EPUBLocation(chapterIndex: display.chapterIndex, chapterProgress: progress)
        recordPosition(reported, text: text, chapterCount: book.chapterCount, seed: ready)
        if !paged, reported.chapterIndex == book.chapterCount - 1,
           reported.chapterProgress >= ReadingProgress.chapterEndProgress {
            session.didShowEnd()
        }
        if ready, let seek = pendingSeek {
            pendingSeek = nil
            if seek.chapterIndex == display.chapterIndex {
                go(chapter: seek.chapterIndex, target: .progress(seek.chapterProgress))
            }
        }
    }

    private func recordPosition(_ reported: EPUBLocation, text: String, chapterCount: Int, seed: Bool = false) {
        if location != reported { location = reported }
        visibleText = text
        if seed, !displayConfirmed {
            displayConfirmed = true
            session.didConfirmDisplay(location: reported, chapterCount: chapterCount)
        }
        session.locationDidChange(reported, chapterCount: chapterCount)
    }

    func didReportPages(
        token: Int, index: Int, count: Int, perScreen: Int = 1, readingScreens: Int = 0, layoutKey: EPUBPageLayoutKey? = nil
    ) {
        guard canNavigate, let display, display.token == token else { return }
        if let layoutKey, pageLayoutKey != layoutKey {
            pageLayoutKey = layoutKey
            measuredChapterPages.removeAll()
        }
        let total = max(count, 0)
        let units = isPagedMode ? total : readingScreens
        if units > 0, measuredChapterPages[display.chapterIndex] != units {
            measuredChapterPages[display.chapterIndex] = units
        }
        if isPagedMode {
            stopAutoScroll()
        }
        let next = EPUBPageState(
            index: total == 0 ? 0 : min(max(index, 0), total - 1), count: total, perScreen: max(1, perScreen)
        )
        if page != next { page = next }
        if total > 1, next.index + 2 * next.perScreen >= total, prefetchTask == nil {
            schedulePrefetch()
        }
    }

    func didShowLastPage(token: Int) {
        guard canNavigate, chapterStatus == .shown, confirmedToken == token, let book, let display,
              display.token == token, display.chapterIndex == book.chapterCount - 1 else { return }
        session.library.readerDidDisplayEntireFinalChapter(for: session.bookID)
    }

    func didDisplayEntireChapter(token: Int) {
        guard canNavigate, chapterStatus == .shown, confirmedToken == token, let book, let display,
              display.token == token, display.chapterIndex == book.chapterCount - 1 else { return }
        session.library.readerDidDisplayEntireFinalChapter(for: session.bookID)
    }

    func chapterProcessDidTerminate(token: Int) {
        guard canNavigate, let display, display.token == token else { return }
        speech.stop()
        if processRetries < 2 {
            processRetries += 1
            request(display.chapterIndex, reloadTarget(for: display), recoveringProcess: true)
        } else {
            stopAutoScroll()
            textFallbackOffered = display.mode == .richWithImages
            chapterStatus = .failed(textFallbackOffered
                ? String(localized: "이 장을 표시하는 중에 화면이 여러 번 멈췄어요. 다시 시도하거나 글자만 보기로 읽어 주세요.")
                : String(localized: "이 장을 표시하는 중에 화면이 여러 번 멈췄어요. 다시 시도해 주세요."))
        }
    }

    func chapterProcessDidStabilize(token: Int) {
        guard display?.token == token, chapterStatus == .shown else { return }
        processRetries = 0
    }

    // Fail closed on raw book markup; text-only rendering does not expose that markup.
    func contentRulesUnavailable(token: Int) {
        guard canNavigate, display?.token == token else { return }
        finishSpeechDisplay(token, ready: false)
        stopAutoScroll()
        textFallbackOffered = true
        chapterStatus = .failed(
            String(localized: "책을 안전하게 표시하는 보호 규칙을 준비하지 못해 원래 서식과 그림을 보여 드릴 수 없어요. 다시 시도하거나 글자만 보기로 읽어 주세요.")
        )
    }

    func didFinishLoading(token: Int) {
        guard canNavigate, display?.token == token, chapterStatus == .loading else { return }
        stopAutoScroll()
        chapterStatus = .shown
        schedulePrefetch()
    }

    func chapterDidFail(token: Int, error: Error?) {
        guard canNavigate, display?.token == token else { return }
        finishSpeechDisplay(token, ready: false)
        stopAutoScroll()
        let mapped = error.flatMap { cause -> Error? in
            cause is EPUBError || cause is ArchiveOpenError || cause is ArchiveReadError || cause is FileImportError
                ? FileImportError.epubError(for: cause) : nil
        }
        chapterStatus = .failed(
            (mapped as? FileImportError)?.errorDescription ?? String(localized: "이 장을 표시하지 못했어요. 다시 시도해 주세요.")
        )
    }

    func addBookmark() {
        guard canNavigate, chapterStatus == .shown, let display, location.chapterIndex == display.chapterIndex else { return }
        var preview = currentChapterTitle
        preview += " · " + location.chapterProgress.formatted(.percent.precision(.fractionLength(0)))
        let words = visibleText.split(whereSeparator: \.isWhitespace).prefix(24).joined(separator: " ")
        if !words.isEmpty { preview += " · " + String(words.prefix(80)) }
        session.addBookmark(location: location, preview: preview)
    }

    func flushProgress() {
        session.flushProgress()
        guard canNavigate, let sampler = positionSampler else { return }
        let assertion = ReaderBackgroundSave()
        guard let sampling = sampler() else {
            assertion.end()
            return
        }
        Task { [weak self] in
            defer { assertion.end() }
            guard let sample = await sampling.value, let self else { return }
            didReport(
                token: sample.token, progress: sample.progress, text: sample.text, ready: false, paged: page.count > 0
            )
            session.flushProgress()
        }
    }

    func webViewWillTearDown(_ sampling: Task<EPUBPositionSample?, Never>?) {
        positionSampler = nil
        pageTurner = nil
        flowSettler = nil
        finalSample = sampling
    }

    func samplePositionForBookSwitch() async {
        let measured = location
        guard let token = confirmedToken, let sample = await finalPositionSample()?.value,
              active, confirmedToken == token, sample.token == token, location == measured, let book else { return }
        let position = EPUBLocation(chapterIndex: measured.chapterIndex, chapterProgress: sample.progress)
        recordPosition(position, text: sample.text, chapterCount: book.chapterCount)
    }

    private func finalPositionSample() -> Task<EPUBPositionSample?, Never>? {
        display?.token == confirmedToken ? (positionSampler?() ?? finalSample) : outgoingSample
    }

    func search(_ query: String) {
        searchTask?.cancel()
        searchTask = nil
        searchToken += 1
        let token = searchToken
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchQuery = trimmed
        searchGroups = []
        searchResults = []
        inlineSearch.dismiss(clearQuery: true)
        searchMessage = nil
        guard canNavigate, !trimmed.isEmpty, let server = book?.server else {
            isSearching = false
            return
        }
        isSearching = true
        let titles = server.chapterTitles
        let worker = Task.detached(priority: .userInitiated) { try await server.search(trimmed) }
        searchTask = Task {
            do {
                let results = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, token == searchToken else { return }
                searchResults = results
                searchGroups = Self.grouped(results, titles: titles)
                isSearching = false
                if results.isEmpty {
                    searchMessage = String(localized: "‘\(trimmed)’을(를) 찾지 못했어요.")
                } else if results.count >= EPUBSearchEngine.defaultMaxResults {
                    searchMessage = String(localized: "결과가 많아 앞쪽 \(results.count)개만 보여 드려요.")
                }
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, token == searchToken else { return }
                isSearching = false
                searchMessage = String(localized: "검색하지 못했어요. 다시 시도해 주세요.")
            }
        }
    }

    func open(_ result: EPUBSearchResult) {
        guard let index = searchResults.firstIndex(where: { $0.id == result.id }) else { return }
        inlineSearch.activate(query: searchQuery, totalMatches: searchResults.count, selectedIndex: index)
        openSearchMatch(result)
    }

    func stepSearch(_ step: Int) {
        guard canNavigate, let index = step < 0 ? inlineSearch.stepPrevious() : inlineSearch.stepNext(),
              searchResults.indices.contains(index) else { return }
        openSearchMatch(searchResults[index])
    }

    func clearSearch() {
        search("")
    }

    private func openSearchMatch(_ result: EPUBSearchResult) {
        let truncated = searchResults.count >= EPUBSearchEngine.defaultMaxResults
            && searchGroups.last?.id == result.chapterIndex
        let expected = truncated ? nil : searchGroups.first { $0.id == result.chapterIndex }?.results.count
        noteJump()
        go(chapter: result.chapterIndex, target: .text(
            query: searchQuery, occurrence: result.occurrenceIndex, expectedCount: expected
        ))
    }

    private static func grouped(_ results: [EPUBSearchResult], titles: [String]) -> [EPUBSearchGroup] {
        var groups: [EPUBSearchGroup] = []
        var positions: [Int: Int] = [:]
        for result in results {
            if let position = positions[result.chapterIndex] {
                groups[position].results.append(result)
            } else {
                positions[result.chapterIndex] = groups.count
                let title = titles.indices.contains(result.chapterIndex) ? titles[result.chapterIndex] : result.chapterTitle
                groups.append(EPUBSearchGroup(id: result.chapterIndex, title: title, results: [result]))
            }
        }
        return groups
    }

    func showImage(
        source: String, catalogSource: String? = nil, occurrence: Int = 0, maxPixelSize: Int, scale: CGFloat
    ) {
        guard canNavigate, let server = book?.server, zoom == nil else { return }
        let chapter = shownChapter ?? location.chapterIndex
        let matchSource = catalogSource ?? source
        let item = EPUBZoomItem(phase: .loading)
        zoom = item
        zoomDecodeSpec = (maxPixelSize, scale)
        let id = item.id

        zoomTask?.cancel()
        zoomTask = Task {
            let phase = await Self.decodeZoomPhase(
                source: source, server: server, maxPixelSize: maxPixelSize, scale: scale
            )
            guard !Task.isCancelled, zoom?.id == id else {
                if case let .vector(vector) = phase { server.releaseVector(vector.url) }
                return
            }
            zoomTask = nil
            zoom?.phase = phase
            if let zoom, zoom.entries.indices.contains(zoom.initialIndex) {
                self.zoom?.phases[zoom.initialIndex] = phase
            }
        }

        zoomCatalogTask?.cancel()
        zoomCatalogTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                try await server.imageCatalog()
            }
            let entries: [EPUBImageEntry]
            do {
                entries = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
            } catch {
                return
            }
            guard !Task.isCancelled, zoom?.id == id, !entries.isEmpty,
                  let kind = server.imageKind(for: matchSource),
                  let startIndex = EPUBImageCatalog.initialIndex(
                      in: entries, chapterIndex: chapter, kind: kind, occurrenceInChapter: occurrence
                  ) else { return }
            zoom?.entries = entries
            zoom?.initialIndex = startIndex
            zoom?.currentIndex = startIndex
            if let currentPhase = zoom?.phase {
                zoom?.phases[startIndex] = currentPhase
            }
            loadGalleryWindow(around: startIndex, id: id, server: server)
        }
    }

    func selectZoomImage(at index: Int) {
        guard let zoom, let server = book?.server, zoom.entries.indices.contains(index),
              zoom.currentIndex != index else { return }
        self.zoom?.currentIndex = index
        loadGalleryWindow(around: index, id: zoom.id, server: server)
    }

    private func loadGalleryWindow(around center: Int, id: UUID, server: EPUBContentServer) {
        guard let zoom, zoom.id == id, !zoom.entries.isEmpty else { return }
        let keepLower = max(0, center - 2)
        let keepUpper = min(zoom.entries.count - 1, center + 2)
        let keepRange = keepLower...keepUpper

        for (index, task) in zoomPageTasks where !keepRange.contains(index) {
            task.cancel()
            zoomPageTasks.removeValue(forKey: index)
        }
        for index in Array(zoom.phases.keys) where !keepRange.contains(index) {
            if case let .vector(vector) = self.zoom?.phases.removeValue(forKey: index) {
                server.releaseVector(vector.url)
            }
        }

        let order = [center, center + 1, center - 1].filter { zoom.entries.indices.contains($0) }
        for index in order {
            if let existing = self.zoom?.phases[index] {
                switch existing {
                case .ready, .vector, .failed: continue
                case .loading: break
                }
            }
            if zoomPageTasks[index] != nil { continue }
            if index == zoom.initialIndex, zoomTask != nil { continue }
            let entry = zoom.entries[index]
            self.zoom?.phases[index] = .loading
            let spec = zoomDecodeSpec
            zoomPageTasks[index] = Task {
                let phase = await Self.decodeZoomPhase(
                    entry: entry, server: server, maxPixelSize: spec.maxPixelSize, scale: spec.scale
                )
                guard !Task.isCancelled, self.zoom?.id == id else {
                    if case let .vector(vector) = phase { server.releaseVector(vector.url) }
                    return
                }
                self.zoomPageTasks.removeValue(forKey: index)
                self.zoom?.phases[index] = phase
            }
        }
    }

    private static func decodeZoomPhase(
        source: String, server: EPUBContentServer, maxPixelSize: Int, scale: CGFloat
    ) async -> EPUBZoomItem.Phase {
        await decodeZoomOutcome(server: server) {
            try await server.withImageBytes(for: source) { bytes in
                try Self.decodeImageBytes(bytes, maxPixelSize: maxPixelSize, scale: scale)
            }
        }
    }

    private static func decodeZoomPhase(
        entry: EPUBImageEntry, server: EPUBContentServer, maxPixelSize: Int, scale: CGFloat
    ) async -> EPUBZoomItem.Phase {
        await decodeZoomOutcome(server: server) {
            try await server.withImageBytes(for: entry) { bytes in
                try Self.decodeImageBytes(bytes, maxPixelSize: maxPixelSize, scale: scale)
            }
        }
    }

    private nonisolated static func decodeImageBytes(
        _ bytes: EPUBImageBytes, maxPixelSize: Int, scale: CGFloat
    ) throws -> EPUBZoomOutcome {
        switch bytes {
        case let .vector(url):
            return .vector(url)
        case let .raster(data):
            try Task.checkCancellation()
            guard let image = EPUBImageDecoder.downsample(data, maxPixelSize: maxPixelSize, scale: scale) else {
                return .undecodable
            }
            return .image(EPUBDecodedImage(image: image))
        }
    }

    private static func decodeZoomOutcome(
        server: EPUBContentServer, _ load: @escaping @Sendable () async throws -> EPUBZoomOutcome
    ) async -> EPUBZoomItem.Phase {
        let worker = Task.detached(priority: .userInitiated, operation: load)
        do {
            let outcome = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            switch outcome {
            case let .image(decoded): return .ready(decoded.image)
            case let .vector(url): return .vector(EPUBVectorImage(url: url, server: server))
            case .undecodable: return .failed(String(localized: "그림을 표시할 수 없어요. 지원하지 않는 형식이거나 그림 파일이 손상되었어요."))
            }
        } catch {
            return .failed(String(localized: "그림을 불러오지 못했어요."))
        }
    }

    func showVector(markup: String) {
        guard canNavigate, let server = book?.server, zoom == nil else { return }
        do {
            let url = try server.stageVector(Data(markup.utf8))
            zoom = EPUBZoomItem(phase: .vector(EPUBVectorImage(url: url, server: server)))
        } catch {
            zoom = EPUBZoomItem(phase: .failed(String(localized: "그림이 너무 커서 크게 볼 수 없어요.")))
        }
    }

    func dismissZoom(
        exitBehavior: ViewerSettings.ReaderBehavior.ImageGalleryExitBehavior = .stayAtOriginal
    ) {
        let destination: (chapterIndex: Int, target: EPUBScrollTarget)?
        if exitBehavior == .moveToLastViewed, let zoom, zoom.currentIndex != zoom.initialIndex,
           let entry = zoom.currentEntry, let target = book?.server.scrollTarget(for: entry) {
            destination = (entry.chapterIndex, target)
        } else {
            destination = nil
        }

        zoomTask?.cancel()
        zoomTask = nil
        zoomCatalogTask?.cancel()
        zoomCatalogTask = nil
        for task in zoomPageTasks.values { task.cancel() }
        zoomPageTasks.removeAll()
        if let zoom {
            var released: Set<URL> = []
            if case let .vector(vector) = zoom.phase, released.insert(vector.url).inserted {
                vector.server.releaseVector(vector.url)
            }
            for phase in zoom.phases.values {
                if case let .vector(vector) = phase, released.insert(vector.url).inserted {
                    vector.server.releaseVector(vector.url)
                }
            }
        }
        zoom = nil

        if let destination, canNavigate {
            noteJump()
            go(chapter: destination.chapterIndex, target: destination.target)
        }
    }

    func didReceiveMemoryWarning() {
        cancelPrefetch()
        book?.server.purge()
        if showsRawMarkdown { setShowsRawMarkdown(false) }
        if case .loading = zoom?.phase { dismissZoom() }
        cacheGeneration += 1
    }

    func close(afterSavingPosition: Bool = false) {
        stopAutoScroll()
        clearRSVP()
        speech.stop()
        leaveRawMarkdown()
        guard active else { return }
        let sampling = afterSavingPosition ? nil : finalPositionSample()
        var finalLocation: Task<EPUBLocation?, Never>?
        if let sampling, let token = confirmedToken {
            let chapter = location.chapterIndex
            finalLocation = Task {
                guard let sample = await sampling.value, sample.token == token else { return nil }
                return EPUBLocation(chapterIndex: chapter, chapterProgress: sample.progress)
            }
        }
        if afterSavingPosition {
            session.close()
        } else {
            session.closeChapterReader(finalLocation: finalLocation, chapterCount: book?.chapterCount ?? 0)
        }
        positionSampler = nil
        pageTurner = nil
        flowSettler = nil
        finalSample = nil
        outgoingSample = nil
        confirmedToken = nil
        active = false
        openTask?.cancel()
        openTask = nil
        cancelPrefetch()
        clearSearch()
        cancelFootnoteLookup()
        activeFootnote = nil
        linkTask?.cancel()
        linkTask = nil
        dismissZoom()
        book?.server.purge()
        book = nil
        display = nil
        pendingSeek = nil
        pageLayoutKey = nil
        measuredChapterPages.removeAll()
        readingPace = ReadingPaceEstimator(unit: .pages)
        resetReadingPaceSample()
        cacheGeneration += 1
    }

    private func request(_ chapter: Int, _ target: EPUBScrollTarget, recoveringProcess: Bool = false, preservingSpeech: Bool = false) {
        cancelFootnoteLookup()
        resetReadingPaceSample()
        if !recoveringProcess { processRetries = 0 }
        pendingSeek = nil
        finishWaiter(&manualMoveWaiter, token: display?.token ?? -1, ok: false)
        manualMoveToken = nil
        manualMoveAckedToken = nil
        manualMovePositionedToken = nil
        if !preservingSpeech {
            speech.stop()
            autoScroll.stop()
            cancelAutoScrollDwell()
        }
        if let outgoing = display {
            if outgoing.chapterIndex != chapter {
                session.flushProgress()
                navigationStep = chapter >= outgoing.chapterIndex ? 1 : -1
            }
            captureOutgoingViewport(outgoing)
        }
        requestToken += 1
        textFallbackOffered = false
        let chapterChanged = display?.chapterIndex != chapter || display?.mode != renderMode
        if chapterChanged {
            cancelPrefetch()
            displayConfirmed = false
            page = EPUBPageState()
        }
        if recoveringProcess || chapterChanged || chapterStatus != .shown {
            chapterStatus = .loading
        }
        display = EPUBDisplayRequest(token: requestToken, chapterIndex: chapter, mode: renderMode, target: target)
    }

    private func captureOutgoingViewport(_ outgoing: EPUBDisplayRequest) {
        guard outgoing.token == confirmedToken, let sampling = positionSampler?() ?? finalSample else { return }
        outgoingSample = sampling
        Task { [weak self] in
            let sample = await sampling.value
            guard let self, canNavigate, confirmedToken == outgoing.token, let book else { return }
            guard let sample, sample.token == outgoing.token else { return }
            let position = EPUBLocation(chapterIndex: outgoing.chapterIndex, chapterProgress: sample.progress)
            recordPosition(position, text: sample.text, chapterCount: book.chapterCount)
            session.flushProgress()
        }
    }

    private func adjacentChapter(step: Int) -> Int? {
        guard canNavigate, let current = shownChapter else { return nil }
        return adjacentChapter(from: current, step: step)
    }

    private func adjacentChapter(from current: Int, step: Int) -> Int? {
        guard let book else { return nil }
        var index = current + step
        while book.linear.indices.contains(index) {
            if book.linear[index] { return index }
            index += step
        }
        let neighbour = current + step
        return !book.linear.contains(true) && book.linear.indices.contains(neighbour) ? neighbour : nil
    }

    func powerPolicyDidChange() {
        if ReaderPowerPolicy.shared.critical { stopAutoScroll() }
        if ReaderPowerPolicy.shared.reduced {
            cancelPrefetch()
        } else if chapterStatus == .shown {
            schedulePrefetch()
        }
    }

    private func schedulePrefetch() {
        guard !ReaderPowerPolicy.shared.reduced else { return }
        guard canNavigate, let book, let display else {
            cancelPrefetch()
            return
        }
        let current = display.chapterIndex
        let mode = display.mode
        let primaryStep = navigationStep >= 0 ? 1 : -1
        let firstPrimary = adjacentChapter(from: current, step: primaryStep)
        let firstSecondary = adjacentChapter(from: current, step: -primaryStep)
        let secondPrimary = firstPrimary.flatMap { adjacentChapter(from: $0, step: primaryStep) }
        var candidates: [Int] = []
        for candidate in [firstPrimary, firstSecondary, secondPrimary] {
            if let candidate, candidate != current, !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        let plan = EPUBPrefetchPlan(mode: mode, chapters: candidates)
        if prefetchPlan == plan { return }
        cancelPrefetch()
        prefetchPlan = plan
        guard !candidates.isEmpty else { return }
        let server = book.server
        prefetchID += 1
        let id = prefetchID
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            await server.prefetch(chapters: candidates, mode: mode)
            await self?.prefetchDidFinish(id)
        }
    }

    private func prefetchDidFinish(_ id: Int) {
        if id == prefetchID { prefetchTask = nil }
    }

    private func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchPlan = nil
        prefetchID += 1
    }

    private func open() {
        openTask?.cancel()
        isLoading = true
        loadError = nil
        openTask = Task {
            do {
                let latest = try await session.latestSelection()
                let opened = try await Self.openBook(latest)
                try Task.checkCancellation()
                try await session.markOpened(fileSize: opened.fileSize)
                try Task.checkCancellation()
                let restored = session.restoredLocation(chapterCount: opened.chapterCount)
                book = opened
                location = restored
                displayConfirmed = false
                request(restored.chapterIndex, .progress(restored.chapterProgress))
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

    private nonisolated static func openBook(_ selection: ReadingSelection) async throws -> EPUBOpenedBook {
        let worker = Task.detached(priority: .userInitiated) { () async throws -> EPUBOpenedBook in
            try Task.checkCancellation()
            defer { withExtendedLifetime(selection.fileAccess) {} }
            let file = try PageReaderFile.locate(selection)
            let book = selection.book
            if book.format == .html {
                guard file.size <= HTMLDocumentLimits.maxBytes else { throw FileImportError.htmlTooLarge }
                let document = HTMLBookDocument(
                    fileURL: file.url, encodingOverride: book.preferredEncodingID.flatMap(TextEncodingKind.init(rawValue:))
                )
                _ = try await document.markup()
                let server = EPUBContentServer(
                    content: .html(document), chapterPaths: [HTMLBookDocument.documentPath],
                    chapterTitles: [book.title], language: nil
                )
                let row = EPUBTOCRow(id: 0, title: book.title, depth: 0, chapterIndex: 0, fragment: nil)
                return EPUBOpenedBook(server: server, linear: [true], toc: [row], fileSize: file.size)
            }
            let package: EPUBPackage
            if book.format.convertsToEPUB {
                package = try await ConvertedBookStore.open(for: file.url, size: file.size, book: book)
            } else {
                do {
                    package = try EPUBParser.open(fileURL: file.url)
                } catch {
                    throw FileImportError.epubError(for: error)
                }
            }
            try Task.checkCancellation()
            return Self.opened(package, fileSize: file.size)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private nonisolated static func opened(_ package: EPUBPackage, fileSize: UInt64) -> EPUBOpenedBook {
        let chapterCount = package.chapters.count
        var tocTitles: [Int: String] = [:]
        tocTitles.reserveCapacity(min(chapterCount, package.toc.count))
        var rows: [EPUBTOCRow] = []
        rows.reserveCapacity(package.toc.count)
        for (offset, entry) in package.toc.enumerated() {
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if let chapter = entry.chapterIndex, !title.isEmpty, tocTitles[chapter] == nil { tocTitles[chapter] = title }
            rows.append(EPUBTOCRow(
                id: offset, title: title.isEmpty ? String(localized: "제목 없음") : title, depth: max(entry.depth, 0),
                chapterIndex: entry.chapterIndex.flatMap { package.chapters.indices.contains($0) ? $0 : nil },
                fragment: entry.fragment.flatMap { $0.isEmpty ? nil : $0 }
            ))
        }
        var titles: [String] = []
        titles.reserveCapacity(chapterCount)
        var chapterPaths: [String] = []
        chapterPaths.reserveCapacity(chapterCount)
        var linear: [Bool] = []
        linear.reserveCapacity(chapterCount)
        var chapterSizes: [UInt64] = []
        chapterSizes.reserveCapacity(chapterCount)
        for chapter in package.chapters {
            chapterPaths.append(chapter.path)
            linear.append(chapter.isLinear)
            chapterSizes.append(max(1, package.declaredSize(atPath: chapter.path) ?? 4096))
            if let title = chapter.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                titles.append(title)
            } else {
                titles.append(tocTitles[chapter.index] ?? String(localized: "\(chapter.index + 1)번째 장"))
            }
        }
        if rows.isEmpty {
            let hasLinear = linear.contains(true)
            rows.reserveCapacity(chapterCount)
            for chapter in package.chapters where !hasLinear || chapter.isLinear {
                rows.append(EPUBTOCRow(id: chapter.index, title: titles[chapter.index], depth: 0, chapterIndex: chapter.index, fragment: nil))
            }
        }
        let server = EPUBContentServer(
            content: .epub(package), chapterPaths: chapterPaths, chapterTitles: titles,
            language: package.metadata.language
        )
        return EPUBOpenedBook(
            server: server, linear: linear, toc: rows, fileSize: fileSize, chapterSizes: chapterSizes,
            prePaginated: Set(package.chapters.filter(\.isPrePaginated).map(\.index))
        )
    }
}

extension EPUBViewerViewModel {
    func translationParagraphs(maxCharacters: Int) async -> [String] {
        guard canNavigate, let book, let chapter = shownChapter else { return [] }
        let content = book.server.content
        let progress = chapterProgress
        return await Task.detached(priority: .userInitiated) {
            let paragraphs: [String]
            switch content {
            case let .epub(package):
                paragraphs = (try? EPUBTextAnchors.extract(fromMarkup: [UInt8](package.chapterData(at: chapter))).paragraphs) ?? []
            case let .html(document):
                guard let markup = try? await document.markup() else { return [] }
                paragraphs = (try? EPUBTextAnchors.extract(fromMarkup: Array(markup.utf8)).paragraphs) ?? []
            }
            return Self.translationSlice(of: paragraphs, from: progress, maxCharacters: maxCharacters)
        }.value
    }

    private nonisolated static func translationSlice(of paragraphs: [String], from progress: Double, maxCharacters: Int) -> [String] {
        let lengths = paragraphs.map(\.count)
        let position = Double(lengths.reduce(0, +)) * min(max(progress.isFinite ? progress : 0, 0), 1)
        var seen = 0
        var first = 0
        for (index, length) in lengths.enumerated() {
            if Double(seen + length) > position {
                first = index
                break
            }
            seen += length
            first = index
        }
        var result: [String] = []
        var total = 0
        for paragraph in paragraphs[first...] where total < maxCharacters {
            result.append(paragraph)
            total += paragraph.count
        }
        return result
    }
}
