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

/// Where a chapter should be scrolled once it is shown.
enum EPUBScrollTarget: Equatable, Sendable {
    case progress(Double)
    case fragment(String)
    /// A search hit: the `occurrence`-th match of `query` in the chapter (0-based). `expectedCount`
    /// is how many matches the search found in the chapter, nil when its results were cut off.
    case text(query: String, occurrence: Int, expectedCount: Int?)
    case annotation(start: Int, end: Int, quote: String, context: EPUBQuoteContext?)
}

/// A chapter the web view should show. The token makes every request distinct, and the web
/// view's reports carry it back so answers for a replaced request are dropped.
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

/// An SVG the zoom view's own isolated web view loads through the book's scheme handler.
struct EPUBVectorImage {
    let url: URL
    let server: EPUBContentServer
}

/// The shown chapter's page as laid out by the web view; `count` is 0 while the chapter scrolls.
/// Pages are columns: a two-page spread shows `perScreen` = 2 of them, from `index`.
struct EPUBPageState: Equatable {
    var index = 0
    var count = 0
    var perScreen = 1

    /// Whether the screen shows page `page`.
    func shows(_ page: Int) -> Bool { page >= index && page < index + max(1, perScreen) }

    /// Whether the screen shows the chapter's last page.
    var showsLastPage: Bool { count > 0 && shows(count - 1) }
}

/// The shown document's scroll position, read from the web view on demand.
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
}

/// Identifies the WebView viewport geometry and styling that chapter page counts were measured under.
struct EPUBPageLayoutKey: Equatable, Sendable {
    let width: Int
    let height: Int
    let css: String
    let customFontFamily: String?
    let paged: Bool
    let horizontalMargin: Double
    let verticalMargin: Double
    let renderMode: EPUBRenderMode
    /// The viewer shows two-page spreads (narrower columns), whatever one chapter's content does.
    let spread: Bool
}

/// What an open needs from the library file, built off the main actor.
struct EPUBOpenedBook: Sendable {
    let server: EPUBContentServer
    /// Spine `linear` flags; previous/next chapter skips auxiliary (non-linear) items.
    let linear: [Bool]
    let toc: [EPUBTOCRow]
    let fileSize: UInt64
    /// Uncompressed byte size of each spine chapter (from ZIP central directory or HTML file size).
    let chapterSizes: [UInt64]
    /// Prefix sums of `chapterSizes` (`count == chapterSizes.count + 1`).
    let chapterByteOffsets: [UInt64]
    let totalChapterBytes: UInt64
    /// Ascending chapters the quick-navigation buttons stop at: the linear chapters (every chapter
    /// when none is linear) and every chapter the table of contents points into.
    let sectionStarts: [Int]
    /// Chapters the package lays out as fixed pages (`EPUBChapter.isPrePaginated`).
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

/// Where a quick-navigation button goes: a chapter start, or a saved bookmark.
struct EPUBQuickJump: Equatable {
    let location: EPUBLocation
    let bookmark: Bookmark?
}

extension EPUBLocation {
    /// The inverse of `bookFraction(chapterCount:)`: the chapter a whole-book fraction falls in and
    /// the progress within it.
    init(bookFraction: Double, chapterCount: Int) {
        guard chapterCount > 0, bookFraction.isFinite else {
            self.init(chapterIndex: 0, chapterProgress: 0)
            return
        }
        var scaled = min(max(bookFraction, 0), 1) * Double(chapterCount)
        // `k / n * n` can land a hair below `k`; an exact chapter boundary is that chapter's start.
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

/// Decoded on a background task and only read on the main actor afterwards.
private struct EPUBDecodedImage: @unchecked Sendable {
    let image: UIImage
}

private enum EPUBZoomOutcome: Sendable {
    case image(EPUBDecodedImage)
    case vector(URL)
    case undecodable
}

/// The single state owner of the EPUB/HTML viewer. Chapters are loaded one at a time by the
/// web view through `EPUBContentServer`; this model decides what is shown and records where.
@MainActor
@Observable
final class EPUBViewerViewModel {
    let session: PageReaderSession
    private(set) var book: EPUBOpenedBook?
    private(set) var isLoading = true
    private(set) var loadError: String?
    private(set) var display: EPUBDisplayRequest?
    private(set) var chapterStatus: EPUBChapterStatus = .loading
    /// The reading position as last reported by the web view.
    private(set) var location = EPUBLocation(chapterIndex: 0, chapterProgress: 0)
    private(set) var renderMode: EPUBRenderMode = .richWithImages
    /// Bumped when caches must be dropped; the web view purges its memory cache in response.
    private(set) var cacheGeneration = 0
    private(set) var searchQuery = ""
    private(set) var searchGroups: [EPUBSearchGroup] = []
    private(set) var isSearching = false
    private(set) var searchMessage: String?
    private(set) var zoom: EPUBZoomItem?
    /// Simplified text can still be read after rich chapter rendering fails.
    private(set) var textFallbackOffered = false
    private(set) var showsRawMarkdown = false
    private(set) var rawMarkdownSource: String?
    private(set) var isLoadingRawMarkdown = false
    private(set) var rawMarkdownError: String?
    private(set) var page = EPUBPageState()
    /// A slider seek inside the shown chapter made while it still loads; applied once its script is ready.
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
    /// The newest `moveToken` the script posted for the shown display.
    @ObservationIgnored private var manualMoveToken: Int?
    @ObservationIgnored private var manualMoveAckedToken: Int?
    @ObservationIgnored private var manualMovePositionedToken: Int?
    /// The chapter auto-scroll finished and carries over from while the next one loads.
    private var autoScrollCarryFrom: Int?
    /// A retry, then a dwell, on a chapter with nothing (yet) to scroll before moving on.
    private var autoScrollDwell: Task<Void, Never>?
    @ObservationIgnored private var autoScrollDwellInterrupted = false
    @ObservationIgnored private var autoScrollSuspended = false
    private var isPagedMode: Bool { pageLayoutKey?.paged != false }
    var hasAutoScroll: Bool { autoScroll.isActive || autoScrollCarryFrom != nil || autoScrollDwell != nil }
    /// The bars stay hidden while auto-scroll runs or hands over between chapters; a carry over a
    /// chapter that is shown or failed without resuming never hides them. They stay visible during
    /// a short-chapter dwell, when the floating control bar is not shown, so a stop control remains.
    var hidesChromeForAutoScroll: Bool {
        autoScroll.isActive || (autoScrollCarryFrom != nil && chapterStatus == .loading)
    }
    var canAutoScroll: Bool {
        canNavigate && chapterStatus == .shown && !isPagedMode && autoScroll.isAttached
    }

    /// Installed by the web view: starts reading the shown document's scroll position at once
    /// (so it still reaches a web view being torn down) and answers within a short bound.
    @ObservationIgnored var positionSampler: (@MainActor () -> Task<EPUBPositionSample?, Never>?)?
    /// Installed by the web view: turns one page in the shown chapter; false when it cannot yet.
    @ObservationIgnored var pageTurner: (@MainActor (Int) -> Bool)?
    @ObservationIgnored private var finalSample: Task<EPUBPositionSample?, Never>?
    @ObservationIgnored private var outgoingSample: Task<EPUBPositionSample?, Never>?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var rawMarkdownTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var zoomTask: Task<Void, Never>?
    @ObservationIgnored private var linkTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    /// What `prefetchTask` prepares or has prepared; nil once a prefetch is cancelled.
    @ObservationIgnored private var prefetchPlan: EPUBPrefetchPlan?
    /// Identifies the latest prefetch, so an older one finishing cannot clear its replacement.
    @ObservationIgnored private var prefetchID = 0
    @ObservationIgnored private var navigationStep = 1
    @ObservationIgnored private var requestToken = 0
    @ObservationIgnored private var searchToken = 0
    @ObservationIgnored private var displayConfirmed = false
    /// The display request whose jump the web view confirmed; positions of any other are not saved.
    @ObservationIgnored private var confirmedToken: Int?
    @ObservationIgnored private var missedNoticeToken: Int?
    @ObservationIgnored private var visibleText = ""
    @ObservationIgnored private var processRetries = 0
    @ObservationIgnored private var pageLayoutKey: EPUBPageLayoutKey?
    @ObservationIgnored private var measuredChapterPages: [Int: Int] = [:]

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

    /// Position within the shown chapter: the laid-out page when paged (a one-page chapter is at 0),
    /// otherwise the last reported scroll; a chapter still loading counts from the progress it was
    /// requested (or a queued slider seek) at. Unpacked, so the last page reads as exactly 1.
    var chapterProgress: Double {
        if let pendingSeek, pendingSeek.chapterIndex == shownChapter { return pendingSeek.chapterProgress }
        if page.count > 0 {
            // As the app script reports it: a single screen is the chapter's start, otherwise
            // the last screen is its end.
            if page.count <= page.perScreen { return 0 }
            return page.showsLastPage ? 1 : Double(page.index) / Double(page.count - 1)
        }
        if location.chapterIndex == shownChapter { return location.chapterProgress }
        if case let .progress(requested)? = display?.target, requested.isFinite { return min(max(requested, 0), 1) }
        return 0
    }

    /// Whole-book position for the progress label and the book slider. Computed directly rather
    /// than through `EPUBLocation`, whose packing (for persistence) stops just short of a chapter's end.
    var bookFraction: Double {
        guard let book, let chapter = shownChapter, book.chapterCount > 0 else { return 0 }
        return min(max((Double(chapter) + chapterProgress) / Double(book.chapterCount), 0), 1)
    }

    var previousChapter: Int? { adjacentChapter(step: -1) }
    var nextChapter: Int? { adjacentChapter(step: 1) }

    /// The page of the shown chapter a progress lands on, as the app script turns progress into a
    /// page; nil while the chapter scrolls.
    func expectedPage(forChapterProgress progress: Double) -> Int? {
        guard page.count > 0 else { return nil }
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        return min(Int((clamped * Double(page.count - 1)).rounded()), page.count - 1)
    }

    /// Whole-book page position (`index` and `count` across all chapters) in paged mode; nil while scrolling.
    var bookPage: EPUBPageState? {
        guard let chapter = shownChapter else { return nil }
        if page.count > 0 {
            return resolveBookPage(chapter: chapter, localPageIndex: page.index, chapterProgress: chapterProgress)
        }
        guard pageLayoutKey?.paged == true, !measuredChapterPages.isEmpty else { return nil }
        return resolveBookPage(chapter: chapter, localPageIndex: nil, chapterProgress: chapterProgress)
    }

    /// Estimates the whole-book page position for any chapter and chapter progress (e.g. while scrubbing).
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

    /// Whether `point` is before (-1), at (0) or after (1) the reading position. In paged mode a point
    /// on the shown page counts as here; while scrolling, one within `tolerance` of chapter progress.
    private func order(of point: EPUBLocation, tolerance: Double) -> Int {
        guard let chapter = shownChapter else { return 0 }
        if point.chapterIndex != chapter { return point.chapterIndex < chapter ? -1 : 1 }
        if let target = expectedPage(forChapterProgress: point.chapterProgress) {
            return page.shows(target) ? 0 : (target < page.index ? -1 : 1)
        }
        let delta = point.chapterProgress - chapterProgress
        return abs(delta) < tolerance ? 0 : (delta < 0 ? -1 : 1)
    }

    /// Where the reader was before the last jump (contents, search, bookmark, slider, link), for the
    /// bar's return button.
    private(set) var jumpReturn = ReaderJumpReturn<EPUBLocation>()

    var jumpReturnDirection: ReaderJumpDirection? {
        canNavigate && jumpReturn.isAvailable ? jumpReturn.direction : nil
    }

    /// Goes back to where the reader was before the last jump, or forward again after going back.
    func returnFromJump() {
        guard canNavigate, displayConfirmed, let target = jumpReturn.take(current: location) else { return }
        go(to: target)
    }

    /// Keeps the reading place on screen for the return button, before a jump the reader chose.
    private func noteJump() {
        guard canNavigate, displayConfirmed else { return }
        jumpReturn.willJump(from: location, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Moves to a whole-book fraction from the book slider; inside the shown chapter this only
    /// scrolls (or turns pages) without reloading it. A release on the shown page (or the exact
    /// scroll position) does nothing; a seek inside a chapter still loading waits for it to show.
    func go(toBookFraction fraction: Double) {
        guard canNavigate, let book else { return }
        let target = EPUBLocation(bookFraction: fraction, chapterCount: book.chapterCount)
        if target.chapterIndex == shownChapter, chapterStatus == .loading {
            noteJump()
            pendingSeek = target
            return
        }
        // Packing quantizes progress to millionths, so anything closer is the same position.
        guard order(of: target, tolerance: 1e-6) != 0 || chapterStatus != .shown else { return }
        noteJump()
        go(chapter: target.chapterIndex, target: .progress(target.chapterProgress))
    }

    /// A VoiceOver adjustment of the book slider: one page in paged mode, one screen while scrolling,
    /// crossing chapter edges as page turns do.
    func adjustPosition(_ step: Int) {
        turnPage(step)
    }

    /// The nearest chapter start or saved bookmark before (`step` < 0) or after the reading position.
    func quickJump(step: Int, bookmarks: [Bookmark]) -> EPUBQuickJump? {
        guard canNavigate, let book, shownChapter != nil else { return nil }
        let direction = step < 0 ? -1 : 1
        var best: EPUBQuickJump?
        func consider(_ candidate: EPUBQuickJump) {
            // A point a jump just landed on reads slightly off once measured, so scrolling keeps a margin.
            guard order(of: candidate.location, tolerance: 0.001) == direction else { return }
            guard let current = best else { best = candidate; return }
            let closer = direction < 0
                ? candidate.location.packed > current.location.packed
                : candidate.location.packed < current.location.packed
            // At the same place a bookmark wins, so the hint names what the reader saved.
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

    // MARK: Navigation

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
        // Keep the bridge's snapshot alive until the reveal below; the Task's defer clears it.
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
            // WebKit may not have updated its content size yet when the chapter reports ready.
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
            // Nothing to scroll (the chapter fits the screen): show it as long as one screen would take.
            let height = Double(pageLayoutKey?.height ?? 0)
            let seconds = (height > 0 ? height : 600) / max(autoScroll.pointsPerSecond, 1)
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            autoScrollDwell = nil
            advanceAutoScroll(from: chapter)
        }
        return true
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

    /// A tap or drag while auto-scroll dwells on a chapter that fits the screen ends auto-scroll.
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
            // The dwell starts over once the obstruction is gone.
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

    /// Continues auto-scroll carried over from the previous chapter. A suspension, or a chapter
    /// still loading, keeps the carry for later (unsuspending or the ready report); any other
    /// reason it cannot continue ends it.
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
        // The main-queue policy observer may not have picked up the transition yet.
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

    /// A highlight or note chosen from the list, remembered for the return button.
    func jump(to annotation: BookAnnotation) {
        noteJump()
        go(to: annotation)
    }

    func go(to annotation: BookAnnotation) {
        guard case let .epubChapter(chapter, start, end, context) = annotation.anchor else { return }
        if showsRawMarkdown { leaveRawMarkdown() }
        go(chapter: chapter, target: .annotation(start: start, end: end, quote: annotation.selectedText, context: context))
    }

    /// Crossing a chapter edge while turning pages: forward opens the next chapter at its first
    /// page, backward opens the previous one at its last page.
    ///
    /// While a chapter is still loading the turn is taken and dropped: `nextChapter` and
    /// `previousChapter` count from the chapter being loaded, so a second quick press (or a tap
    /// before a reopened book shows its saved page) would skip a whole chapter and then save that
    /// place as the reading position.
    @discardableResult
    func turnChapter(_ step: Int) -> Bool {
        guard canNavigate else { return false }
        if chapterStatus == .loading { return true }
        guard let chapter = step < 0 ? previousChapter : nextChapter else { return false }
        if speech.isActive, speech.allowsManualPageTurn {
            restartSpeechOnChapter(chapter, progress: step < 0 ? 1 : 0)
        } else {
            go(chapter: chapter, target: .progress(step < 0 ? 1 : 0))
        }
        return true
    }

    /// One page (or screen) in `step`'s direction; the web view crosses chapter edges itself.
    /// Before its script is ready (shown without a bridge report, or failed), the turn moves a whole
    /// chapter; while the chapter is still loading it does nothing (`turnChapter`).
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
            title: selection.book.title, language: book.server.language,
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
        // One cursor for both directions: the chapter last handed out and the offset its segment starts at.
        var next: Int? = chapter
        var current: Int?
        var currentStart = 0
        // After going back over the start of `current`'s own text, forward resumes `current` here.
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
            // Speech that started below the chapter's top first goes back over the chapter's own earlier text.
            if currentStart > 0 {
                let cut = currentStart
                let segment = try await load(index: index, fromViewport: false, progress: 0, from: 0, upTo: cut)
                resumeAt = cut
                return segment
            }
            guard let previous = adjacentChapter(from: index, step: -1) else { return nil }
            // Speech lands on the previous chapter's last paragraph, so open it at its end.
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

    // The waiter is assigned directly (not passed inout across `await`) so finishWaiter sees it while suspended.
    // Settling waits for the reader's finger to lift, so the bound allows a long, slow drag.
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

    /// An explicit retry or mode change starts a fresh recovery budget.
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

    /// Switching between the book's own markup and text only keeps the chapter and position.
    func setRenderMode(_ mode: EPUBRenderMode) {
        guard mode != renderMode else { return }
        renderMode = mode
        reloadChapter()
    }

    /// A link the reader tapped; only links to a chapter of this book move the reader.
    /// `chapter` is the spine item whose document holds the link; a link to its own file stays in it.
    func followLink(_ url: URL, from chapter: Int?) {
        guard canNavigate, let server = book?.server else { return }
        guard url.scheme?.lowercased() == EPUBContentServer.scheme else {
            session.notice = String(localized: "책 밖의 주소로 연결되는 링크는 열지 않아요.")
            return
        }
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

    // MARK: Web view reports

    /// The app script posts one move per gesture (`moveToken` increases per document) and keeps it
    /// open until the gesture settles, so speech restarts once per gesture.
    func didMoveManually(token: Int, moveToken: Int) {
        guard canNavigate, display?.token == token else { return }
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

    /// An acknowledgment that arrives after a newer move was posted is for a move the script no
    /// longer holds open, so it neither counts for the newer one nor clears its waiter.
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

    /// The script saw no scrolling (and no finger down) for a moment after the move: speech may
    /// restart from the viewport now.
    func didSettleManualMove(token: Int, moveToken: Int) {
        guard canNavigate, display?.token == token, moveToken == manualMoveToken else { return }
        manualMovePositionedToken = token
        if manualMoveAckedToken == token {
            finishWaiter(&manualMoveWaiter, token: token, ok: true)
        }
    }

    /// A position measured by the web view. `ready` marks the arrival of a request: only after
    /// that (and for scrolling after it) is the position saved, so a jump that never lands, or a
    /// scroll reported before it lands, saves nothing. `missed` means a passage was not found.
    /// While scrolling, the end is a progress near 1; a `paged` chapter's end is `didShowLastPage`.
    func didReport(
        token: Int, progress: Double, text: String, ready: Bool, missed: Bool = false, paged: Bool = false
    ) {
        guard canNavigate, let book, let display, display.token == token else { return }
        session.library.readerCompletesAtShownEnd(paged, for: session.bookID)
        if ready {
            outgoingSample = nil
            confirmedToken = token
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
        // The script is ready now (the web view marks it before reporting), so the seek moves in place.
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

    func didReportPages(token: Int, index: Int, count: Int, perScreen: Int = 1, layoutKey: EPUBPageLayoutKey? = nil) {
        guard canNavigate, let display, display.token == token else { return }
        if let layoutKey, pageLayoutKey != layoutKey {
            pageLayoutKey = layoutKey
            measuredChapterPages.removeAll()
        }
        let total = max(count, 0)
        if total > 0 {
            measuredChapterPages[display.chapterIndex] = total
        } else if layoutKey?.paged == false {
            measuredChapterPages.removeAll()
        }
        if isPagedMode {
            stopAutoScroll()
        }
        let next = EPUBPageState(
            index: total == 0 ? 0 : min(max(index, 0), total - 1), count: total, perScreen: max(1, perScreen)
        )
        if page != next { page = next }
        // On the last screen or the one before it.
        if total > 1, next.index + 2 * next.perScreen >= total, prefetchTask == nil {
            schedulePrefetch()
        }
    }

    /// The settled layout of a paged chapter shows its last page: in the final chapter, the book
    /// is finished and the next book is offered.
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

    /// The web view could not install its content blocking rules, so it does not load the book's
    /// own markup; text only, which shows no book markup, remains available.
    func contentRulesUnavailable(token: Int) {
        guard canNavigate, display?.token == token else { return }
        finishSpeechDisplay(token, ready: false)
        stopAutoScroll()
        textFallbackOffered = true
        chapterStatus = .failed(
            String(localized: "책을 안전하게 표시하는 보호 규칙을 준비하지 못해 원래 서식과 그림을 보여 드릴 수 없어요. 다시 시도하거나 글자만 보기로 읽어 주세요.")
        )
    }

    /// The document finished loading without a bridge report; it is shown, but its position stays
    /// unconfirmed, and auto-scroll carried over to it cannot resume without that report.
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
        // Only archive and package errors have a specific explanation; anything else is a plain failure.
        let mapped = error.flatMap { cause -> Error? in
            cause is EPUBError || cause is ArchiveOpenError || cause is ArchiveReadError || cause is FileImportError
                ? FileImportError.epubError(for: cause) : nil
        }
        chapterStatus = .failed(
            (mapped as? FileImportError)?.errorDescription ?? String(localized: "이 장을 표시하지 못했어요. 다시 시도해 주세요.")
        )
    }

    // MARK: Bookmarks and progress

    func addBookmark() {
        guard canNavigate, chapterStatus == .shown, let display, location.chapterIndex == display.chapterIndex else { return }
        var preview = currentChapterTitle
        preview += " · " + location.chapterProgress.formatted(.percent.precision(.fractionLength(0)))
        let words = visibleText.split(whereSeparator: \.isWhitespace).prefix(24).joined(separator: " ")
        if !words.isEmpty { preview += " · " + String(words.prefix(80)) }
        session.addBookmark(location: location, preview: preview)
    }

    /// Saves what is known now, then samples the document (its last scroll may not have been
    /// reported yet) and saves again if the position moved.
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

    /// The web view is going away; its last position is read before its document is torn down.
    func webViewWillTearDown(_ sampling: Task<EPUBPositionSample?, Never>?) {
        positionSampler = nil
        pageTurner = nil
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

    // MARK: Search

    /// Searches the whole book off the main actor, a chapter at a time; a new query or closing
    /// the search sheet cancels the previous run.
    func search(_ query: String) {
        searchTask?.cancel()
        searchToken += 1
        let token = searchToken
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchQuery = trimmed
        searchGroups = []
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

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchToken += 1
        isSearching = false
    }

    func open(_ result: EPUBSearchResult) {
        // Only the last chapter's results can be cut off by the result limit.
        let truncated = searchGroups.reduce(0) { $0 + $1.results.count } >= EPUBSearchEngine.defaultMaxResults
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

    // MARK: Image zoom

    /// Reads a tapped image from the book and downsamples it for the zoom view.
    func showImage(source: String, maxPixelSize: Int, scale: CGFloat) {
        guard canNavigate, let server = book?.server, zoom == nil else { return }
        let item = EPUBZoomItem(phase: .loading)
        zoom = item
        let id = item.id
        let worker = Task.detached(priority: .userInitiated) { () throws -> EPUBZoomOutcome in
            try await server.withImageBytes(for: source) { bytes in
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
        }
        zoomTask?.cancel()
        zoomTask = Task {
            let phase: EPUBZoomItem.Phase
            do {
                let outcome = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                switch outcome {
                case let .image(decoded): phase = .ready(decoded.image)
                case let .vector(url): phase = .vector(EPUBVectorImage(url: url, server: server))
                case .undecodable: phase = .failed(String(localized: "그림을 표시할 수 없어요. 지원하지 않는 형식이거나 그림 파일이 손상되었어요."))
                }
            } catch {
                guard !(error is CancellationError) else { return }
                phase = .failed(String(localized: "그림을 불러오지 못했어요."))
            }
            guard !Task.isCancelled, zoom?.id == id else {
                if case let .vector(vector) = phase { server.releaseVector(vector.url) }
                return
            }
            zoom?.phase = phase
        }
    }

    /// An inline `<svg>` the reader tapped, serialized by the app script; shown in the isolated
    /// zoom web view from a staged copy.
    func showVector(markup: String) {
        guard canNavigate, let server = book?.server, zoom == nil else { return }
        do {
            let url = try server.stageVector(Data(markup.utf8))
            zoom = EPUBZoomItem(phase: .vector(EPUBVectorImage(url: url, server: server)))
        } catch {
            zoom = EPUBZoomItem(phase: .failed(String(localized: "그림이 너무 커서 크게 볼 수 없어요.")))
        }
    }

    func dismissZoom() {
        zoomTask?.cancel()
        zoomTask = nil
        if case let .vector(vector) = zoom?.phase { vector.server.releaseVector(vector.url) }
        zoom = nil
    }

    // MARK: Lifecycle

    /// Drops the decoded HTML document, a zoom image still being prepared, and the web view's
    /// memory cache; the shown chapter stays on screen.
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
        // Started before anything is torn down; the reserved last write waits for the answer.
        let sampling = afterSavingPosition ? nil : finalPositionSample()
        var finalLocation: Task<EPUBLocation?, Never>?
        if let sampling, let token = confirmedToken {
            let chapter = location.chapterIndex
            finalLocation = Task {
                guard let sample = await sampling.value, sample.token == token else { return nil }
                return EPUBLocation(chapterIndex: chapter, chapterProgress: sample.progress)
            }
        }
        // Reserves the book's last write now, before the reader is dismissed and the library
        // (or a reopen of this book) waits for pending writes.
        if afterSavingPosition {
            session.close()
        } else {
            session.closeChapterReader(finalLocation: finalLocation, chapterCount: book?.chapterCount ?? 0)
        }
        positionSampler = nil
        pageTurner = nil
        finalSample = nil
        outgoingSample = nil
        confirmedToken = nil
        active = false
        openTask?.cancel()
        openTask = nil
        cancelPrefetch()
        cancelSearch()
        linkTask?.cancel()
        linkTask = nil
        dismissZoom()
        book?.server.purge()
        book = nil
        display = nil
        pendingSeek = nil
        searchGroups = []
        pageLayoutKey = nil
        measuredChapterPages.removeAll()
        cacheGeneration += 1
    }

    private func request(_ chapter: Int, _ target: EPUBScrollTarget, recoveringProcess: Bool = false, preservingSpeech: Bool = false) {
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
        // An unconfirmed retarget must leave the last confirmed viewport's sample intact.
        guard outgoing.token == confirmedToken, let sampling = positionSampler?() ?? finalSample else { return }
        outgoingSample = sampling
        Task { [weak self] in
            let sample = await sampling.value
            // A newer confirmed position owns the session, even for a jump in the same chapter.
            guard let self, canNavigate, confirmedToken == outgoing.token, let book else { return }
            guard let sample, sample.token == outgoing.token else { return }
            let position = EPUBLocation(chapterIndex: outgoing.chapterIndex, chapterProgress: sample.progress)
            recordPosition(position, text: sample.text, chapterCount: book.chapterCount)
            session.flushProgress()
        }
    }

    /// The nearest linear chapter in `step`'s direction; a spine with no linear item at all moves one by one.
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

    /// Prefetches adjacent chapters in reading-direction order once the active chapter is shown.
    /// A jump inside the shown chapter keeps a running prefetch of the same chapters: restarting
    /// it would cancel and redo the decompression already under way.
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
        // Held directly, never awaited: a waiter would raise it to the waiter's priority. Only the
        // web view asking for the same chapter raises that chapter's computation, in the cache.
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            await server.prefetch(chapters: candidates, mode: mode)
            await self?.prefetchDidFinish(id)
        }
    }

    /// A finished prefetch keeps its plan, so the same chapters are not prepared again.
    private func prefetchDidFinish(_ id: Int) {
        if id == prefetchID { prefetchTask = nil }
    }

    /// Stops the running prefetch at its next chapter, or inside its decompression once no one else
    /// waits for that chapter; its plan is dropped so the next scheduling prepares again.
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
                // A closed viewer neither shows the book nor an error.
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
                // Decoded now so an unreadable file fails at open instead of as an empty chapter.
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
            // No NCX or navigation document: the reading order itself is the table of contents.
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

// MARK: Translation

extension EPUBViewerViewModel {
    /// Text paragraphs of the shown chapter from about the reading position on, roughly
    /// `maxCharacters` long, for the translation sheet. Extracted off the main actor.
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

    /// Paragraphs from the one containing `progress` (share of the chapter's characters) on.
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
