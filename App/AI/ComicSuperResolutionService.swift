import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CoreVideo
import Foundation
import ImageIO
import Observation
import os
import ReaderAIKit
import ReaderCore
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

/// An immutable bitmap handed between the main actor, workers and the disk cache.
struct SRImage: @unchecked Sendable {
    let image: CGImage
}

/// One page to enhance: the decoded bitmap and the size the screen needs.
struct ComicSRRequest: Sendable {
    let source: SRImage
    /// Identifies the page bitmap (book, page, decode target); hashed before touching disk.
    let key: String
    /// The library book; nil for streamed comics, whose results stay in memory.
    let bookID: UUID?
    /// False for secret vault books: results stay in memory.
    let persistent: Bool

    /// The book whose disk cache may hold this page, checked again before every write.
    var diskBook: UUID? {
        guard persistent, let bookID, AIPersistenceGuard.allowsDisk(for: bookID) else { return nil }
        return bookID
    }
    let outputWidth: Int
    let outputHeight: Int
}

/// How one enhancement request ended.
enum ComicSROutcome: Sendable {
    case enhanced(SRImage)
    /// The work gate (heat, Low Power Mode, memory warning) stopped it; worth retrying later.
    case paused
    /// Disabled, cancelled or failed: the decoded page stays.
    case failed
}

private struct SRPaused: Error {}

enum ComicSRStatus: Equatable {
    case off
    /// No model is installed: pages are upscaled and sharpened with Core Image instead.
    case sharpenOnly
    case ready
    case working
    case paused(SRWorkGate.PauseReason)

    var message: String {
        switch self {
        case .off: return String(localized: "AI 선명화가 꺼져 있어요.")
        case .sharpenOnly: return String(localized: "설치한 선명화 모델이 없어 기본 선명화(확대 + 윤곽 보정)만 적용해요. AI 설정에서 모델을 가져올 수 있어요.")
        case .ready: return String(localized: "저해상도 쪽을 볼 때 AI 모델로 선명하게 만들어요.")
        case .working: return String(localized: "쪽을 선명하게 만드는 중이에요.")
        case let .paused(reason):
            switch reason {
            case .thermal: return String(localized: "기기가 뜨거워져 선명화를 잠시 멈췄어요.")
            case .lowPower: return String(localized: "저전력 모드에서는 선명화를 멈춰요.")
            case .memoryPressure: return String(localized: "메모리가 부족해 선명화를 잠시 멈췄어요.")
            }
        }
    }
}

/// Super-resolution for low-resolution comic pages. Runs the user's model tile by tile with
/// overlap feathering (`ReaderAIKit`), one page per lane (1–2 lanes by RAM), pauses while the
/// device is hot, in Low Power Mode or after a memory warning, and falls back to a Core Image
/// upscale-and-sharpen when no model is installed. Library pages are kept in a 512 MB LRU disk
/// cache; secret vault pages only in memory.
@MainActor
@Observable
final class ComicSuperResolutionService {
    static let shared = ComicSuperResolutionService()

    /// Bounds the blended canvas (4 bytes per pixel) of one page.
    nonisolated static let maxCanvasPixels = 16_000_000.0
    private static let memoryEntries = 4
    private static let memoryCooldown: Duration = .seconds(30)

    private(set) var activeJobs = 0
    private(set) var memoryPressure = false
    @ObservationIgnored private var memory: [String: SRImage] = [:]
    @ObservationIgnored private var memoryOrder: [String] = []
    @ObservationIgnored private var cooldown: Task<Void, Never>?
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []
    @ObservationIgnored private let limiter = AILaneLimiter(
        lanes: SRLanePolicy.lanes(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    )
    /// Read by tile loops off the main actor between tiles.
    private nonisolated static let pressureFlag = OSAllocatedUnfairLock(initialState: false)

    private init() {
        tokens.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didReceiveMemoryWarning() }
        })
    }

    var isEnabled: Bool { AIPreferencesStore.shared.value.superResolutionEnabled }
    var hasModel: Bool { OnDemandMLModelStore.shared.hasModel(.superResolution) }
    var gate: SRWorkGate.Decision { Self.gate(for: ReaderPowerPolicy.shared.assessment, memoryPressure: memoryPressure) }

    /// Observed by readers: when work may run again, pages skipped while paused are retried.
    var isRunnable: Bool {
        if case .run = gate { return true }
        return false
    }

    var status: ComicSRStatus {
        guard isEnabled else { return .off }
        if case let .paused(reason) = gate { return .paused(reason) }
        if activeJobs > 0 { return .working }
        return hasModel ? .ready : .sharpenOnly
    }

    nonisolated static func gate(for assessment: ReaderPowerAssessment, memoryPressure: Bool) -> SRWorkGate.Decision {
        SRWorkGate.decide(
            thermal: AIThermalLevel(rawValue: assessment.thermal.rawValue) ?? .serious,
            lowPowerMode: assessment.lowPowerMode, memoryPressure: memoryPressure,
            physicalMemory: ProcessInfo.processInfo.physicalMemory
        )
    }

    private nonisolated static func checkWorkerGate() throws {
        try Task.checkCancellation()
        if case .paused = gate(for: ReaderPowerPolicy.current, memoryPressure: pressureFlag.withLock { $0 }) {
            throw SRPaused()
        }
    }

    /// The enhanced page; otherwise the caller keeps the decoded page. `.paused` means the gate
    /// stopped the job, so the caller should retry once work may run again.
    func enhance(_ request: ComicSRRequest) async -> ComicSROutcome {
        guard isEnabled, request.outputWidth > 0, request.outputHeight > 0 else { return .failed }
        guard case let .run(lanes) = gate else { return .paused }
        let loaded: LoadedMLModel?
        if hasModel {
            loaded = await OnDemandMLModelStore.shared.loadedModel(.superResolution)
        } else {
            loaded = nil
        }
        let key = AIHash.key([
            "sr.v1", request.key, loaded?.info.id.uuidString ?? "sharpen", "\(request.outputWidth)x\(request.outputHeight)",
        ])
        if let cached = cachedImage(key) { return .enhanced(cached) }
        // Only model output is worth disk space; the sharpen fallback is cheap to redo.
        let usesDisk = loaded != nil
        if usesDisk, let book = request.diskBook, let stored = await ComicSRDiskCache.shared.image(for: key, book: book) {
            remember(stored, for: key)
            return .enhanced(stored)
        }
        await limiter.setLanes(lanes)
        guard await limiter.acquire() else { return .failed }
        activeJobs += 1
        let worker = Task.detached(priority: .utility) { () -> ComicSROutcome in
            do {
                try Self.checkWorkerGate()
                let image: SRImage?
                if let loaded {
                    image = try Self.superResolve(request, with: loaded)
                } else {
                    image = Self.sharpen(request.source.image, width: request.outputWidth, height: request.outputHeight)
                        .map(SRImage.init)
                }
                return image.map(ComicSROutcome.enhanced) ?? .failed
            } catch is SRPaused {
                return .paused
            } catch {
                return .failed
            }
        }
        let outcome = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        activeJobs -= 1
        await limiter.release()
        guard !Task.isCancelled else { return .failed }
        if case let .enhanced(result) = outcome {
            remember(result, for: key)
            if usesDisk, let book = request.diskBook {
                Task.detached(priority: .background) { await ComicSRDiskCache.shared.store(result, for: key, book: book) }
            }
        }
        return outcome
    }

    /// Settings → clear: both cache tiers.
    func clearCaches() async throws {
        clearMemory()
        try await ComicSRDiskCache.shared.clear()
    }

    func clearMemory() {
        memory.removeAll()
        memoryOrder.removeAll()
    }

    private func cachedImage(_ key: String) -> SRImage? {
        guard let image = memory[key] else { return nil }
        if let index = memoryOrder.firstIndex(of: key) { memoryOrder.remove(at: index) }
        memoryOrder.append(key)
        return image
    }

    private func remember(_ image: SRImage, for key: String) {
        // An awaited disk read or worker may have finished after the cache was cleared.
        guard !memoryPressure else { return }
        if memory.updateValue(image, forKey: key) == nil { memoryOrder.append(key) }
        while memoryOrder.count > Self.memoryEntries { memory[memoryOrder.removeFirst()] = nil }
    }

    private func didReceiveMemoryWarning() {
        memory.removeAll()
        memoryOrder.removeAll()
        Self.pressureFlag.withLock { $0 = true }
        memoryPressure = true
        Task {
            await OnDemandMLModelLoader.shared.evictAll()
            await ComicPanelDetector.shared.removeAll()
        }
        cooldown?.cancel()
        // UIKit sends no recovery notification; resume after a quiet period.
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: Self.memoryCooldown) } catch { return }
            Self.pressureFlag.withLock { $0 = false }
            self?.memoryPressure = false
        }
    }

    // MARK: Workers (off the main actor)

    /// Checks the work gate between tiles so the caller can distinguish a pause from a failed tile.
    private nonisolated static func superResolve(_ request: ComicSRRequest, with loaded: LoadedMLModel) throws -> SRImage? {
        let info = loaded.info
        guard let inputName = info.inputName, let outputName = info.outputName,
              let tileWidth = info.tileWidth, let tileHeight = info.tileHeight, let scale = info.scale,
              let constraint = loaded.withExclusiveModel({ $0.modelDescription.inputDescriptionsByName[inputName]?.imageConstraint })
        else { return nil }
        var source = request.source.image
        let area = Double(source.width * source.height * scale * scale)
        if area > maxCanvasPixels {
            let factor = (maxCanvasPixels / area).squareRoot()
            guard let smaller = resized(source, width: Int(Double(source.width) * factor), height: Int(Double(source.height) * factor))
            else { return nil }
            source = smaller
        }
        guard let plan = SRTilePlanner.plan(
            imageWidth: source.width, imageHeight: source.height, tileWidth: tileWidth, tileHeight: tileHeight,
            overlap: max(8, min(tileWidth, tileHeight) / 8)
        ) else { return nil }
        let columns = plan.columnWeights(scale: scale)
        let rows = plan.rowWeights(scale: scale)
        var canvas = SRBlendCanvas(width: source.width * scale, height: source.height * scale)
        for row in 0..<plan.rowCount {
            for tile in plan.tiles(inRow: row) {
                try checkWorkerGate()
                let pixels: [UInt8]? = autoreleasepool {
                    runTile(tile, of: source, model: loaded, input: inputName, output: outputName,
                            constraint: constraint, tileWidth: tileWidth, tileHeight: tileHeight, scale: scale)
                }
                let rect = plan.outputRect(of: tile, scale: scale)
                guard let pixels, (try? canvas.add(pixels, bytesPerRow: rect.width * 4, at: rect,
                                                    columnWeights: columns[tile.column], rowWeights: rows[tile.row])) != nil
                else { return nil }
            }
            canvas.finalizeRows(before: plan.finalOutputRows(afterTileRow: row, scale: scale))
        }
        guard let blended = image(rgba: canvas.finish(), width: canvas.width, height: canvas.height) else { return nil }
        if blended.width == request.outputWidth, blended.height == request.outputHeight { return SRImage(image: blended) }
        return resized(blended, width: request.outputWidth, height: request.outputHeight).map(SRImage.init)
    }

    /// One model call: the tile (padded with white paper when the page is smaller than the
    /// model input), returned as RGBA8 rows of the valid `input × scale` region.
    private nonisolated static func runTile(
        _ tile: SRTile, of source: CGImage, model: LoadedMLModel, input: String, output: String,
        constraint: MLImageConstraint, tileWidth: Int, tileHeight: Int, scale: Int
    ) -> [UInt8]? {
        let area = tile.input
        guard let crop = source.cropping(to: CGRect(x: area.x, y: area.y, width: area.width, height: area.height)) else { return nil }
        var modelInput = crop
        if area.width != tileWidth || area.height != tileHeight {
            guard let context = rgbaContext(width: tileWidth, height: tileHeight, data: nil) else { return nil }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight))
            // Bitmap contexts have a bottom-left origin; the crop goes to the top-left corner.
            context.draw(crop, in: CGRect(x: 0, y: tileHeight - area.height, width: area.width, height: area.height))
            guard let padded = context.makeImage() else { return nil }
            modelInput = padded
        }
        guard let value = try? MLFeatureValue(cgImage: modelInput, constraint: constraint, options: nil),
              let features = try? MLDictionaryFeatureProvider(dictionary: [input: value]),
              let result = try? model.withExclusiveModel({ try $0.prediction(from: features) }),
              let buffer = result.featureValue(for: output)?.imageBufferValue else { return nil }
        var produced: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &produced)
        guard let produced, let valid = produced.cropping(to: CGRect(
            x: 0, y: 0, width: area.width * scale, height: area.height * scale
        )), valid.width == area.width * scale, valid.height == area.height * scale else { return nil }
        return rgbaBytes(valid)
    }

    private nonisolated static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private nonisolated static let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    private nonisolated static func rgbaContext(width: Int, height: Int, data: UnsafeMutableRawPointer?) -> CGContext? {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: colorSpace, bitmapInfo: bitmapInfo)
    }

    private nonisolated static func rgbaBytes(_ image: CGImage) -> [UInt8]? {
        var bytes = [UInt8](repeating: 255, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = rgbaContext(width: image.width, height: image.height, data: buffer.baseAddress) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? bytes : nil
    }

    private nonisolated static func image(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private nonisolated static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, let context = rgbaContext(width: width, height: height, data: nil) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private nonisolated static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// The fallback without a model: Lanczos upscale plus luminance sharpening.
    nonisolated static func sharpen(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard image.width > 0, image.height > 0, width > 0, height > 0 else { return nil }
        let scale = CIFilter.lanczosScaleTransform()
        scale.inputImage = CIImage(cgImage: image)
        scale.scale = Float(height) / Float(image.height)
        scale.aspectRatio = (Float(width) / Float(image.width)) / scale.scale
        let sharpen = CIFilter.sharpenLuminance()
        sharpen.inputImage = scale.outputImage
        sharpen.sharpness = 0.4
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let output = sharpen.outputImage?.cropped(to: bounds) else { return nil }
        return ciContext.createCGImage(output, from: bounds)
    }
}

/// The 512 MB least-recently-used disk cache of enhanced library pages (never vault pages).
actor ComicSRDiskCache {
    static let shared = ComicSRDiskCache()

    private let policy = AIDiskCachePolicy.superResolution

    nonisolated static func directory() -> URL? {
        _ = legacyCleanup
        guard let directory = cacheURL() else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private nonisolated static func cacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ComicSuperResolution", isDirectory: true)
    }

    /// Once per launch, before first use: pages cached without a book prefix go.
    private nonisolated static let legacyCleanup: Void = {
        if let directory = cacheURL() { try? AIPersistenceGuard.removeLegacyFiles(in: directory) }
    }()

    func image(for key: String, book: UUID) -> SRImage? {
        guard let url = Self.directory()?.appendingPathComponent(AIPersistenceGuard.fileName(key + ".jpg", book: book)),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        // The modification date is the recency the eviction plan sorts by.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return SRImage(image: image)
    }

    /// Writes only while the book may still use disk (it may have entered the vault since the
    /// page was enhanced); the final check and the write are one step of `AIPersistenceGuard`.
    func store(_ image: SRImage, for key: String, book: UUID) {
        guard AIPersistenceGuard.allowsDisk(for: book), let directory = Self.directory() else { return }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return }
        CGImageDestinationAddImage(destination, image.image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        let name = AIPersistenceGuard.fileName(key + ".jpg", book: book)
        let plan = policy.evictionPlan(for: entries(in: directory), incomingBytes: data.length, replacing: name)
        for evicted in plan.evictedKeys { try? FileManager.default.removeItem(at: directory.appendingPathComponent(evicted)) }
        guard plan.admitsIncoming else { return }
        AIPersistenceGuard.write(data as Data, to: directory.appendingPathComponent(name), book: book)
    }

    func clear() throws {
        guard let directory = Self.cacheURL() else { throw CocoaError(.fileReadUnknown) }
        try AIPersistenceGuard.removeIfPresent(directory)
    }

    /// Books entering the vault: their enhanced pages go.
    func removeFiles(bookIDs: Set<UUID>) throws {
        guard let directory = Self.cacheURL() else { throw CocoaError(.fileReadUnknown) }
        try AIPersistenceGuard.removeFiles(in: directory, bookIDs: bookIDs)
    }

    nonisolated static func usage() -> Int64 {
        cacheURL().map(OnDemandMLModelStore.directorySize) ?? 0
    }

    private func entries(in directory: URL) -> [AIDiskCacheEntry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return files.compactMap { file in
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return AIDiskCacheEntry(
                key: file.lastPathComponent, byteCount: values.fileSize ?? 0,
                lastAccess: values.contentModificationDate ?? .distantPast
            )
        }
    }
}
