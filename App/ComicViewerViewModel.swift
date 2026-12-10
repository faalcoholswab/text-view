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
    private(set) var currentPage = 0
    private(set) var scrollID: Int?
    private(set) var layout: ComicReadingDirection?
    private(set) var plan = ComicSpreadPlanner(
        pageCount: 0, spreads: false, coverPageAlone: true, widePageAlone: true, direction: .leftToRight
    )
    private(set) var pagerRevision = 0
    private(set) var scrollRequest: ScrollRequest?

    struct ScrollRequest: Equatable {
        let anchor: Int
        let token: Int
    }

    func isActive(_ request: ScrollRequest) -> Bool {
        request == scrollRequest && request.token == jumpToken
    }
    private(set) var pageMargins: [Int: ComicCropInsets] = [:]
    private(set) var cropRules = CropRules(mode: .off, matchesNeighbours: true)
    private(set) var pages: [Int: ComicPageImage] = [:]
    private(set) var hasVisibleDecodeFailure = false
    private(set) var pixelSizes: [Int: CGSize] = [:]
    private(set) var isLoading = true
    private(set) var loadError: String?
    private(set) var isPanLocked = false
    private var visiblePageIndices: Set<Int> = []

    @ObservationIgnored private var archive: ComicArchive?
    private let pipeline = ComicImagePipeline()
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var openGeneration = 0
    @ObservationIgnored private var target: ComicDecodeTarget?
    @ObservationIgnored private var pageTargets: [Int: ComicDecodeTarget] = [:]
    @ObservationIgnored private var pageKeys: [Int: String] = [:]
    @ObservationIgnored private var deferredBitmapCosts: [Int: Int] = [:]
    @ObservationIgnored private var memoryScale = 1.0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var viewportSize: CGSize = .zero
    @ObservationIgnored private var frames: [Int: CGRect] = [:]
    @ObservationIgnored private var renderedFinalPage: (screenPages: [Int], frame: CGRect)?
    @ObservationIgnored private var scrollMotion: [Int: ScrollMotion] = [:]
    private var pendingJump: PendingJump?
    @ObservationIgnored private var arrival: Int?
    @ObservationIgnored private var jumpToken = 0
    @ObservationIgnored private var jumpTimeout: Task<Void, Never>?
    @ObservationIgnored private var window: DecodeWindow?
    @ObservationIgnored private var movingForward = true
    @ObservationIgnored private var displayConfirmed = false
    private var spreadRules = SpreadRules(
        spreads: false, coverPageAlone: true, widePageAlone: true, direction: .leftToRight
    )
    @ObservationIgnored private var croppedPages: [Int: CroppedPage] = [:]
    @ObservationIgnored private var replanScheduled = false
    @ObservationIgnored private var reloadScheduled = false
    @ObservationIgnored private var reloadRequested = false

    private var panelLookups: [Int: ComicPanelLookup] = [:]
    private(set) var panelFocus: PanelFocus?
    @ObservationIgnored private var panelTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var panelEntryForward: Bool?
    @ObservationIgnored private var enhancing: [Int: (source: UIImage, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var enhancedPages: Set<Int> = []
    private var aiProAccess: ProAccessStore?
    @ObservationIgnored private var appliedAIFeatures = (panelZoom: false, superResolution: false)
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

    private struct PendingJump {
        let page: Int
        let anchor: Int
        let token: Int
        var awaitsLayout = false
        var retargeted = false
    }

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

    func unit(of page: Int) -> Int { plan.anchorPage(forPage: page) ?? page }
    var currentUnit: Int { unit(of: currentPage) }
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

    func slotDistance(to page: Int) -> Int {
        guard let target = plan.slotIndex(forPage: page) else { return abs(page - currentPage) }
        return abs(target - currentSlot)
    }

    func displayImage(at index: Int) -> ComicPageImage? {
        guard !enhancedPages.contains(index) || isSuperResolutionEnabled else { return nil }
        guard case let .ready(page)? = pages[index] else {
            croppedPages[index] = nil
            return pages[index]
        }
        guard let insets = cropInsets(at: index) else {
            croppedPages[index] = nil
            return .ready(page)
        }
        if let memo = croppedPages[index], memo.source === page.image, memo.insets == insets { return .ready(memo.page) }
        guard let cropped = page.cropped(to: insets) else { return .ready(page) }
        croppedPages[index] = CroppedPage(source: page.image, insets: insets, page: cropped)
        return .ready(cropped)
    }

    func displayPixelSize(at index: Int) -> CGSize? {
        guard let size = pixelSizes[index] else { return nil }
        guard let insets = cropInsets(at: index) else { return size }
        let rect = ComicMarginCropMath.rect(for: insets)
        return CGSize(width: size.width * CGFloat(rect.width), height: size.height * CGFloat(rect.height))
    }

    private func cropInsets(at index: Int) -> ComicCropInsets? {
        guard cropRules.mode != .off, pageMargins[index] != nil else { return nil }
        if vertical {
            guard let crop = pageCrop(at: index) else { return nil }
            let insets = ComicMarginCropMath.horizontalOnly(crop)
            return insets.isZero ? nil : insets
        }
        guard cropRules.matchesNeighbours else {
            let insets = ComicMarginCropMath.clamped(pageMargins[index] ?? .zero)
            return insets.isZero ? nil : insets
        }
        let partners = slotPages(unit(of: index)).filter { pageMargins[$0] != nil }
        let crops = partners.compactMap(pageCrop(at:))
        guard crops.count == partners.count, let position = partners.firstIndex(of: index) else { return nil }
        let insets = ComicMarginCropMath.unifiedCrops(crops)[position]
        return insets.isZero ? nil : insets
    }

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

    func updateViewport(_ size: CGSize, scale: CGFloat, comic: ViewerSettings.Comic, allowsSpreads: Bool) {
        guard canNavigate, size.width >= 1, size.height >= 1, scale > 0 else { return }
        let direction = comic.readingDirection
        if viewportSize != size || target?.fitMode != comic.fitMode { memoryScale = 1 }
        if viewportSize != size { scrollMotion.removeAll() }
        viewportSize = size
        let crop = CropRules(mode: comic.marginCropMode, matchesNeighbours: comic.matchAdjacentCropScale)
        if crop != cropRules {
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
        let change: Replan
        if spreadRules != nextSpreadRules {
            spreadRules = nextSpreadRules
            change = replan()
        } else {
            change = .unchanged
        }
        if direction != layout {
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
        target = next
        prefetch()
    }

    func didReportPosition(_ id: Int?) {
        if scrollID != id { scrollID = id }
        guard let id, var jump = pendingJump, id != jump.anchor, !jump.retargeted else { return }
        jump.retargeted = true
        pendingJump = jump
        let page = jump.anchor
        let token = jump.token
        Task { @MainActor [weak self] in
            guard let self, active, pendingJump?.token == token, scrollID != page else { return }
            scrollID = page
        }
    }

    func pageFrame(_ index: Int, frame: CGRect?, revision: Int) {
        guard revision == pagerRevision, layout != nil, canNavigate, (0..<pageCount).contains(index) else { return }
        if let frame {
            guard frames[index] != frame else { return }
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

    func finalPageFrame(_ frame: CGRect?, screenPages: [Int], revision: Int) {
        guard revision == pagerRevision, canNavigate, plan.slots.last?.pages == screenPages else { return }
        renderedFinalPage = frame.map { (screenPages, $0) }
        confirmFinalPage()
    }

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

    func rememberJump(to page: Int, minimumScreens: Int = 0) {
        guard canNavigate, slotDistance(to: page) > minimumScreens else { return }
        jumpReturn.willJump(from: currentPage, at: ProcessInfo.processInfo.systemUptime)
    }

    func notePageTurn() {
        jumpReturn.didTurnPage()
    }

    func jump(toPage page: Int) {
        guard canNavigate, (0..<pageCount).contains(page) else { return }
        if page != currentPage {
            jumpReturn.willJump(from: currentPage, at: ProcessInfo.processInfo.systemUptime)
        }
        go(to: page)
    }

    func go(to page: Int) {
        guard canNavigate else { return }
        autoScroll.stop()
        let clamped = min(max(page, 0), pageCount - 1)
        jump(to: clamped)
        if clamped != currentPage { show(clamped) }
        prefetch()
    }

    func page(atOffset offset: Int) -> Int? {
        guard canNavigate, let slot = plan.slotIndex(forPage: currentPage) else { return nil }
        return plan.anchorPage(forSlot: slot + offset)
    }

    func page(towardLeft: Bool, direction: ComicReadingDirection) -> Int? {
        let forward = direction == .rightToLeft ? towardLeft : !towardLeft
        return page(atOffset: forward ? 1 : -1)
    }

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
                    await streamed.reader.onInvalidation { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.streamDidInvalidate(generation: generation)
                        }
                    }
                    openedArchive = streamed.archive
                } else { return }
                try Task.checkCancellation()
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
        let ratios: [Double?] = rules.spreads && rules.widePageAlone
            ? (0..<pageCount).map { page in pixelSizes[page].map { Double($0.width / max($0.height, 1)) } }
            : []
        return ComicSpreadPlanner(
            pageCount: pageCount, aspectRatios: ratios, spreads: rules.spreads,
            coverPageAlone: rules.coverPageAlone, widePageAlone: rules.widePageAlone, direction: rules.direction
        )
    }

    private enum Replan {
        case unchanged
        case reposition
        case rebuild
    }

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

    private func jump(to page: Int, reasserting: Bool = false) {
        let unit = self.unit(of: page)
        scrollMotion.removeAll()
        jumpToken += 1
        let token = jumpToken
        pendingJump = PendingJump(page: page, anchor: unit, token: token, awaitsLayout: reasserting)
        arrival = nil
        if scrollID != unit { scrollID = unit }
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
        evaluate()
    }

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
            arrival = measured == jump.anchor ? nil : measured
            settle(on: jump.anchor, page: jump.page)
        } else if let measured, measured != arrival {
            arrival = nil
            settle(on: measured)
        }
        prefetch()
        confirmDisplay()
        confirmFinalPage()
    }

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

    private func lands(_ page: Int, measured: Int) -> Bool {
        measured == page || (endVisible && frames[page] != nil)
    }

    private func settle(on unit: Int, page requested: Int? = nil) {
        let page = requested ?? (currentUnit == unit ? currentPage : unit)
        if page != currentPage {
            if requested == nil { jumpReturn.didTurnPage() }
            show(page)
        }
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
        let jumping = pendingJump != nil
        var demand = jumping ? [] : visiblePageIndices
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
        if case let .remoteUnavailable(message) = image {
            if window?.visible.contains(index) == true {
                showStreamFailure(message)
            }
            return
        }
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
            scheduleReload()
            if cache.pin(proposal) { return accept() }
        }
        let settled = focus.filter { $0 == index || decodedTarget.hasSameBitmap(as: pageTargets[$0]) }.count
        let largest = proposal.values.map(\.cost).max() ?? cost
        let required = proposal.values.reduce(0) { $0 + $1.cost } + (focus.count - settled) * largest
        let shrink = (Double(ComicPageCache.byteBudget) * 0.9 / Double(max(required, 1))).squareRoot()
        let scale = max(Self.minMemoryScale, memoryScale * min(shrink, 0.9))
        deferredBitmapCosts[index] = cost
        guard scale < memoryScale else { return false }
        memoryScale = scale
        deferredBitmapCosts[index] = nil
        scheduleReload()
        return false
    }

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
        if shown == currentUnit {
            session?.pageDidChange(anchor, pageCount: pageCount, showsFinalPage: true)
        }
        session?.didShowEnd()
    }
}

extension ComicViewerViewModel {
    private var persistsAIResults: Bool {
        guard let session else { return false }
        return !session.selection.book.isSecretVault
    }

    private func allowsAI(_ feature: ProFeature) -> Bool {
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

    func displayPanels(at index: Int) -> [AIRect] {
        guard case let .complete(detection)? = panelLookups[index], !detection.panels.isEmpty else { return [] }
        let ordered = ComicPanelLayout.ordered(detection.panels, direction: panelDirection)
        guard let insets = cropInsets(at: index) else { return ordered }
        let crop = ComicMarginCropMath.rect(for: insets)
        let frame = AIRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
        return ordered.compactMap { $0.reframed(into: frame)?.clampedToUnit() }
    }

    var isPanelSteppingActive: Bool {
        isPanelZoomEnabled && supportsPanelZoom && !displayPanels(at: currentPage).isEmpty
    }

    func panelZoomRect(forScreen unit: Int) -> AIRect? {
        guard isPanelZoomEnabled, unit == currentUnit, supportsPanelZoom,
              let panelFocus, panelFocus.page == currentPage else { return nil }
        let panels = displayPanels(at: currentPage)
        return panels.indices.contains(panelFocus.index) ? panels[panelFocus.index] : nil
    }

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

    func clearPanelFocus() {
        panelFocus = nil
        panelEntryForward = nil
    }

    private func updatePanelDetection() {
        guard isPanelZoomEnabled, let image = panelZoomBitmap else { return }
        let index = currentPage
        if let lookup = panelLookups[index] {
            if case .complete = lookup { applyPanelEntry() }
            return
        }
        guard panelTasks[index] == nil, let archive else { return }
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
            Task { @MainActor [weak self] in
                guard let self, active else { return }
                observeAIFeatures()
                aiFeaturesDidChange()
            }
        }
    }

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
            let enhanced = enhancedPages
            for index in enhanced { removeDisplayedPage(at: index) }
            if !enhanced.isEmpty { scheduleReload() }
        }
    }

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
