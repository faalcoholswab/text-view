import ArchiveKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Observation
import ReaderCore
import UIKit

struct ComicDecodeTarget: Equatable, Sendable {
    let pixelWidth: Int
    private(set) var pixelHeight: Int
    let fitMode: ComicFitMode
    let limitsWidth: Bool
    let displayScale: CGFloat
    let decodeScale: Double
    let marginMode: ComicMarginCropMode
    let correction: ComicImageCorrectionPreset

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

    func maxPixelSize(for image: CGSize) -> Int {
        let width = max(image.width, 1)
        let height = max(image.height, 1)
        var scale: CGFloat
        switch fitMode {
        case .fitScreen: scale = min(CGFloat(pixelWidth) / width, CGFloat(pixelHeight) / height)
        case .fitWidth: scale = CGFloat(pixelWidth) / width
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

struct DecodedComicPage: @unchecked Sendable {
    let image: UIImage
    let pixelSize: CGSize
    let cost: Int
    var margins: ComicCropInsets? = nil
    var uncorrectedBitmap: CGImage? = nil
    var isCorrectionFallback = false

    var panelBitmap: CGImage? { uncorrectedBitmap ?? image.cgImage }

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
    case remoteUnavailable(String)

    var isCorrectionFallback: Bool {
        if case let .ready(page) = self { return page.isCorrectionFallback }
        return false
    }
}

@MainActor
final class ComicPageCache {
    static let shared = ComicPageCache()

    static let byteBudget: Int = {
        let megabyte: UInt64 = 1_024 * 1_024
        let share = ProcessInfo.processInfo.physicalMemory / 32
        return Int(min(max(share, 32 * megabyte), 192 * megabyte))
    }()
    private static let maxMarginEntries = 4_096

    private var bitmaps: [String: DecodedComicPage] = [:]
    private var recent: [String] = []
    private var visibleKeys: Set<String> = []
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

    func setVisible(_ keys: Set<String>) {
        visibleKeys = keys
    }

    var pinnedCost: Int { pinned.values.reduce(0) { $0 + $1.cost } }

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

    func unpin(_ key: String) {
        pinned[key] = nil
    }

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

    private var totalCost: Int {
        pinnedCost + bitmaps.keys.reduce(0) { $0 + cachedOnlyCost($1) }
    }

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

enum ComicImageDecoder {
    static let maxEntryBytes: UInt64 = 64 * 1_024 * 1_024
    static let maxDecodedSide: CGFloat = 8_192
    static let maxDecodedPixels: CGFloat = 12_000_000
    static let maxDecodedBytes = 48 * 1_024 * 1_024

    static func canDecode(_ data: Data) -> Bool {
        autoreleasepool {
            guard let source = makeSource(data) else { return false }
            return thumbnail(source, maxPixelSize: 64) != nil
        }
    }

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
            guard !Task.isCancelled else { return nil }
            var bitmap = thumbnail(source, maxPixelSize: maxPixelSize)
            let initialCost = bitmap?.comicBitmapCost ?? 0
            if initialCost > maxDecodedBytes, !Task.isCancelled {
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

    private static func orientedPixelSize(_ source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}

// Keep the slot until synchronous ImageIO returns, even after cancellation.
@MainActor
final class ComicDecodeSlots {
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(count: Int) {
        available = count
    }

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

@MainActor
final class ComicImagePipeline {
    static let maxConcurrentDecodes = 2
    private static let maxSpeculativeDecodes = maxConcurrentDecodes - 1
    private static let slots = ComicDecodeSlots(count: maxConcurrentDecodes)

    private static let orphanReach = 3

    private struct Job: Sendable {
        let index: Int
        let entry: ArchiveEntry
        let key: String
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

    private var queue: [Job] = []
    private var running: [Int: Running] = [:]
    private var orphans: [String: Running] = [:]
    private var visible: Set<Int> = []
    private var focus = 0
    private var prefetchKeys: [String] = []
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
            // Observation fires before the write, so read the policy on the next actor turn.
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
        // UIKit has no memory-recovery notification; use a quiet period after warnings.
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

    static func cacheKey(prefix: String, index: Int, target: ComicDecodeTarget) -> String {
        "\(prefix)#\(index)#\(target.cacheKey)"
    }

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
            finishedPrefetches.remove(nearest)
        }
        prefetchKeys = keys
        let wanted = Set(window).subtracting(current)
        let focus = window.first ?? 0
        self.focus = focus
        let keepsOrphans = cachesResults && allowsPrefetch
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
            if !onScreen, speculative >= Self.maxSpeculativeDecodes { break }
            queue.removeLast()
            nextToken += 1
            let token = nextToken
            // Main-actor isolation registers this flight before the task can finish.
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
            return
        }
        pump()
    }
}
