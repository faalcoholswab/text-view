import CoreGraphics
import Foundation
import MonetizationKit
import Observation
import ReaderAIKit
import ReaderCore
import UIKit

@MainActor
@Observable
final class ComicViewerViewModel {
    private let session: PageReaderSession?
    private let stream: Stream?
    private let cachePrefix: String
    let autoScroll = SmoothAutoScrollController()
    private(set) var pageCount = 0
    /// The position shown by the page controls: a requested page from the moment it is
    /// requested, otherwise the measured one. Progress is saved only for measured positions
    /// (`settle`), so closing before a jump arrives keeps the last page actually seen.
    private(set) var currentPage = 0
    /// The position bound to the scroll view. It echoes every reported position, so the scroll
    /// view never sees a stale value, and changes by itself only for an explicit jump.
    private(set) var scrollID: Int?
    /// The direction the pager is built for. It changes together with the jump that positions
    /// the new scroll view, so no pager ever exists without its target installed.
    private(set) var layout: ComicReadingDirection?
    /// The screens of the pager: one page each, or two-page spreads. Scroll positions, measured
    /// frames and pan locks use a screen's anchor page (its first page in reading order); in
    /// single-page and vertical reading every page is its own anchor.
    private(set) var plan = ComicSpreadPlanner(
        pageCount: 0, spreads: false, coverPageAlone: true, widePageAlone: true, direction: .leftToRight
    )
    /// Identifies the pager. It changes, together with the jump that aims the new scroll view,
    /// whenever the direction or the screen containing the current page changes.
    private(set) var pagerRevision = 0
    /// An explicit scroll to a screen the binding already names, after screens before it (or,
    /// right to left, their number) changed and moved it within the same pager.
    private(set) var scrollRequest: ScrollRequest?

    struct ScrollRequest: Equatable {
        let anchor: Int
        let token: Int
    }

    /// Whether `request` still belongs to the latest jump; a stale one must not scroll.
    func isActive(_ request: ScrollRequest) -> Bool {
        request == scrollRequest && request.token == jumpToken
    }
    /// Detected page margins, kept like `pixelSizes` after a page leaves the window so neighbours
    /// can be matched and vertical layout stays put.
    private(set) var pageMargins: [Int: ComicCropInsets] = [:]
    private(set) var cropRules = CropRules(mode: .off, matchesNeighbours: true)
    /// Keep only displayed images here; speculative pages live only in the bounded cache.
    private(set) var pages: [Int: ComicPageImage] = [:]
    private(set) var hasVisibleDecodeFailure = false
    /// Source sizes stay known after a page leaves the window, so vertical layout does not jump.
    private(set) var pixelSizes: [Int: CGSize] = [:]
    private(set) var isLoading = true
    private(set) var loadError: String?
    /// The current page is zoomed or larger than the viewport and owns drags instead of the pager.
    private(set) var isPanLocked = false
    /// Observe which pages intersect the viewport without observing every frame change while scrolling.
    private var visiblePageIndices: Set<Int> = []

    @ObservationIgnored private var archive: ComicArchive?
    private let pipeline = ComicImagePipeline()
    @ObservationIgnored private var openTask: Task<Void, Never>?
    /// Identifies the current open attempt; a replaced stream's late invalidation is ignored.
    @ObservationIgnored private var openGeneration = 0
    @ObservationIgnored private var target: ComicDecodeTarget?
    @ObservationIgnored private var pageTargets: [Int: ComicDecodeTarget] = [:]
    /// The `ComicPageCache` key of each displayed bitmap; the cache's ledger counts them (`pin`).
    @ObservationIgnored private var pageKeys: [Int: String] = [:]
    /// Remember denied images only while in the viewport so scrolling doesn't keep decoding them.
    @ObservationIgnored private var deferredBitmapCosts: [Int: Int] = [:]
    /// Below 1 once the current screen's pages did not fit the byte budget together; reset when
    /// the viewport changes.
    @ObservationIgnored private var memoryScale = 1.0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var viewportSize: CGSize = .zero
    /// Measured frames, in the scroll view's viewport, of the pages currently on screen. Always
    /// kept up to date, including while a jump is pending; the reading position comes from here.
    @ObservationIgnored private var frames: [Int: CGRect] = [:]
    @ObservationIgnored private var renderedFinalPage: (screenPages: [Int], frame: CGRect)?
    @ObservationIgnored private var scrollMotion: [Int: ScrollMotion] = [:]
    private var pendingJump: PendingJump?
    /// The page measured when a jump landed on screen without being the measured page (vertical
    /// end: the last page is measured while the target is visible above it). While measurement
    /// stays there the viewport has not moved, so the jump's page remains the reading position.
    @ObservationIgnored private var arrival: Int?
    @ObservationIgnored private var jumpToken = 0
    @ObservationIgnored private var jumpTimeout: Task<Void, Never>?
    @ObservationIgnored private var window: DecodeWindow?
    @ObservationIgnored private var movingForward = true
    @ObservationIgnored private var displayConfirmed = false
    private var spreadRules = SpreadRules(
        spreads: false, coverPageAlone: true, widePageAlone: true, direction: .leftToRight
    )
    /// Crops share the decoded bitmap; remembered so a redraw does not create a new image.
    @ObservationIgnored private var croppedPages: [Int: CroppedPage] = [:]
    @ObservationIgnored private var replanScheduled = false
    @ObservationIgnored private var reloadScheduled = false
    /// The next `prefetch` loads its window even if it equals the last one.
    @ObservationIgnored private var reloadRequested = false

    // MARK: AI state
    /// Panel results by page, normalized to the decoded (uncropped) bitmap.
    private var panelLookups: [Int: ComicPanelLookup] = [:]
    /// The zoomed panel of the current page in panel reading order; nil shows the whole page.
    private(set) var panelFocus: PanelFocus?
    @ObservationIgnored private var panelTasks: [Int: Task<Void, Never>] = [:]
    /// After a panel step turned the page: open the new page on its first (true) or last panel.
    @ObservationIgnored private var panelEntryForward: Bool?
    /// Running enhancements by page, with the bitmap each one enhances.
    @ObservationIgnored private var enhancing: [Int: (source: UIImage, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var enhancedPages: Set<Int> = []
    private var aiProAccess: ProAccessStore?
    @ObservationIgnored private var appliedAIFeatures = (panelZoom: false, superResolution: false)
    /// The panel model the current detections were made with.
    @ObservationIgnored private var panelModelID: UUID?
    @ObservationIgnored private var srWasRunnable = true

    struct PanelFocus: Equatable {
        let page: Int
        let index: Int
    }

    struct CropRules: Equatable {
        var mode: ComicMarginCropMode
        var matchesNeighbours: Bool
    }

    private struct SpreadRules: Equatable {
        var spreads: Bool
        var coverPageAlone: Bool
        var widePageAlone: Bool
        var direction: ComicReadingDirection
    }

    private struct CroppedPage {
        let source: UIImage
        let insets: ComicCropInsets
        let page: DecodedComicPage
    }

    private struct OpenedComic: Sendable {
        let archive: ComicArchive
        let fileSize: UInt64
    }

    private struct Stream {
        let title: String
        let open: @MainActor () async throws -> RemoteStreamedComic
    }

    private struct DecodeWindow: Equatable {
        let focus: Int
        let visible: Set<Int>
        let target: ComicDecodeTarget
        let forward: Bool
        let prefetch: Bool
        let cachesResults: Bool
    }

    private struct ScrollMotion {
        var position: Double
        var sampleStart: TimeInterval
        var lastSample: TimeInterval

        mutating func moved(to position: Double, at time: TimeInterval, viewport: Double) -> Bool {
            defer { lastSample = time }
            if time - lastSample > 0.12 {
                self.position = position
                sampleStart = time
                return false
            }
            let elapsed = time - sampleStart
            guard elapsed >= 0.05, viewport > 0 else { return false }
            let distance = abs(position - self.position)
            self.position = position
            sampleStart = time
            return distance > viewport * 1.5 * elapsed
        }
    }

    /// A position requested in code that the scroll view has not been measured at yet. While it
    /// is pending, measured frames are stored but do not move the reading position.
    private struct PendingJump {
        /// The requested page: the reading position and the progress saved once the jump lands.
        let page: Int
        /// The anchor of the screen showing `page`, which the scroll view is aimed at and measured by.
        let anchor: Int
        let token: Int
        /// Set when the screens changed in place: the jump cannot land before the anchor reports a
        /// frame from the new layout (or the timeout, when nothing moved and nothing reports).
        var awaitsLayout = false
        var retargeted = false
    }

    /// After this long without reaching its target, a jump gives up and the page actually on
    /// screen (as measured) becomes the reading position.
    private static let jumpTimeoutDuration: Duration = .seconds(1)
    private static let minMemoryScale = 0.25

    init(selection: ReadingSelection, library: LibrarySession) {
        session = PageReaderSession(selection: selection, library: library)
        stream = nil
        cachePrefix = selection.id.uuidString
    }

    init(streamTitle: String, openStream: @escaping @MainActor () async throws -> RemoteStreamedComic) {
        session = nil
        stream = Stream(title: streamTitle, open: openStream)
        cachePrefix = UUID().uuidString
    }

    var title: String { session?.selection.book.title ?? stream?.title ?? "" }
    var bookmarkBookID: UUID? { session?.bookID }
    var sessionNotice: String? {
        get { session?.notice }
        set { session?.notice = newValue }
    }
    var canNavigate: Bool { active && !isLoading && loadError == nil && pageCount > 0 }
    var statusFooterText: String {
        guard pageCount > 0 else { return "" }
        let span = pageSpan(forSlot: currentSlot)
        let percent = Int((Double(span.last + 1) / Double(pageCount) * 100).rounded())
        let pages = span.first == span.last ? "\(span.first + 1)" : "\(span.first + 1)–\(span.last + 1)"
        return "\(pages) / \(pageCount) · \(percent)%"
    }

    private var vertical: Bool { layout == .vertical }

    // MARK: Screens (spread slots)

    /// The anchor page of the screen showing `page`.
    func unit(of page: Int) -> Int { plan.anchorPage(forPage: page) ?? page }
    var currentUnit: Int { unit(of: currentPage) }
    /// The pages of the screen anchored at `unit`, in visual left → right order.
    func slotPages(_ unit: Int) -> [Int] {
        plan.slotIndex(forPage: unit).map { plan.slots[$0].pages } ?? [unit]
    }
    var slotCount: Int { plan.slots.count }
    var currentSlot: Int { plan.slotIndex(forPage: currentPage) ?? currentPage }

    func anchorPage(forSlot slot: Int) -> Int {
        let clamped = min(max(slot, 0), max(plan.slots.count - 1, 0))
        return plan.anchorPage(forSlot: clamped) ?? clamped
    }

    func pageSpan(forSlot slot: Int) -> PageReaderSpan {
        guard plan.slots.indices.contains(slot) else { return PageReaderSpan(first: slot, last: slot, pageCount: pageCount) }
        let pages = plan.slots[slot].pages
        return PageReaderSpan(first: pages.min() ?? slot, last: pages.max() ?? slot, pageCount: pageCount)
    }

    /// How many screens lie between the current page and `page`.
    func slotDistance(to page: Int) -> Int {
        guard let target = plan.slotIndex(forPage: page) else { return abs(page - currentPage) }
        return abs(target - currentSlot)
    }

    // MARK: Margin crop

    /// The image to draw for `index`: the decoded page, trimmed when margin cropping applies.
    func displayImage(at index: Int) -> ComicPageImage? {
        // Access can change before the observer has had a chance to reload the original.
        guard !enhancedPages.contains(index) || isSuperResolutionEnabled else { return nil }
        guard case let .ready(page)? = pages[index] else {
            croppedPages[index] = nil
            return pages[index]
        }
        guard let insets = cropInsets(at: index) else {
            // The memo would otherwise keep an unpinned bitmap alive.
            croppedPages[index] = nil
            return .ready(page)
        }
        if let memo = croppedPages[index], memo.source === page.image, memo.insets == insets { return .ready(memo.page) }
        guard let cropped = page.cropped(to: insets) else { return .ready(page) }
        croppedPages[index] = CroppedPage(source: page.image, insets: insets, page: cropped)
        return .ready(cropped)
    }

    /// The source size of the part of `index` that is drawn, for layout.
    func displayPixelSize(at index: Int) -> CGSize? {
        guard let size = pixelSizes[index] else { return nil }
        guard let insets = cropInsets(at: index) else { return size }
        let rect = ComicMarginCropMath.rect(for: insets)
        return CGSize(width: size.width * CGFloat(rect.width), height: size.height * CGFloat(rect.height))
    }

    private func cropInsets(at index: Int) -> ComicCropInsets? {
        guard cropRules.mode != .off, pageMargins[index] != nil else { return nil }
        // Webtoon strips stay joined: only the left and right margins go.
        if vertical {
            guard let crop = pageCrop(at: index) else { return nil }
            let insets = ComicMarginCropMath.horizontalOnly(crop)
            return insets.isZero ? nil : insets
        }
        guard cropRules.matchesNeighbours else {
            let insets = ComicMarginCropMath.clamped(pageMargins[index] ?? .zero)
            return insets.isZero ? nil : insets
        }
        // Facing pages share one crop scale, computed from the spread's pages with known margins.
        let partners = slotPages(unit(of: index)).filter { pageMargins[$0] != nil }
        let crops = partners.compactMap(pageCrop(at:))
        guard crops.count == partners.count, let position = partners.firstIndex(of: index) else { return nil }
        let insets = ComicMarginCropMath.unifiedCrops(crops)[position]
        return insets.isZero ? nil : insets
    }

    /// One page's own crop, matched to its neighbours' scale when that setting is on.
    private func pageCrop(at index: Int) -> ComicCropInsets? {
        guard let own = pageMargins[index] else { return nil }
        return cropRules.matchesNeighbours
            ? ComicMarginCropMath.harmonizedCrop(current: own, previous: pageMargins[index - 1], next: pageMargins[index + 1])
            : ComicMarginCropMath.clamped(own)
    }

    func start(proAccess: ProAccessStore?) {
        if aiProAccess !== proAccess { aiProAccess = proAccess }
        guard !active else { return }
        active = true
        pipeline.observeResources { [weak self] in self?.prefetch() }
        appliedAIFeatures = effectiveAIFeatures
        panelModelID = OnDemandMLModelStore.shared.installed(.panelSegmentation)?.id
        srWasRunnable = ComicSuperResolutionService.shared.isRunnable
        observeAIFeatures()
        observeAIRuntime()
        open()
    }

    func setBackground(_ background: Bool) { pipeline.setBackground(background) }

    var canStartAutoScroll: Bool {
        canNavigate && layout == .vertical && !isPanLocked && pendingJump == nil
            && !(currentPage == pageCount - 1 && endVisible) && autoScroll.isAttached
    }

    func startAutoScroll(pointsPerSecond: Double) {
        guard canStartAutoScroll else { return }
        autoScroll.start(pointsPerSecond: pointsPerSecond)
    }

    func retry() {
        guard active, loadError != nil else { return }
        if stream != nil {
            // A new ranged snapshot must not inherit images or geometry from the previous one.
            clearArchive()
            pageCount = 0
            layout = nil
            target = nil
            window = nil
            pixelSizes = [:]
            visiblePageIndices = []
            hasVisibleDecodeFailure = false
            memoryScale = 1
        }
        open()
    }

    /// - Parameter allowsSpreads: Two-page spreads are Pro. Without it every screen is one page
    ///   (including the default automatic landscape spreads); the saved spread setting is untouched.
    func updateViewport(_ size: CGSize, scale: CGFloat, comic: ViewerSettings.Comic, allowsSpreads: Bool) {
        guard canNavigate, size.width >= 1, size.height >= 1, scale > 0 else { return }
        let direction = comic.readingDirection
        // A new viewport size or fit gets a fresh attempt at full decode resolution.
        if viewportSize != size || target?.fitMode != comic.fitMode { memoryScale = 1 }
        if viewportSize != size { scrollMotion.removeAll() }
        viewportSize = size
        let crop = CropRules(mode: comic.marginCropMode, matchesNeighbours: comic.matchAdjacentCropScale)
        if crop != cropRules {
            // Margins found by another mode do not apply; the new target re-detects them.
            if crop.mode != cropRules.mode { pageMargins.removeAll() }
            croppedPages.removeAll()
            cropRules = crop
        }
        let nextSpreadRules = SpreadRules(
            spreads: allowsSpreads && comic.spreadMode.showsSpreads(
                viewWidth: Double(size.width), viewHeight: Double(size.height), direction: direction
            ),
            coverPageAlone: comic.coverPageAlone, widePageAlone: comic.widePageAlone, direction: direction
        )
        // Rotation can switch spreads on or off; the rebuilt pager opens on the same page.
        let change: Replan
        if spreadRules != nextSpreadRules {
            spreadRules = nextSpreadRules
            change = replan()
        } else {
            change = .unchanged
        }
        if direction != layout {
            // The pager for `direction` is created only after this step, already aimed at the page.
            rebuildPager()
            layout = direction
        } else {
            apply(change)
        }
        let next = ComicDecodeTarget(
            pixelWidth: Int((size.width * scale).rounded()), pixelHeight: Int((size.height * scale).rounded()),
            fitMode: comic.fitMode, limitsWidth: direction == .vertical, displayScale: scale, decodeScale: 1,
            marginMode: comic.marginCropMode, correction: comic.imageCorrection
        )
        // Pages decoded for the old size stay visible until their replacements arrive.
        target = next
        prefetch()
    }

    /// The scroll view's binding setter. Only echoed: the reading position is measured from page
    /// frames, never taken from this value. A jump the scroll view answered with some other
    /// position (its layout origin) is re-aimed once.
    func didReportPosition(_ id: Int?) {
        if scrollID != id { scrollID = id }
        guard let id, var jump = pendingJump, id != jump.anchor, !jump.retargeted else { return }
        jump.retargeted = true
        pendingJump = jump
        let page = jump.anchor
        let token = jump.token
        // Deferred: the report arrives inside the scroll view's update, which must not be changed again there.
        Task { @MainActor [weak self] in
            guard let self, active, pendingJump?.token == token, scrollID != page else { return }
            scrollID = page
        }
    }

    /// A screen's frame in the viewport (keyed by its anchor page), or nil once it is off screen.
    /// Reports from a pager built for another direction or spread layout are dropped.
    func pageFrame(_ index: Int, frame: CGRect?, revision: Int) {
        guard revision == pagerRevision, layout != nil, canNavigate, (0..<pageCount).contains(index) else { return }
        if let frame {
            guard frames[index] != frame else { return }
            // Only the target's own frame from the new layout can show that it arrived.
            if pendingJump?.awaitsLayout == true, pendingJump?.anchor == index { pendingJump?.awaitsLayout = false }
            if frames.updateValue(frame, forKey: index) == nil {
                updateVisiblePages()
            }
            if pendingJump == nil {
                let now = ProcessInfo.processInfo.systemUptime
                let position = Double(vertical ? frame.minY : frame.minX)
                let extent = Double(vertical ? viewportSize.height : viewportSize.width)
                var motion = scrollMotion[index] ?? ScrollMotion(position: position, sampleStart: now, lastSample: now)
                let fast = motion.moved(to: position, at: now, viewport: extent)
                scrollMotion[index] = motion
                if fast { pipeline.noteFastScroll() }
            }
        } else {
            guard frames.removeValue(forKey: index) != nil else { return }
            scrollMotion[index] = nil
            updateVisiblePages()
        }
        evaluate()
    }

    /// Only the actual image view reports this frame; a decoded (but hidden) bitmap cannot.
    func finalPageFrame(_ frame: CGRect?, screenPages: [Int], revision: Int) {
        guard revision == pagerRevision, canNavigate, plan.slots.last?.pages == screenPages else { return }
        renderedFinalPage = frame.map { (screenPages, $0) }
        confirmFinalPage()
    }

    /// The pages of every screen on screen.
    private func updateVisiblePages() {
        var visible = Set<Int>()
        for unit in frames.keys { visible.formUnion(slotPages(unit)) }
        if visible != visiblePageIndices { visiblePageIndices = visible }
        updateVisibleDecodeFailure()
    }

    func containsVisiblePage(in indices: Set<Int>) -> Bool {
        !visiblePageIndices.isDisjoint(with: indices)
    }

    private func clearPageFrames() {
        frames.removeAll()
        renderedFinalPage = nil
        scrollMotion.removeAll()
        visiblePageIndices.removeAll()
        updateVisibleDecodeFailure()
    }

    /// Where the reader was before the last jump (slider, bookmark), for the bar's return button.
    private(set) var jumpReturn = ReaderJumpReturn<Int>()

    var jumpReturnDirection: ReaderJumpDirection? {
        canNavigate && jumpReturn.isAvailable ? jumpReturn.direction : nil
    }

    /// Goes back to where the reader was before the last jump, or forward again after going back.
    func returnFromJump() {
        guard canNavigate, let target = jumpReturn.take(current: currentPage) else { return }
        go(to: target)
    }

    /// Keeps the shown page for the return button before a move to `page` the reader chose. Moves
    /// of `minimumScreens` screens or less (a step button, a short drag) are page turns, not jumps.
    func rememberJump(to page: Int, minimumScreens: Int = 0) {
        guard canNavigate, slotDistance(to: page) > minimumScreens else { return }
        jumpReturn.willJump(from: currentPage, at: ProcessInfo.processInfo.systemUptime)
    }

    func go(to page: Int) {
        guard canNavigate else { return }
        autoScroll.stop()
        let clamped = min(max(page, 0), pageCount - 1)
        jump(to: clamped)
        // Shown at once, saved only when `evaluate` measures the arrival.
        if clamped != currentPage { show(clamped) }
        // Even a jump to the same page can invalidate frames from before the jump.
        prefetch()
    }

    /// The page `offset` screens away (pages in single-page reading, spreads otherwise).
    func page(atOffset offset: Int) -> Int? {
        guard canNavigate, let slot = plan.slotIndex(forPage: currentPage) else { return nil }
        return plan.anchorPage(forSlot: slot + offset)
    }

    /// A drag past the edge of an oversized page targets the page lying on that side.
    func page(towardLeft: Bool, direction: ComicReadingDirection) -> Int? {
        let forward = direction == .rightToLeft ? towardLeft : !towardLeft
        return page(atOffset: forward ? 1 : -1)
    }

    /// `page` is the anchor of the screen reporting.
    func setPanLocked(_ locked: Bool, page: Int) {
        if page == currentUnit, isPanLocked != locked { isPanLocked = locked }
    }

    func addBookmark() {
        guard canNavigate, let archive, let session else { return }
        let name = (archive.pages[currentPage].path as NSString).lastPathComponent
        session.addBookmark(page: currentPage, preview: String(localized: "\(currentPage + 1)쪽 · \(name)"))
    }

    func deleteBookmark(_ id: UUID) { session?.deleteBookmark(id) }
    @discardableResult
    func flushProgress() -> Bool { session?.flushProgress() ?? false }

    func close() {
        guard active else { return }
        active = false
        jumpReturn.clear()
        autoScroll.stop()
        openTask?.cancel()
        openTask = nil
        pipeline.close()
        session?.close()
        clearArchive()
    }

    /// Clears what the AI features hold for the open archive.
    private func clearAIState() {
        for task in panelTasks.values { task.cancel() }
        panelTasks = [:]
        panelLookups = [:]
        panelFocus = nil
        panelEntryForward = nil
        for running in enhancing.values { running.task.cancel() }
        enhancing = [:]
        enhancedPages = []
    }

    private func clearArchive() {
        jumpTimeout?.cancel()
        jumpTimeout = nil
        archive = nil
        pages = [:]
        pageTargets = [:]
        pageKeys = [:]
        croppedPages = [:]
        pageMargins = [:]
        deferredBitmapCosts.removeAll()
        clearPageFrames()
        pendingJump = nil
        arrival = nil
        clearAIState()
        ComicPageCache.shared.removeAll()
    }

    private func open() {
        openTask?.cancel()
        isLoading = true
        loadError = nil
        openGeneration += 1
        let generation = openGeneration
        openTask = Task {
            do {
                let openedArchive: ComicArchive
                if let session = self.session {
                    let latest = try await session.latestSelection()
                    let opened = try await Self.openArchive(latest)
                    try Task.checkCancellation()
                    try await session.markOpened(fileSize: opened.fileSize)
                    openedArchive = opened.archive
                } else if let stream = self.stream {
                    let streamed = try await stream.open()
                    try Task.checkCancellation()
                    // Observed for the stream's lifetime, independently of which decode (if any)
                    // is still waiting when the change is found.
                    await streamed.reader.onInvalidation { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.streamDidInvalidate(generation: generation)
                        }
                    }
                    openedArchive = streamed.archive
                } else { return }
                try Task.checkCancellation()
                // One synchronous step: the restored target and its pending jump exist before
                // `pageCount` exposes any pager.
                archive = openedArchive
                let count = openedArchive.pages.count
                currentPage = session?.restoredPage(pageCount: count) ?? 0
                displayConfirmed = false
                isLoading = false
                pageCount = count
                plan = makePlan()
                jump(to: currentPage)
                prefetch()
            } catch is CancellationError {
                // A closed viewer neither shows the archive nor an error.
            } catch {
                guard !Task.isCancelled else { return }
                let message: String
                if let session = self.session {
                    message = await session.openFailureMessage(for: error)
                } else {
                    message = RemoteStreaming.openMessage(for: error)
                }
                guard !Task.isCancelled else { return }
                isLoading = false
                loadError = message
            }
        }
    }

    private nonisolated static func openArchive(_ selection: ReadingSelection) async throws -> OpenedComic {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            defer { withExtendedLifetime(selection.fileAccess) {} }
            let file = try PageReaderFile.locate(selection)
            let archive = try ComicArchive(fileURL: file.url, allowsDiskCache: !selection.book.isSecretVault)
            return OpenedComic(archive: archive, fileSize: file.size)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func makePlan() -> ComicSpreadPlanner {
        let rules = spreadRules
        // Only wide pages change the plan; sizes become known as pages decode.
        let ratios: [Double?] = rules.spreads && rules.widePageAlone
            ? (0..<pageCount).map { page in pixelSizes[page].map { Double($0.width / max($0.height, 1)) } }
            : []
        return ComicSpreadPlanner(
            pageCount: pageCount, aspectRatios: ratios, spreads: rules.spreads,
            coverPageAlone: rules.coverPageAlone, widePageAlone: rules.widePageAlone, direction: rules.direction
        )
    }

    private enum Replan {
        /// The current screen is untouched and stays where it is.
        case unchanged
        /// The current screen keeps its pages but may have moved in the scroll content.
        case reposition
        /// The current screen's pages changed.
        case rebuild
    }

    /// Installs the plan for the current rules and sizes and says what the pager needs. A screen
    /// with the same pages keeps its view (and zoom): screens appear by anchor page, so only its
    /// offset can change, which happens when screens before it change, or, right to left (laid
    /// out from the end), when their number changes.
    private func replan() -> Replan {
        let next = makePlan()
        guard next != plan else { return .unchanged }
        let old = plan
        plan = next
        if old.slots.last != next.slots.last { renderedFinalPage = nil }
        updateVisiblePages()
        guard let oldSlot = old.slotIndex(forPage: currentPage), let newSlot = next.slotIndex(forPage: currentPage),
              old.slots[oldSlot] == next.slots[newSlot] else { return .rebuild }
        let moved = oldSlot != newSlot || (spreadRules.direction == .rightToLeft && old.slots.count != next.slots.count)
        return moved ? .reposition : .unchanged
    }

    private func apply(_ change: Replan) {
        switch change {
        case .unchanged: break
        case .reposition: jump(to: currentPage, reasserting: true)
        case .rebuild: rebuildPager()
        }
    }

    private func rebuildPager() {
        autoScroll.stop()
        clearPageFrames()
        jump(to: currentPage)
        pagerRevision += 1
    }

    private static func isWide(_ size: CGSize?) -> Bool {
        guard let size, size.height > 0 else { return false }
        return Double(size.width / size.height) > ComicSpreadPlanner.wideAspectRatio
    }

    /// A newly measured wide page may regroup the spreads. Deferred: sizes arrive while the
    /// pipeline is delivering, which must not start another load from inside itself.
    private func scheduleReplan() {
        guard !replanScheduled else { return }
        replanScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            replanScheduled = false
            guard canNavigate, layout != nil else { return }
            apply(replan())
            prefetch()
            confirmFinalPage()
        }
    }

    /// Aims the scroll view at the screen showing `page`. `reasserting` is for a pager whose
    /// screens around the current one changed in place: the binding already names the anchor, so
    /// an explicit `scrollRequest` scrolls back to it, and the jump waits for the anchor's own
    /// frame from the new layout.
    private func jump(to page: Int, reasserting: Bool = false) {
        let unit = self.unit(of: page)
        scrollMotion.removeAll()
        jumpToken += 1
        let token = jumpToken
        // Frames measured before the screens changed are stale until the next layout reports.
        pendingJump = PendingJump(page: page, anchor: unit, token: token, awaitsLayout: reasserting)
        arrival = nil
        if scrollID != unit { scrollID = unit }
        // Every jump supersedes an explicit scroll that SwiftUI has not performed yet.
        let request = reasserting ? ScrollRequest(anchor: unit, token: token) : nil
        if scrollRequest != request { scrollRequest = request }
        jumpTimeout?.cancel()
        let delay = Self.jumpTimeoutDuration
        jumpTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, pendingJump?.token == token else { return }
            pendingJump = nil
            evaluate()
        }
        // The scroll view may already be at the target, in which case no frame changes arrive.
        evaluate()
    }

    /// Recomputes everything that depends on measured frames: whether the pending jump has
    /// landed, the reading position, the prefetch window, and first-display seeding.
    private func evaluate() {
        guard canNavigate else { return }
        let measured = measuredPage
        if let jump = pendingJump {
            guard !jump.awaitsLayout, let measured, lands(jump.anchor, measured: measured) else {
                trimDisplayedPages()
                return
            }
            pendingJump = nil
            jumpTimeout?.cancel()
            jumpTimeout = nil
            // A target landed at the vertical end is on screen while the last page is measured;
            // that measurement is the unmoved baseline, not a new reading position.
            arrival = measured == jump.anchor ? nil : measured
            // The requested page, not the screen's anchor: a bookmark on a spread's second page stays there.
            settle(on: jump.anchor, page: jump.page)
        } else if let measured, measured != arrival {
            arrival = nil
            settle(on: measured)
        }
        prefetch()
        confirmDisplay()
        confirmFinalPage()
    }

    /// The page on screen. Vertical: the page under the top edge, or the last page once its
    /// bottom is visible (a short last page can never reach the top). Paged: the page filling
    /// the viewport; nil while a swipe is between pages.
    private var measuredPage: Int? {
        guard layout != nil, !frames.isEmpty else { return nil }
        if vertical {
            if endVisible { return pageCount - 1 }
            let top = frames.lazy.filter { $0.value.minY <= 1 && $0.value.maxY > 1 }.map(\.key).min()
            return top ?? frames.keys.min()
        }
        return frames.first { abs($0.value.minX) <= 1 && $0.value.width >= viewportSize.width - 1 }?.key
    }

    private var endVisible: Bool {
        guard vertical, let last = frames[pageCount - 1] else { return false }
        return last.maxY <= viewportSize.height + 1
    }

    /// A jump has landed when its page is the measured page, or, in vertical reading, when the
    /// scroll view reached its end with the target on screen (it cannot scroll any further).
    private func lands(_ page: Int, measured: Int) -> Bool {
        measured == page || (endVisible && frames[page] != nil)
    }

    /// The screen anchored at `unit` is measured on screen (or a jump to it arrived).
    private func settle(on unit: Int, page requested: Int? = nil) {
        // A spread keeps the page the reader went to; another screen is read from its first page.
        let page = requested ?? (currentUnit == unit ? currentPage : unit)
        if page != currentPage { show(page) }
        // Even a bookmark on the last page of a spread must not mark a clipped image as read.
        let progressPage = plan.finalSpread?.anchorPage == unit ? unit : page
        if let session {
            let preservesCompletion = plan.preservesFinalSpreadCompletion(at: unit, from: session.completedPage)
            session.pageDidChange(progressPage, pageCount: pageCount, showsFinalPage: preservesCompletion)
        }
    }

    private func show(_ page: Int) {
        movingForward = page > currentPage
        currentPage = page
        isPanLocked = false
        if panelFocus?.page != page { panelFocus = nil }
        trimPanelLookups(around: page)
        updatePanelDetection()
    }

    private func prefetch() {
        guard canNavigate, let archive, let target else { return }
        let power = ReaderPowerPolicy.shared.assessment
        let correction = target.correction.effective(under: power)
        let fullTarget = target.scaledForDecoding(by: 1, correction: correction)
        let decodeTarget = target.scaledForDecoding(by: power.decodeScale * memoryScale, correction: correction)
        trimDisplayedPages()
        // Keep drawing measured outgoing pages, but only decode the destination until it lands.
        let jumping = pendingJump != nil
        var demand = jumping ? [] : visiblePageIndices
        // Both pages of the current spread are wanted, including the destination of a jump.
        let focus = focusPages
        demand.formUnion(focus)
        let next = DecodeWindow(
            focus: currentPage, visible: demand, target: decodeTarget, forward: movingForward,
            prefetch: !jumping && pipeline.allowsPrefetch, cachesResults: pipeline.allowsCaching
        )
        guard next != window || reloadRequested else { return }
        reloadRequested = false
        if !next.target.hasSameBitmap(as: window?.target) { deferredBitmapCosts.removeAll() }
        if let previous = window?.target.correction, previous != correction {
            for running in enhancing.values { running.task.cancel() }
            enhancing.removeAll()
        }
        window = next
        let order = ComicImagePipeline.window(
            focus: next.focus, visible: demand, count: pageCount, forward: next.forward, prefetch: next.prefetch
        )
        let current = Set(demand.filter { index in
            if let displayed = pageTargets[index], pages[index]?.isCorrectionFallback != true {
                if case .ready? = pages[index] {
                    if decodeTarget.hasSameBitmap(as: displayed) { return true }
                    // Keep a displayed full-resolution page unless the screen must shrink to fit.
                    if memoryScale >= 1, fullTarget.hasSameBitmap(as: displayed) { return true }
                } else if displayed == decodeTarget { return true }
            }
            guard !focus.contains(index), let cost = deferredBitmapCosts[index] else { return false }
            return ComicPageCache.shared.pinnedCost - bitmapCost(at: index) + cost > ComicPageCache.byteBudget
        })
        pipeline.load(
            window: order, visible: demand, cachesResults: next.cachesResults, reader: archive.reader, pages: archive.pages,
            target: decodeTarget, keyPrefix: cachePrefix, isRemote: stream != nil,
            skipping: current
        ) { [weak self] index, image in
            self?.receive(image, at: index, for: decodeTarget)
        }
    }

    /// The current screen's pages: always wanted, and displayed in preference to other visible pages.
    private var focusPages: Set<Int> { Set(slotPages(currentUnit)).union([currentPage]) }

    private func trimDisplayedPages() {
        let focus = focusPages
        let visible = visiblePageIndices
        for index in pages.keys where !focus.contains(index) && !visible.contains(index) {
            removeDisplayedPage(at: index)
        }
        for index in deferredBitmapCosts.keys where !focus.contains(index) && !visible.contains(index) {
            deferredBitmapCosts[index] = nil
        }
    }

    private func bitmapCost(at index: Int) -> Int {
        if case let .ready(page)? = pages[index] { return page.cost }
        return 0
    }

    private func removeDisplayedPage(at index: Int) {
        pages[index] = nil
        pageTargets[index] = nil
        croppedPages[index] = nil
        enhancing.removeValue(forKey: index)?.task.cancel()
        enhancedPages.remove(index)
        if let key = pageKeys.removeValue(forKey: index) { ComicPageCache.shared.unpin(key) }
    }

    private var displayedBitmaps: [String: DecodedComicPage] {
        var bitmaps: [String: DecodedComicPage] = [:]
        for (index, key) in pageKeys {
            if case let .ready(page)? = pages[index] { bitmaps[key] = page }
        }
        return bitmaps
    }

    private func updateVisibleDecodeFailure() {
        let failed = visiblePageIndices.contains { index in
            if case .failed? = pages[index] { return true }
            return false
        }
        if failed != hasVisibleDecodeFailure { hasVisibleDecodeFailure = failed }
    }

    private func receive(_ image: ComicPageImage, at index: Int, for decodedTarget: ComicDecodeTarget) {
        guard active, decodedTarget == window?.target else { return }
        // Offscreen transport failures stay silent; a changed snapshot comes from the reader.
        if case let .remoteUnavailable(message) = image {
            if window?.visible.contains(index) == true {
                showStreamFailure(message)
            }
            return
        }
        // Prefetch provides geometry and margins for off-screen pages without pinning their bitmaps.
        if case let .ready(page) = image {
            let previous = pixelSizes[index]
            if previous != page.pixelSize {
                pixelSizes[index] = page.pixelSize
                if spreadRules.spreads, spreadRules.widePageAlone, Self.isWide(previous) != Self.isWide(page.pixelSize) {
                    scheduleReplan()
                }
            }
            if cropRules.mode != .off, let margins = page.margins, pageMargins[index] != margins {
                pageMargins[index] = margins
            }
        }
        guard window?.visible.contains(index) == true else { return }
        guard admit(image, at: index, for: decodedTarget) else { return }
        // The old bitmap is unpinned; its crop must not outlive it.
        croppedPages[index] = nil
        pages[index] = image
        pageTargets[index] = decodedTarget
        enhancedPages.remove(index)
        updateVisibleDecodeFailure()
        if index == currentPage { confirmDisplay() }
        if case let .ready(page) = image {
            requestEnhancement(of: page, at: index, for: decodedTarget)
            if index == currentPage { updatePanelDetection() }
        }
    }

    private func showStreamFailure(_ message: String) {
        isLoading = false
        loadError = message
        pipeline.discardArchive()
    }

    private func streamDidInvalidate(generation: Int) {
        guard active, generation == openGeneration else { return }
        showStreamFailure(RemoteStreaming.representationChangedMessage)
    }

    /// Pins `image` for display at `index` in the cache's byte ledger, which counts displayed and
    /// cached bitmaps together and evicts cached ones (speculative first) to make room. When it
    /// still does not fit, a page of the current screen displaces other visible pages (farthest
    /// first), then its own partners decoded for another target (they are being replaced at this
    /// one). When the screen's pages at this target cannot fit together, all of them are decoded
    /// smaller; at the smallest scale, what does not fit keeps its placeholder. False when the
    /// page is not displayed now.
    private func admit(_ image: ComicPageImage, at index: Int, for decodedTarget: ComicDecodeTarget) -> Bool {
        let cache = ComicPageCache.shared
        let presetKey = ComicImagePipeline.cacheKey(prefix: cachePrefix, index: index, target: decodedTarget)
        let key = image.isCorrectionFallback ? presetKey + "#fallback" : presetKey
        var proposal = displayedBitmaps
        if let old = pageKeys[index] { proposal[old] = nil }
        var cost = 0
        if case let .ready(page) = image {
            proposal[key] = page
            cost = page.cost
        }
        func accept() -> Bool {
            deferredBitmapCosts[index] = nil
            if cost > 0 { pageKeys[index] = key } else { pageKeys[index] = nil }
            return true
        }
        if cache.pin(proposal) { return accept() }
        let focus = focusPages
        guard focus.contains(index) else {
            deferredBitmapCosts[index] = cost
            return false
        }
        let neighbours = pages.keys.filter { !focus.contains($0) }.sorted { abs($0 - index) > abs($1 - index) }
        for neighbour in neighbours {
            guard case let .ready(page)? = pages[neighbour], let neighbourKey = pageKeys[neighbour] else { continue }
            proposal[neighbourKey] = nil
            if decodedTarget.hasSameBitmap(as: pageTargets[neighbour]) { deferredBitmapCosts[neighbour] = page.cost }
            removeDisplayedPage(at: neighbour)
            if cache.pin(proposal) { return accept() }
        }
        for partner in focus where partner != index && !decodedTarget.hasSameBitmap(as: pageTargets[partner]) {
            guard let partnerKey = pageKeys[partner] else { continue }
            proposal[partnerKey] = nil
            removeDisplayedPage(at: partner)
            // The window may have skipped it as already displayed (a full-resolution page under
            // reduced power); load it again at this target even if the window is unchanged.
            scheduleReload()
            if cache.pin(proposal) { return accept() }
        }
        // The screen's pages at this target exceed the budget together. Partners not decoded at
        // this target yet are assumed as large as the largest one that is.
        let settled = focus.filter { $0 == index || decodedTarget.hasSameBitmap(as: pageTargets[$0]) }.count
        let largest = proposal.values.map(\.cost).max() ?? cost
        let required = proposal.values.reduce(0) { $0 + $1.cost } + (focus.count - settled) * largest
        let shrink = (Double(ComicPageCache.byteBudget) * 0.9 / Double(max(required, 1))).squareRoot()
        let scale = max(Self.minMemoryScale, memoryScale * min(shrink, 0.9))
        deferredBitmapCosts[index] = cost
        // Already as small as allowed: the page keeps its placeholder.
        guard scale < memoryScale else { return false }
        // Decode the whole screen smaller (cost follows the area).
        memoryScale = scale
        deferredBitmapCosts[index] = nil
        scheduleReload()
        return false
    }

    /// Loads the decode window again on the next turn, even if it is unchanged. Deferred: it is
    /// requested inside the pipeline's delivery, which must not start another load.
    private func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            reloadScheduled = false
            reloadRequested = true
            prefetch()
        }
    }

    /// Seeds progress on first display.
    private func confirmDisplay() {
        guard !displayConfirmed, pendingJump == nil, frames[currentUnit] != nil,
              case .ready? = pages[currentPage] else { return }
        displayConfirmed = true
        let progressPage = plan.finalSpread?.anchorPage == currentUnit ? currentUnit : currentPage
        session?.didConfirmDisplay(page: progressPage, pageCount: pageCount)
    }

    private func confirmFinalPage() {
        guard !replanScheduled, pendingJump == nil, let shown = measuredPage,
              let screen = frames[shown], let rendered = renderedFinalPage,
              case .ready? = pages[pageCount - 1],
              let anchor = plan.visibleFinalPageAnchor(
                screenPages: rendered.screenPages, lastPageFrame: rendered.frame,
                clip: screen.intersection(CGRect(origin: .zero, size: viewportSize))
              ), anchor == shown else { return }
        // A jump that landed at the vertical end keeps its requested page as the reading position.
        if shown == currentUnit {
            session?.pageDidChange(anchor, pageCount: pageCount, showsFinalPage: true)
        }
        session?.didShowEnd()
    }
}

// MARK: AI: panel zoom and super-resolution

extension ComicViewerViewModel {
    /// Panel results and enhanced pages may reach disk only for library books outside the vault;
    /// streamed comics have no stable identity and stay in memory too.
    private var persistsAIResults: Bool {
        guard let session else { return false }
        return !session.selection.book.isSecretVault
    }

    private func allowsAI(_ feature: ProFeature) -> Bool {
        // New AI requests use the resolved entitlement, not the open-reader hold.
        (aiProAccess ?? ProAccessStore.current)?.allows(feature) ?? ProAccessSnapshot.shared.allows(feature)
    }

    var isPanelZoomEnabled: Bool {
        AIPreferencesStore.shared.value.panelZoomEnabled &&
            ((aiProAccess ?? ProAccessStore.current)?.allowsInOpenReader(.comicPanelZoom)
                ?? ProAccessSnapshot.shared.allowsInOpenReader(.comicPanelZoom))
    }

    var isSuperResolutionEnabled: Bool {
        AIPreferencesStore.shared.value.superResolutionEnabled && allowsAI(.onDeviceAI)
    }

    private var effectiveAIFeatures: (panelZoom: Bool, superResolution: Bool) {
        (isPanelZoomEnabled, isSuperResolutionEnabled)
    }

    /// Only a decoded single-page screen is eligible for panel zoom.
    private var panelZoomBitmap: CGImage? {
        guard canNavigate, let layout, layout != .vertical, !spreadRules.spreads,
              slotPages(currentUnit) == [currentPage], case let .ready(page)? = pages[currentPage] else { return nil }
        return page.panelBitmap
    }

    var supportsPanelZoom: Bool { panelZoomBitmap != nil }

    var panelInferenceDeferredForHeat: Bool {
        isPanelZoomEnabled && supportsPanelZoom && panelLookups[currentPage] == .deferredForHeat
    }

    func setPanelZoomEnabled(_ enabled: Bool) {
        AIPreferencesStore.shared.value.panelZoomEnabled = enabled
    }

    private var panelDirection: ComicPanelReadingDirection {
        layout == .rightToLeft ? .rightToLeft : .leftToRight
    }

    /// The current page's panels in reading order, normalized to the drawn (possibly
    /// margin-cropped) image.
    func displayPanels(at index: Int) -> [AIRect] {
        guard case let .complete(detection)? = panelLookups[index], !detection.panels.isEmpty else { return [] }
        let ordered = ComicPanelLayout.ordered(detection.panels, direction: panelDirection)
        guard let insets = cropInsets(at: index) else { return ordered }
        let crop = ComicMarginCropMath.rect(for: insets)
        let frame = AIRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
        return ordered.compactMap { $0.reframed(into: frame)?.clampedToUnit() }
    }

    /// Taps, keys and remote commands step through panels instead of pages while this is true.
    var isPanelSteppingActive: Bool {
        isPanelZoomEnabled && supportsPanelZoom && !displayPanels(at: currentPage).isEmpty
    }

    /// The panel to zoom the screen anchored at `unit` to, or nil for the whole page.
    func panelZoomRect(forScreen unit: Int) -> AIRect? {
        guard isPanelZoomEnabled, unit == currentUnit, supportsPanelZoom,
              let panelFocus, panelFocus.page == currentPage else { return nil }
        let panels = displayPanels(at: currentPage)
        return panels.indices.contains(panelFocus.index) ? panels[panelFocus.index] : nil
    }

    /// Moves to the next or previous panel. False when the page has no panel left that way: the
    /// caller turns the page, and the new page opens on its first (or, going back, last) panel.
    func stepPanel(forward: Bool) -> Bool {
        guard isPanelSteppingActive else { return false }
        let panels = displayPanels(at: currentPage)
        let current = panelFocus?.page == currentPage ? panelFocus?.index : nil
        switch ComicPanelStep.step(from: current, count: panels.count, forward: forward) {
        case let .panel(index):
            panelFocus = PanelFocus(page: currentPage, index: index)
            return true
        case let .leavePage(towardEnd):
            panelFocus = nil
            panelEntryForward = towardEnd
            return false
        }
    }

    /// Shows the whole page again.
    func clearPanelFocus() {
        panelFocus = nil
        panelEntryForward = nil
    }

    /// Detects the current page's panels once it is displayed, while panel zoom is on.
    private func updatePanelDetection() {
        guard isPanelZoomEnabled, let image = panelZoomBitmap else { return }
        let index = currentPage
        if let lookup = panelLookups[index] {
            if case .complete = lookup { applyPanelEntry() }
            return
        }
        guard panelTasks[index] == nil, let archive else { return }
        // Older entries may have been detected from corrected or enhanced pixels.
        let key = "original#\(cachePrefix)#\(index)#\(archive.pages[index].path)"
        let persistent = persistsAIResults
        let bookID = session?.selection.book.id
        let direction = panelDirection
        let modelID = OnDemandMLModelStore.shared.installed(.panelSegmentation)?.id
        panelTasks[index] = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard self?.isPanelZoomEnabled == true else {
                self?.panelTasks[index] = nil
                return
            }
            let lookup = await ComicPanelDetector.shared.detect(
                in: image, key: key, bookID: bookID, direction: direction, persistent: persistent, modelID: modelID,
                model: { await OnDemandMLModelStore.shared.loadedModel(.panelSegmentation) }
            )
            guard let self, !Task.isCancelled, active else { return }
            panelTasks[index] = nil
            guard isPanelZoomEnabled else { return }
            panelLookups[index] = lookup
            if index == currentPage, case .complete = lookup { applyPanelEntry() }
        }
    }

    private func trimPanelLookups(around page: Int) {
        for index in Array(panelLookups.keys) where abs(index - page) > 1 {
            panelLookups[index] = nil
        }
        for index in Array(panelTasks.keys) where abs(index - page) > 1 {
            panelTasks.removeValue(forKey: index)?.cancel()
        }
    }

    func panelPowerDidChange() {
        for task in panelTasks.values { task.cancel() }
        panelTasks = [:]
        panelLookups = panelLookups.filter { _, lookup in
            if case .complete = lookup { return true }
            return false
        }
        updatePanelDetection()
    }

    private func applyPanelEntry() {
        guard isPanelZoomEnabled, supportsPanelZoom, let forward = panelEntryForward, panelFocus == nil else { return }
        panelEntryForward = nil
        if let entry = ComicPanelStep.entryPanel(count: displayPanels(at: currentPage).count, forward: forward) {
            panelFocus = PanelFocus(page: currentPage, index: entry)
        }
    }

    private func observeAIFeatures() {
        withObservationTracking {
            _ = effectiveAIFeatures
        } onChange: { [weak self] in
            // Observation fires before the write; read the new value back on the actor.
            Task { @MainActor [weak self] in
                guard let self, active else { return }
                observeAIFeatures()
                aiFeaturesDidChange()
            }
        }
    }

    /// Importing, replacing or deleting the panel model, and super-resolution pausing or resuming.
    private func observeAIRuntime() {
        withObservationTracking {
            _ = OnDemandMLModelStore.shared.installed(.panelSegmentation)?.id
            _ = ComicSuperResolutionService.shared.isRunnable
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, active else { return }
                observeAIRuntime()
                aiRuntimeDidChange()
            }
        }
    }

    private func aiRuntimeDidChange() {
        let modelID = OnDemandMLModelStore.shared.installed(.panelSegmentation)?.id
        if modelID != panelModelID {
            panelModelID = modelID
            // Rectangle results stay right; anything that depended on the model is asked again.
            let stale = panelLookups.compactMap { index, lookup -> Int? in
                if case let .complete(detection) = lookup, detection.source == .rectangles { return nil }
                return index
            }
            for index in stale {
                panelLookups[index] = nil
                panelTasks.removeValue(forKey: index)?.cancel()
            }
            for task in panelTasks.values { task.cancel() }
            panelTasks = [:]
            if let focus = panelFocus, stale.contains(focus.page) { panelFocus = nil }
            updatePanelDetection()
        }
        let runnable = ComicSuperResolutionService.shared.isRunnable
        if runnable, !srWasRunnable { requestVisibleEnhancements() }
        srWasRunnable = runnable
    }

    /// Enhances the displayed originals that have no enhancement yet, reusing their bitmaps.
    private func requestVisibleEnhancements() {
        for (index, image) in pages {
            if case let .ready(page) = image, let target = pageTargets[index] {
                requestEnhancement(of: page, at: index, for: target)
            }
        }
    }

    private func aiFeaturesDidChange() {
        let next = effectiveAIFeatures
        let previous = appliedAIFeatures
        appliedAIFeatures = next
        if next.panelZoom != previous.panelZoom {
            clearPanelFocus()
            if next.panelZoom {
                updatePanelDetection()
            } else {
                for task in panelTasks.values { task.cancel() }
                panelTasks = [:]
            }
        }
        guard next.superResolution != previous.superResolution else { return }
        if next.superResolution {
            requestVisibleEnhancements()
        } else {
            for running in enhancing.values { running.task.cancel() }
            enhancing = [:]
            // Enhanced bitmaps go; the originals come back from the page cache or a new decode.
            let enhanced = enhancedPages
            for index in enhanced { removeDisplayedPage(at: index) }
            if !enhanced.isEmpty { scheduleReload() }
        }
    }

    /// Starts super-resolution for a displayed page when it is enabled and the page is shown
    /// larger than it was decoded (a low-resolution source).
    private func requestEnhancement(of page: DecodedComicPage, at index: Int, for decodedTarget: ComicDecodeTarget) {
        guard isSuperResolutionEnabled, !page.isCorrectionFallback, !enhancedPages.contains(index),
              enhancing[index]?.source !== page.image,
              decodedTarget.correction == window?.target.correction,
              let archive, let bitmap = page.image.cgImage else { return }
        let service = ComicSuperResolutionService.shared
        enhancing.removeValue(forKey: index)?.task.cancel()
        let viewport = AISize(width: Double(decodedTarget.pixelWidth), height: Double(decodedTarget.pixelHeight))
        let decoded = AISize(width: Double(bitmap.width), height: Double(bitmap.height))
        let source = AISize(width: Double(page.pixelSize.width), height: Double(page.pixelSize.height))
        let widthOnly = decodedTarget.fitMode == .fitWidth || decodedTarget.limitsWidth
        guard SRApplicability.shouldEnhance(source: source, decoded: decoded, viewport: viewport, fitsWidthOnly: widthOnly)
        else { return }
        let scale = OnDemandMLModelStore.shared.installed(.superResolution)?.scale ?? 2
        let output = SRApplicability.outputSize(
            decoded: decoded, modelScale: scale, viewport: viewport, fitsWidthOnly: widthOnly,
            maxPixels: Double(ComicImageDecoder.maxDecodedPixels)
        )
        let correction = decodedTarget.correction
        let baseKey = "\(cachePrefix)#\(index)#\(archive.pages[index].path)#\(bitmap.width)x\(bitmap.height)"
        let request = ComicSRRequest(
            source: SRImage(image: bitmap), key: correction == .off ? baseKey : "\(baseKey)#\(correction.rawValue)",
            bookID: session?.selection.book.id, persistent: correction == .off && persistsAIResults,
            outputWidth: output.width, outputHeight: output.height
        )
        let original = page.image
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard self?.isSuperResolutionEnabled == true else {
                self?.enhancing[index] = nil
                return
            }
            let outcome = await service.enhance(request)
            guard !Task.isCancelled, let self, enhancing[index]?.source === original else { return }
            enhancing[index] = nil
            guard isSuperResolutionEnabled else { return }
            switch outcome {
            case let .enhanced(result):
                applyEnhancement(result.image, at: index, replacing: original, for: decodedTarget)
            case .paused:
                guard active, case let .ready(current)? = pages[index], current.image === original,
                      pageTargets[index] == decodedTarget else { return }
                if service.isRunnable {
                    // The resume sweep may already have skipped this page while it was registered.
                    requestEnhancement(of: current, at: index, for: decodedTarget)
                } else {
                    srWasRunnable = false
                }
            case .failed:
                break
            }
        }
        enhancing[index] = (original, task)
    }

    /// Swaps the displayed bitmap for its enhanced version when the page still shows that
    /// bitmap and the enhanced one fits the byte ledger; otherwise the original stays.
    private func applyEnhancement(_ bitmap: CGImage, at index: Int, replacing original: UIImage, for decodedTarget: ComicDecodeTarget) {
        guard active, case let .ready(current)? = pages[index], current.image === original,
              pageTargets[index] == decodedTarget, let enhanced = current.enhanced(with: bitmap) else { return }
        let key = ComicImagePipeline.enhancedCacheKey(prefix: cachePrefix, index: index, target: decodedTarget)
        var proposal = displayedBitmaps
        if let old = pageKeys[index] { proposal[old] = nil }
        proposal[key] = enhanced
        guard ComicPageCache.shared.pin(proposal) else { return }
        croppedPages[index] = nil
        pages[index] = .ready(enhanced)
        pageKeys[index] = key
        enhancedPages.insert(index)
        if index == currentPage, panelLookups[index] == nil { updatePanelDetection() }
    }
}
