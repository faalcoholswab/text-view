import ArchiveKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Observation
import ReaderCore
import UIKit

/// What a page is decoded for: the on-screen pixel viewport and how the page is fitted into it.
struct ComicDecodeTarget: Equatable, Sendable {
    let pixelWidth: Int
    private(set) var pixelHeight: Int
    let fitMode: ComicFitMode
    /// Vertical reading never shows a page wider than the viewport.
    let limitsWidth: Bool
    let displayScale: CGFloat
    let decodeScale: Double
    /// Margins are detected while decoding unless this is `.off`.
    let marginMode: ComicMarginCropMode
    let correction: ComicImageCorrectionPreset

    // Fit-width decoding depends on width alone, but layout and AI still use the actual viewport.
    private var bitmapIdentity: Self {
        var identity = self
        if fitMode == .fitWidth { identity.pixelHeight = 0 }
        return identity
    }

    func hasSameBitmap(as other: Self?) -> Bool {
        bitmapIdentity == other?.bitmapIdentity
    }

    var cacheKey: String {
        "\(pixelWidth)x\(bitmapIdentity.pixelHeight)|\(fitMode.rawValue)|\(limitsWidth)|\(displayScale)|\(decodeScale)|\(marginMode.rawValue)|\(correction.rawValue)"
    }

    func scaledForDecoding(by scale: Double, correction: ComicImageCorrectionPreset) -> Self {
        Self(pixelWidth: pixelWidth, pixelHeight: pixelHeight, fitMode: fitMode,
             limitsWidth: limitsWidth, displayScale: displayScale, decodeScale: scale,
             marginMode: marginMode, correction: correction)
    }

    /// Longest decoded side for an oriented source size: never upscales, never exceeds the hard caps.
    func maxPixelSize(for image: CGSize) -> Int {
        let width = max(image.width, 1)
        let height = max(image.height, 1)
        var scale: CGFloat
        switch fitMode {
        case .fitScreen: scale = min(CGFloat(pixelWidth) / width, CGFloat(pixelHeight) / height)
        case .fitWidth: scale = CGFloat(pixelWidth) / width
        // Native-size mode still goes through the thumbnail decoder and safety caps.
        case .original: scale = limitsWidth ? CGFloat(pixelWidth) / width : 1
        }
        scale = min(scale, 1)
        var longest = max(width, height) * scale
        let area = (width * scale) * (height * scale)
        if area > ComicImageDecoder.maxDecodedPixels {
            longest = (longest * (ComicImageDecoder.maxDecodedPixels / area).squareRoot()).rounded(.down)
        }
        let capped = min(longest, ComicImageDecoder.maxDecodedSide)
        return max(1, Int((capped * CGFloat(decodeScale)).rounded(.up)))
    }
}

/// A decoded, display-ready page. Immutable after creation, so sharing across tasks is safe.
struct DecodedComicPage: @unchecked Sendable {
    let image: UIImage
    /// Oriented pixel size of the source image, used for layout independent of the decoded size.
    let pixelSize: CGSize
    /// The cache cost of the display bitmap and any separately retained original.
    let cost: Int
    /// Raw blank margins found while decoding, when margin cropping is on.
    var margins: ComicCropInsets? = nil
    var uncorrectedBitmap: CGImage? = nil
    var isCorrectionFallback = false

    var panelBitmap: CGImage? { uncorrectedBitmap ?? image.cgImage }

    /// The page trimmed to `insets`. The crop shares the decoded bitmap, so it costs no extra memory;
    /// `pixelSize` becomes the cropped share of the source size.
    func cropped(to insets: ComicCropInsets) -> DecodedComicPage? {
        guard !insets.isZero, let source = image.cgImage else { return nil }
        let rect = ComicMarginCropMath.rect(for: insets)
        let width = CGFloat(source.width)
        let height = CGFloat(source.height)
        let pixels = CGRect(
            x: CGFloat(rect.x) * width, y: CGFloat(rect.y) * height,
            width: CGFloat(rect.width) * width, height: CGFloat(rect.height) * height
        ).integral
        guard pixels.width >= 1, pixels.height >= 1, let trimmed = source.cropping(to: pixels) else { return nil }
        return DecodedComicPage(
            image: UIImage(cgImage: trimmed, scale: image.scale, orientation: .up),
            pixelSize: CGSize(width: pixelSize.width * CGFloat(rect.width), height: pixelSize.height * CGFloat(rect.height)),
            cost: cost, margins: margins, uncorrectedBitmap: uncorrectedBitmap, isCorrectionFallback: isCorrectionFallback
        )
    }
}

extension DecodedComicPage {
    /// The same page drawn from an AI-enhanced bitmap (super-resolution or the sharpen fallback):
    /// source size and margins carry over, the cost follows the new bitmap. Nil when the bitmap
    /// would exceed the decoder's per-page cap.
    func enhanced(with bitmap: CGImage) -> DecodedComicPage? {
        guard bitmap.comicBitmapCost <= ComicImageDecoder.maxDecodedBytes else { return nil }
        let original = panelBitmap
        return DecodedComicPage(
            image: UIImage(cgImage: bitmap, scale: image.scale, orientation: .up),
            pixelSize: pixelSize, cost: bitmap.comicBitmapCost + (original?.comicBitmapCost ?? 0),
            margins: margins, uncorrectedBitmap: original, isCorrectionFallback: isCorrectionFallback
        )
    }
}

private extension CGImage {
    var comicBitmapCost: Int { bytesPerRow * height }
}

enum ComicPageImage: Sendable {
    case ready(DecodedComicPage)
    case failed
    /// A visible remote page could not be read; snapshot invalidation is reported by the reader.
    case remoteUnavailable(String)

    var isCorrectionFallback: Bool {
        if case let .ready(page) = self { return page.isCorrectionFallback }
        return false
    }
}

/// The app-wide comic cache: one byte ledger for every comic bitmap in memory, in three tiers:
/// 1. visible pages — bitmaps the viewer displays (`pin`), counted here although the viewer holds
///    them, and never evicted to make room;
/// 2. prefetch ring — speculative and recently shown bitmaps, evicted oldest first, except the
///    ring keys a caller protects (the pages a turn needs next);
/// 3. crop metadata — detected page margins, tiny, kept across memory warnings.
/// A page that is both displayed and cached under the same key is counted once.
@MainActor
final class ComicPageCache {
    /// Bitmaps are dropped on memory warnings; everything is cleared whenever a comic viewer closes.
    static let shared = ComicPageCache()

    /// `physicalMemory / 32`, clamped to 32–192 MB.
    static let byteBudget: Int = {
        let megabyte: UInt64 = 1_024 * 1_024
        let share = ProcessInfo.processInfo.physicalMemory / 32
        return Int(min(max(share, 32 * megabyte), 192 * megabyte))
    }()
    private static let maxMarginEntries = 4_096

    private var bitmaps: [String: DecodedComicPage] = [:]
    /// Bitmap keys, least recently used first.
    private var recent: [String] = []
    /// Keys the pipeline is decoding or delivering for the screen; kept until the next call.
    private var visibleKeys: Set<String> = []
    /// The viewer's displayed bitmaps by key.
    private var pinned: [String: DecodedComicPage] = [:]
    private var margins: [String: ComicCropInsets] = [:]
    private var marginOrder: [String] = []

    private init() {}

    func page(for key: String) -> DecodedComicPage? {
        if let page = bitmaps[key] {
            touch(key)
            return page
        }
        return pinned[key]
    }

    /// Marks which keys are on screen; they form the visible tier until the next call.
    func setVisible(_ keys: Set<String>) {
        visibleKeys = keys
    }

    /// Bytes of the displayed bitmaps alone.
    var pinnedCost: Int { pinned.values.reduce(0) { $0 + $1.cost } }

    /// Makes `pages` the displayed tier, evicting cached bitmaps (speculative ones first, then
    /// those wanted on screen, oldest first) until the ledger fits the budget. Returns false,
    /// changing nothing, when the displayed bitmaps alone exceed it.
    @discardableResult
    func pin(_ pages: [String: DecodedComicPage]) -> Bool {
        let budget = Self.byteBudget
        guard pages.values.reduce(0, { $0 + $1.cost }) <= budget else { return false }
        pinned = pages
        var total = totalCost
        guard total > budget else { return true }
        let candidates = recent.filter { !visibleKeys.contains($0) } + recent.filter { visibleKeys.contains($0) }
        for candidate in candidates where total > budget {
            let freed = cachedOnlyCost(candidate)
            guard freed > 0 else { continue }
            removeBitmap(candidate)
            total -= freed
        }
        return true
    }

    /// Removing a displayed reference cannot grow the ledger or require an eviction.
    func unpin(_ key: String) {
        pinned[key] = nil
    }

    /// Adds a bitmap, evicting the oldest unprotected prefetch-ring entries first. Rejected when
    /// it cannot fit without evicting a displayed, visible or protected entry; rejecting changes nothing.
    func insert(_ page: DecodedComicPage, for key: String, preserving protectedKeys: Set<String>) {
        let budget = Self.byteBudget
        guard !page.isCorrectionFallback, page.cost <= budget else { return }
        let added = pinned[key]?.image === page.image ? 0 : page.cost
        var total = totalCost - cachedOnlyCost(key) + added
        var evicted: [String] = []
        for candidate in recent where total > budget {
            guard candidate != key, !visibleKeys.contains(candidate), !protectedKeys.contains(candidate) else { continue }
            let freed = cachedOnlyCost(candidate)
            guard freed > 0 else { continue }
            evicted.append(candidate)
            total -= freed
        }
        guard total <= budget else { return }
        for victim in evicted { removeBitmap(victim) }
        bitmaps[key] = page
        touch(key)
    }

    /// Every bitmap in the ledger, each allocation once.
    private var totalCost: Int {
        pinnedCost + bitmaps.keys.reduce(0) { $0 + cachedOnlyCost($1) }
    }

    /// What evicting `key` would free: nothing when the viewer displays the same bitmap.
    private func cachedOnlyCost(_ key: String) -> Int {
        guard let page = bitmaps[key] else { return 0 }
        return pinned[key]?.image === page.image ? 0 : page.cost
    }

    func margins(for key: String) -> ComicCropInsets? { margins[key] }

    func setMargins(_ insets: ComicCropInsets, for key: String) {
        if margins.updateValue(insets, forKey: key) == nil { marginOrder.append(key) }
        guard marginOrder.count > Self.maxMarginEntries else { return }
        let dropped = marginOrder.prefix(Self.maxMarginEntries / 4)
        for old in dropped { margins[old] = nil }
        marginOrder.removeFirst(dropped.count)
    }

    /// Memory warning: the cached bitmaps go; displayed ones stay counted, as does the crop metadata.
    func removeBitmaps() {
        bitmaps.removeAll()
        recent.removeAll()
    }

    func removeAll() {
        removeBitmaps()
        pinned.removeAll()
        visibleKeys.removeAll()
        margins.removeAll()
        marginOrder.removeAll()
    }

    private func touch(_ key: String) {
        if let index = recent.lastIndex(of: key) { recent.remove(at: index) }
        recent.append(key)
    }

    private func removeBitmap(_ key: String) {
        guard bitmaps.removeValue(forKey: key) != nil else { return }
        if let index = recent.firstIndex(of: key) { recent.remove(at: index) }
    }
}

/// ImageIO decoding that never materializes a full-size bitmap of a giant source.
enum ComicImageDecoder {
    /// Cap handed to `readEntry`; a single page bigger than this is shown as a placeholder.
    static let maxEntryBytes: UInt64 = 64 * 1_024 * 1_024
    static let maxDecodedSide: CGFloat = 8_192
    /// About 48 MB of RGBA per page.
    static let maxDecodedPixels: CGFloat = 12_000_000
    /// The actual bitmap cap also covers row padding and formats that use more than RGBA8.
    static let maxDecodedBytes = 48 * 1_024 * 1_024

    /// Import probe: decodes a tiny thumbnail to prove the bytes are a readable image.
    static func canDecode(_ data: Data) -> Bool {
        autoreleasepool {
            guard let source = makeSource(data) else { return false }
            return thumbnail(source, maxPixelSize: 64) != nil
        }
    }

    /// Returns nil when cancelled. Caching is left to the pipeline, which knows whether the result is still wanted.
    /// `knownMargins` (from the crop metadata tier) skips margin detection.
    static func decodePage(
        _ entry: ArchiveEntry, from reader: any ArchiveReading, target: ComicDecodeTarget, knownMargins: ComicCropInsets?
    ) -> ComicPageImage? {
        do {
            try Task.checkCancellation()
            let data = try reader.readEntry(id: entry.id, maxOutputBytes: maxEntryBytes)
            return decode(data, target: target, knownMargins: knownMargins)
        } catch is CancellationError {
            return nil
        } catch {
            return Task.isCancelled ? nil : .failed
        }
    }

    static func decodeRemotePage(
        _ entry: ArchiveEntry, from reader: any ArchiveReading, target: ComicDecodeTarget, knownMargins: ComicCropInsets?
    ) async -> ComicPageImage? {
        do {
            let data = try await RemoteRandomAccessByteSource.withBlockingIO {
                try reader.readEntry(id: entry.id, maxOutputBytes: ComicImageDecoder.maxEntryBytes)
            }
            return decode(data, target: target, knownMargins: knownMargins)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return nil }
            if let message = RemoteStreaming.transportMessage(for: error) { return .remoteUnavailable(message) }
            return .failed
        }
    }

    private static func decode(
        _ data: Data, target: ComicDecodeTarget, knownMargins: ComicCropInsets?
    ) -> ComicPageImage? {
        guard !Task.isCancelled else { return nil }
        let page = render(data, target: target, knownMargins: knownMargins)
        guard !Task.isCancelled else { return nil }
        return page.map { .ready($0) } ?? .failed
    }

    private static func render(_ data: Data, target: ComicDecodeTarget, knownMargins: ComicCropInsets?) -> DecodedComicPage? {
        autoreleasepool {
            guard let source = makeSource(data), let pixelSize = orientedPixelSize(source) else { return nil }
            let maxPixelSize = target.maxPixelSize(for: pixelSize)
            // Source creation and the metadata read can finish after a jump cancelled this task.
            guard !Task.isCancelled else { return nil }
            var bitmap = thumbnail(source, maxPixelSize: maxPixelSize)
            let initialCost = bitmap?.comicBitmapCost ?? 0
            if initialCost > maxDecodedBytes, !Task.isCancelled {
                // High-bit-depth sources may use more than four bytes per pixel. Downsample
                // again with room for padded rows rather than treating a valid page as damaged.
                bitmap = nil
                let ratio = (Double(maxDecodedBytes) / Double(initialCost)).squareRoot() * 0.9
                let smallerSize = max(1, Int(Double(maxPixelSize) * ratio))
                bitmap = thumbnail(source, maxPixelSize: smallerSize)
            }
            guard !Task.isCancelled, let image = bitmap else { return nil }
            guard image.comicBitmapCost <= maxDecodedBytes else { return nil }
            var margins = knownMargins
            if margins == nil, target.marginMode != .off, !Task.isCancelled {
                margins = ComicMarginDetector.insets(of: image, mode: target.marginMode)
            }
            guard !Task.isCancelled else { return nil }
            let rendered = target.correction.render(image, applying: correctedBitmap)
            return DecodedComicPage(
                image: UIImage(cgImage: rendered.display, scale: target.displayScale, orientation: .up),
                pixelSize: pixelSize,
                cost: rendered.display.comicBitmapCost + (rendered.separateOriginal?.comicBitmapCost ?? 0),
                margins: target.marginMode == .off ? nil : margins, uncorrectedBitmap: rendered.separateOriginal,
                isCorrectionFallback: rendered.isFallback
            )
        }
    }

    private static let correctionColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let correctionContext = CIContext(options: [
        .workingColorSpace: correctionColorSpace,
        .cacheIntermediates: false,
    ])

    private static func correctedBitmap(_ image: CGImage, tone: ComicImageCorrectionPreset.Tone) -> CGImage? {
        func vector(_ rgb: SIMD3<Double>) -> CIVector {
            CIVector(x: CGFloat(rgb.x), y: CGFloat(rgb.y), z: CGFloat(rgb.z), w: 0)
        }
        let input = CIImage(cgImage: image)
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = input
        matrix.rVector = vector(tone.red)
        matrix.gVector = vector(tone.green)
        matrix.bVector = vector(tone.blue)
        matrix.biasVector = vector(SIMD3(repeating: tone.bias))
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = matrix.outputImage
        guard let output = clamp.outputImage,
              let bitmap = correctionContext.createCGImage(output, from: input.extent, format: .RGBA8,
                                                          colorSpace: correctionColorSpace),
              bitmap.comicBitmapCost <= maxDecodedBytes else { return nil }
        return bitmap
    }

    private static func makeSource(_ data: Data) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return source
    }

    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Reads the header only; EXIF orientations 5–8 swap the displayed width and height.
    private static func orientedPixelSize(_ source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}

/// App-wide decode slots. A slot is held from before `readEntry` until ImageIO returns, so a
/// cancelled decode that is still inside a synchronous decode delays later work instead of
/// running beside it.
@MainActor
final class ComicDecodeSlots {
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(count: Int) {
        available = count
    }

    /// Returns false, holding no slot, when the waiting task is cancelled.
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in self.dropWaiter(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func dropWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

/// Decodes a window of pages with bounded parallelism. Each decode is its own task with a token:
/// a new window cancels only the decodes it no longer wants and re-orders the rest of its queue,
/// so a window that changes often (many short vertical pages scrolling by) never keeps cancelling
/// the visible pages' work. Only a decode still wanted by the current window, with its token
/// still registered, may add its page to the cache or deliver it.
@MainActor
final class ComicImagePipeline {
    static let maxConcurrentDecodes = 2
    /// Starting a new speculative decode leaves room for the screen. Existing flights may
    /// become speculative together on a cache hit; keep them until visible work needs capacity.
    private static let maxSpeculativeDecodes = maxConcurrentDecodes - 1
    private static let slots = ComicDecodeSlots(count: maxConcurrentDecodes)

    /// A decode dropped from the window this close to the new focus keeps running for the cache
    /// instead of being cancelled, so turning back and forth never decodes the same page twice.
    private static let orphanReach = 3

    private struct Job: Sendable {
        let index: Int
        let entry: ArchiveEntry
        let key: String
        /// Crop-metadata tier key, nil while margin cropping is off.
        let marginKey: String?
        let knownMargins: ComicCropInsets?
    }

    private struct Running {
        let token: Int
        let job: Job
        let task: Task<Void, Never>

        var index: Int { job.index }
        var key: String { job.key }
    }

    /// Wanted pages not started yet, with the highest priority at the end.
    private var queue: [Job] = []
    /// Started decodes of the current window by index; a cancelled one is removed at once.
    private var running: [Int: Running] = [:]
    /// Started decodes no longer in the window, by cache key. Their result only fills the cache,
    /// and a window that wants the key again adopts the decode instead of starting another one.
    private var orphans: [String: Running] = [:]
    private var visible: Set<Int> = []
    private var focus = 0
    private var prefetchKeys: [String] = []
    // Do not repeatedly decode a speculative page the byte limit evicted while it was off screen.
    private var finishedPrefetches: Set<Int> = []
    private var cachesResults = true
    private var target: ComicDecodeTarget?
    private var reader: (any ArchiveReading)?
    private var isRemote = false
    private var deliver: (@MainActor (Int, ComicPageImage) -> Void)?
    private var nextToken = 0
    private var isClosed = false
    private var inBackground = false
    private var memoryCooldown: Task<Void, Never>?
    private var scrollCooldown: Task<Void, Never>?
    private var lastFastScroll: ContinuousClock.Instant?
    private var policyChanged: (@MainActor () -> Void)?
    private let resourceNotifications = ResourceNotifications()

    var allowsCaching: Bool { memoryCooldown == nil }
    var allowsPrefetch: Bool {
        !inBackground && memoryCooldown == nil && scrollCooldown == nil
            && !ReaderPowerPolicy.shared.reduced
    }

    func observeResources(onChange: @escaping @MainActor () -> Void) {
        policyChanged = onChange
        observePowerPolicy()
        resourceNotifications.observe(UIApplication.didReceiveMemoryWarningNotification) { [weak self] in
            self?.pauseForMemoryWarning()
        }
    }

    private func observePowerPolicy() {
        withObservationTracking {
            _ = ReaderPowerPolicy.shared.assessment
        } onChange: { [weak self] in
            // Observation fires before the write. Read the published policy when back on the actor.
            Task { @MainActor [weak self] in
                guard let self, !isClosed else { return }
                observePowerPolicy()
                policyChanged?()
            }
        }
    }

    func setBackground(_ background: Bool) {
        guard background != inBackground else { return }
        inBackground = background
        policyChanged?()
    }

    func noteFastScroll() {
        let clock = ContinuousClock()
        lastFastScroll = clock.now
        guard scrollCooldown == nil else { return }
        scrollCooldown = Task { [weak self] in
            while let last = self?.lastFastScroll {
                let resumeAt = last.advanced(by: .milliseconds(250))
                if clock.now < resumeAt {
                    do { try await clock.sleep(until: resumeAt) } catch { return }
                } else {
                    self?.lastFastScroll = nil
                    self?.scrollCooldown = nil
                    self?.policyChanged?()
                    return
                }
            }
        }
        policyChanged?()
    }

    private func pauseForMemoryWarning() {
        ComicPageCache.shared.removeBitmaps()
        cancelOrphans()
        memoryCooldown?.cancel()
        // UIKit sends warnings, but not a recovery notification. Only retry after a quiet period.
        memoryCooldown = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            memoryCooldown = nil
            policyChanged?()
        }
        policyChanged?()
    }

    private final class ResourceNotifications {
        private var tokens: [NSObjectProtocol] = []

        @MainActor
        func observe(_ name: Notification.Name, handler: @escaping @MainActor @Sendable () -> Void) {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler() }
            })
        }

        func removeAll() {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
            tokens.removeAll()
        }

        deinit { removeAll() }
    }

    /// Focus first, then actual visible pages, then two neighbours ahead and one behind.
    /// Direction is in document order (larger indices are forward, including in RTL).
    static func window(focus: Int, visible: Set<Int>, count: Int, forward: Bool, prefetch: Bool) -> [Int] {
        var order = [focus]
        order += visible.filter { $0 != focus }.sorted {
            let left = abs($0 - focus)
            let right = abs($1 - focus)
            if left != right { return left < right }
            return forward ? $0 > $1 : $0 < $1
        }
        if prefetch, let first = visible.min(), let last = visible.max() {
            let neighbours = forward ? [last + 1, last + 2, first - 1] : [first - 1, first - 2, last + 1]
            order += neighbours.filter { (0..<count).contains($0) }
        }
        return order
    }

    /// The bitmap key of page `index` decoded for `target`; the viewer pins displayed pages by it.
    static func cacheKey(prefix: String, index: Int, target: ComicDecodeTarget) -> String {
        "\(prefix)#\(index)#\(target.cacheKey)"
    }

    /// The key an enhanced replacement of that bitmap is pinned under. Enhanced bitmaps are
    /// display-only: they are never added to the prefetch ring, so turning back decodes the
    /// original and enhances it again from the enhancement caches.
    static func enhancedCacheKey(prefix: String, index: Int, target: ComicDecodeTarget) -> String {
        cacheKey(prefix: prefix, index: index, target: target) + "#enhanced"
    }

    func load(
        window: [Int], visible: Set<Int>, cachesResults: Bool, reader: any ArchiveReading, pages: [ArchiveEntry],
        target: ComicDecodeTarget, keyPrefix: String, isRemote: Bool,
        skipping current: Set<Int>, deliver: @escaping @MainActor (Int, ComicPageImage) -> Void
    ) {
        guard !isClosed else { return }
        if !target.hasSameBitmap(as: self.target) { cancel() }
        self.target = target
        self.reader = reader
        self.isRemote = isRemote
        self.deliver = deliver
        self.visible = visible
        self.cachesResults = cachesResults
        func key(for index: Int) -> String { Self.cacheKey(prefix: keyPrefix, index: index, target: target) }
        func marginKey(for index: Int) -> String? {
            target.marginMode == .off ? nil : "\(keyPrefix)#\(index)#\(target.marginMode.rawValue)"
        }
        let cache = ComicPageCache.shared
        cache.setVisible(Set(visible.map { key(for: $0) }))
        let speculative = window.filter { !visible.contains($0) }
        let keys = speculative.map { key(for: $0) }
        if keys.first != prefetchKeys.first, let nearest = speculative.first {
            // A page previously refused at a lower priority can now displace other entries.
            finishedPrefetches.remove(nearest)
        }
        prefetchKeys = keys
        let wanted = Set(window).subtracting(current)
        let focus = window.first ?? 0
        self.focus = focus
        let keepsOrphans = cachesResults && allowsPrefetch
        // Orphans are speculative work: every window revalidates them, and a wanted one is adopted below.
        for (key, orphan) in orphans where !wanted.contains(orphan.index)
            && (!keepsOrphans || abs(orphan.index - focus) > Self.orphanReach) {
            orphan.task.cancel()
            orphans[key] = nil
        }
        for (index, decode) in running where !wanted.contains(index) {
            running[index] = nil
            if keepsOrphans, abs(index - focus) <= Self.orphanReach,
               orphans.count < Self.maxSpeculativeDecodes, orphans[decode.key] == nil {
                orphans[decode.key] = decode
            } else {
                decode.task.cancel()
            }
        }
        finishedPrefetches.formIntersection(wanted)
        queue.removeAll(keepingCapacity: true)
        for index in window where wanted.contains(index) && running[index] == nil {
            let key = key(for: index)
            if let orphan = orphans.removeValue(forKey: key) {
                running[index] = orphan
                continue
            }
            let onScreen = visible.contains(index)
            if !onScreen, finishedPrefetches.contains(index) { continue }
            if cachesResults, let page = cache.page(for: key) {
                if !onScreen { finishedPrefetches.insert(index) }
                deliver(index, .ready(page))
            } else {
                let marginKey = marginKey(for: index)
                queue.append(Job(
                    index: index, entry: pages[index], key: key, marginKey: marginKey,
                    knownMargins: marginKey.flatMap { cache.margins(for: $0) }
                ))
            }
        }
        queue.reverse()
        pump()
    }

    /// Cancels every queued and running decode; results that still finish are dropped.
    private func cancel() {
        queue = []
        prefetchKeys.removeAll()
        finishedPrefetches.removeAll()
        for decode in running.values { decode.task.cancel() }
        running = [:]
        cancelOrphans()
    }

    private func cancelOrphans() {
        for decode in orphans.values { decode.task.cancel() }
        orphans = [:]
    }

    /// No later result is delivered or cached, even from decodes that finish after this.
    func close() {
        isClosed = true
        resourceNotifications.removeAll()
        memoryCooldown?.cancel()
        scrollCooldown?.cancel()
        memoryCooldown = nil
        scrollCooldown = nil
        lastFastScroll = nil
        policyChanged = nil
        discardArchive()
    }

    func discardArchive() {
        cancel()
        deliver = nil
        reader = nil
    }

    private func pump() {
        guard !isClosed, let target, let reader else { return }
        let slots = Self.slots
        let isRemote = self.isRemote
        while let job = queue.last {
            let onScreen = visible.contains(job.index)
            let freeSlots = Self.maxConcurrentDecodes - running.count - orphans.count
            if freeSlots <= 0 {
                // The queue only contains jobs that missed in-memory lookup and have no flight
                // to join. A cache hit cannot evict a flight that a reversal could adopt.
                let center = self.focus
                guard let victim = ComicDecodePreemption.victim(
                    visibleDecodeQueued: onScreen, freeSlots: freeSlots,
                    hasVisibleFlight: running.keys.contains(where: visible.contains),
                    orphan: orphans.values.max(by: { abs($0.index - center) < abs($1.index - center) }),
                    prefetch: lowestPriorityPrefetch()
                ) else { break }
                if orphans.removeValue(forKey: victim.key) == nil {
                    running[victim.index] = nil
                    if !finishedPrefetches.contains(victim.index) {
                        let higherPriority = prefetchKeys.prefix { $0 != victim.key }
                        let insertion = queue.firstIndex {
                            visible.contains($0.index) || higherPriority.contains($0.key)
                        } ?? queue.endIndex
                        queue.insert(victim.job, at: insertion)
                    }
                }
                victim.task.cancel()
                continue
            }
            let speculative = running.keys.filter { !visible.contains($0) }.count + orphans.count
            // Leave capacity for visible pages instead of filling both slots speculatively.
            if !onScreen, speculative >= Self.maxSpeculativeDecodes { break }
            queue.removeLast()
            nextToken += 1
            let token = nextToken
            // Registered before the task can run: both happen on the main actor.
            running[job.index] = Running(token: token, job: job, task: Task { @MainActor [weak self] in
                let image = await Self.decode(job, reader: reader, target: target, slots: slots, isRemote: isRemote)
                self?.finish(job, token: token, image: image)
            })
        }
    }

    private func lowestPriorityPrefetch() -> Running? {
        for key in prefetchKeys.reversed() {
            if let flight = running.values.first(where: { $0.key == key }) { return flight }
        }
        return nil
    }

    /// Runs off the main actor. The slot is held from before `readEntry` until ImageIO returns,
    /// so a cancelled decode still inside ImageIO delays later work instead of running beside it.
    private nonisolated static func decode(
        _ job: Job, reader: any ArchiveReading, target: ComicDecodeTarget, slots: ComicDecodeSlots, isRemote: Bool
    ) async -> ComicPageImage? {
        guard await slots.acquire() else { return nil }
        let image: ComicPageImage?
        if isRemote {
            image = await ComicImageDecoder.decodeRemotePage(job.entry, from: reader, target: target,
                                                            knownMargins: job.knownMargins)
        } else {
            image = ComicImageDecoder.decodePage(job.entry, from: reader, target: target, knownMargins: job.knownMargins)
        }
        await slots.release()
        return image
    }

    private func finish(_ job: Job, token: Int, image: ComicPageImage?) {
        guard !isClosed else { return }
        let cache = ComicPageCache.shared
        if running[job.index]?.token == token {
            running[job.index] = nil
            if !Task.isCancelled, let image {
                if case let .ready(page) = image {
                    if let marginKey = job.marginKey, let margins = page.margins { cache.setMargins(margins, for: marginKey) }
                    if cachesResults {
                        // Displayed images are already held by the viewer. Even a late visible
                        // decode must not evict the ahead page that a turn will need.
                        let protected = Set(prefetchKeys.prefix { $0 != job.key })
                        cache.insert(page, for: job.key, preserving: protected)
                    }
                }
                if !visible.contains(job.index) { finishedPrefetches.insert(job.index) }
                deliver?(job.index, image)
            }
        } else if orphans[job.key]?.token == token {
            orphans[job.key] = nil
            if !Task.isCancelled, case let .ready(page)? = image {
                if let marginKey = job.marginKey, let margins = page.margins { cache.setMargins(margins, for: marginKey) }
                if cachesResults { cache.insert(page, for: job.key, preserving: Set(prefetchKeys)) }
            }
        } else {
            // A cancelled, replaced or closed decode is no longer registered under its token.
            return
        }
        pump()
    }
}
