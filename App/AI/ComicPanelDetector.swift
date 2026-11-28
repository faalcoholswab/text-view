import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ReaderAIKit
import Vision

/// Panels found on a comic page, in reading order, normalized to the analysed bitmap with a
/// top-left origin.
struct ComicPanelDetection: Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        /// Vision rectangle detection.
        case rectangles
        /// The user-imported panel segmentation model.
        case model
        /// Fewer than two panels anywhere: the page is read whole.
        case none
    }

    let panels: [AIRect]
    let source: Source

    static let empty = ComicPanelDetection(panels: [], source: .none)
}

enum ComicPanelLookup: Equatable, Sendable {
    case complete(ComicPanelDetection)
    case deferredForHeat
    case rectanglesOnly
}

/// Finds comic panels: Vision rectangle detection first, and only when it finds fewer than two
/// panels, the optional user-imported Core ML model, which costs far more. Results are kept in
/// memory and, for library books, in a small disk cache; secret vault pages stay memory-only.
actor ComicPanelDetector {
    static let shared = ComicPanelDetector()

    private struct Stored: Codable {
        let rects: [AIRect]
        let source: ComicPanelDetection.Source
    }

    private struct HeatDeferral: Error {}

    private static let memoryLimit = 512
    private static let diskCountLimit = 1_024
    private static let diskPolicy = AIDiskCachePolicy(byteLimit: 8 * 1_024 * 1_024)
    private static let diskEntryLimit = 64 * 1_024
    private var memory: [String: Stored] = [:]
    private var order: [String] = []

    /// - Parameters:
    ///   - key: Identifies the page bitmap (book, page, decode); hashed before touching disk.
    ///   - bookID: The library book; nil for streamed comics, which never reach disk.
    ///   - persistent: False for secret vault books: nothing is written.
    ///   - modelID: The installed segmentation model, if any. Its results are stored under its ID,
    ///     so importing or replacing a model never reuses another model's (or no model's) answer.
    ///   - model: Loads that model; called only when rectangles are not enough.
    func detect(
        in image: CGImage, key: String, bookID: UUID?, direction: ComicPanelReadingDirection, persistent: Bool,
        modelID: UUID?, model: @Sendable () async -> LoadedMLModel?
    ) async -> ComicPanelLookup {
        func diskBook() -> UUID? {
            guard persistent, let bookID, AIPersistenceGuard.allowsDisk(for: bookID) else { return nil }
            return bookID
        }
        // Vision's answer depends only on the bitmap and stays valid across model changes.
        let rectanglesKey = "rectangles#" + key
        let modelKey = modelID.map { "model#\($0.uuidString)#" + key }
        let rectangles: Stored
        if let hit = cached(rectanglesKey, book: diskBook()) {
            rectangles = hit
        } else {
            if Self.isCriticallyHot || ReaderPowerPolicy.current.reduced,
               let modelKey, let hit = cached(modelKey, book: diskBook()) {
                return .complete(result(hit, direction: direction))
            }
            guard !Task.isCancelled else { return .complete(.empty) }
            guard let found = Self.rectangles(in: image) else { return .deferredForHeat }
            rectangles = Stored(rects: ComicPanelLayout.deduplicated(found), source: .rectangles)
            guard !Task.isCancelled else { return .complete(.empty) }
            save(rectangles, for: rectanglesKey, book: diskBook())
        }
        if rectangles.rects.count >= 2 { return .complete(result(rectangles, direction: direction)) }
        guard let modelID, let modelKey else { return .complete(.empty) }
        if let hit = cached(modelKey, book: diskBook()) { return .complete(result(hit, direction: direction)) }
        if let deferred = modelDeferral() { return deferred }
        guard !Task.isCancelled, let loaded = await model(), loaded.info.id == modelID, !Task.isCancelled else {
            return .complete(.empty)
        }
        if let deferred = modelDeferral() { return deferred }
        let found: [AIRect]
        do {
            found = ComicPanelLayout.deduplicated(try Self.modelPanels(in: image, using: loaded))
        } catch {
            return .deferredForHeat
        }
        let stored = found.count >= 2 ? Stored(rects: found, source: .model) : Stored(rects: [], source: .none)
        guard !Task.isCancelled else { return .complete(.empty) }
        // Re-checked after the suspension: the book may have entered the vault meanwhile.
        save(stored, for: modelKey, book: diskBook())
        return .complete(result(stored, direction: direction))
    }

    private func modelDeferral() -> ComicPanelLookup? {
        if Self.isCriticallyHot { return .deferredForHeat }
        return ReaderPowerPolicy.current.reduced ? .rectanglesOnly : nil
    }

    private static var isCriticallyHot: Bool { ProcessInfo.processInfo.thermalState == .critical }

    /// Memory warning or vault lock: forget every page.
    func removeAll() {
        memory.removeAll()
        order.removeAll()
    }

    func clearCache() throws {
        removeAll()
        guard let directory = Self.cacheURL() else { throw CocoaError(.fileReadUnknown) }
        try AIPersistenceGuard.removeIfPresent(directory)
    }

    /// Books entering the vault: every stored panel result of theirs goes.
    func removeFiles(bookIDs: Set<UUID>) throws {
        removeAll()
        guard let directory = Self.cacheURL() else { throw CocoaError(.fileReadUnknown) }
        try AIPersistenceGuard.removeFiles(in: directory, bookIDs: bookIDs)
    }

    private func result(_ stored: Stored, direction: ComicPanelReadingDirection) -> ComicPanelDetection {
        guard stored.rects.count >= 2 else { return .empty }
        return ComicPanelDetection(panels: ComicPanelLayout.ordered(stored.rects, direction: direction), source: stored.source)
    }

    private func cached(_ key: String, book: UUID?) -> Stored? {
        guard let stored = memory[key] ?? book.flatMap({ Self.readDisk(key, book: $0) }) else { return nil }
        remember(stored, for: key)
        return stored
    }

    private func save(_ stored: Stored, for key: String, book: UUID?) {
        remember(stored, for: key)
        if let book { Self.writeDisk(stored, key: key, book: book) }
    }

    private func remember(_ stored: Stored, for key: String) {
        if memory.updateValue(stored, forKey: key) == nil {
            order.append(key)
        } else if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        while order.count > Self.memoryLimit { memory[order.removeFirst()] = nil }
    }

    // MARK: Vision

    private static func rectangles(in image: CGImage) -> [ComicPanelCandidate]? {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 24
        request.minimumConfidence = 0.4
        // Panels range from thin strips to full-width splashes.
        request.minimumAspectRatio = 0.1
        request.maximumAspectRatio = 1
        request.minimumSize = 0.12
        request.quadratureTolerance = 12
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        guard !isCriticallyHot else { return nil }
        do { try handler.perform([request]) } catch { return [] }
        return (request.results ?? []).map { ComicPanelCandidate(rect: topLeft($0.boundingBox), confidence: Double($0.confidence)) }
    }

    private static func modelPanels(in image: CGImage, using loaded: LoadedMLModel) throws -> [ComicPanelCandidate] {
        let request: VNCoreMLRequest? = try loaded.withExclusiveModel { model in
            guard !isCriticallyHot else { throw HeatDeferral() }
            guard let visionModel = try? VNCoreMLModel(for: model) else { return nil }
            let request = VNCoreMLRequest(model: visionModel)
            request.imageCropAndScaleOption = .scaleFill
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            guard !isCriticallyHot else { throw HeatDeferral() }
            do { try handler.perform([request]) } catch { return nil }
            return request
        }
        guard let request else { return [] }
        var candidates: [ComicPanelCandidate] = []
        for result in request.results ?? [] {
            if let object = result as? VNRecognizedObjectObservation {
                candidates.append(ComicPanelCandidate(rect: topLeft(object.boundingBox), confidence: Double(object.confidence)))
            } else if let pixels = result as? VNPixelBufferObservation, let mask = mask(from: pixels.pixelBuffer) {
                candidates += ComicMaskPanelExtractor.boxes(mask: mask.values, width: mask.width, height: mask.height)
            } else if let feature = result as? VNCoreMLFeatureValueObservation,
                      let array = feature.featureValue.multiArrayValue, let mask = mask(from: array) {
                candidates += ComicMaskPanelExtractor.boxes(mask: mask.values, width: mask.width, height: mask.height)
            }
        }
        return candidates
    }

    /// Vision's normalized boxes have a bottom-left origin.
    private static func topLeft(_ box: CGRect) -> AIRect {
        AIRect(x: Double(box.minX), y: Double(1 - box.maxY), width: Double(box.width), height: Double(box.height))
    }

    private struct Mask {
        let values: [UInt8]
        let width: Int
        let height: Int
    }

    /// Longest mask side analysed; larger model outputs are sampled down.
    private static let maxMaskSide = 512

    private static func sampling(width: Int, height: Int) -> (step: Int, width: Int, height: Int) {
        let step = max(1, (max(width, height) + maxMaskSide - 1) / maxMaskSide)
        return (step, (width + step - 1) / step, (height + step - 1) / step)
    }

    private static func mask(from buffer: CVPixelBuffer) -> Mask? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let grid = sampling(width: width, height: height)
        var values = [UInt8](repeating: 0, count: grid.width * grid.height)
        for y in 0..<grid.height {
            let row = base.advanced(by: y * grid.step * rowBytes)
            for x in 0..<grid.width {
                let column = x * grid.step
                let value: Double
                switch format {
                case kCVPixelFormatType_OneComponent8:
                    value = Double(row.load(fromByteOffset: column, as: UInt8.self)) / 255
                case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB:
                    value = Double(row.load(fromByteOffset: column * 4 + 1, as: UInt8.self)) / 255
                case kCVPixelFormatType_OneComponent32Float:
                    value = Double(row.load(fromByteOffset: column * 4, as: Float.self))
                default:
                    return nil
                }
                values[y * grid.width + x] = value >= 0.5 ? 255 : 0
            }
        }
        return Mask(values: values, width: grid.width, height: grid.height)
    }

    /// A `[…, H, W]` score or class map: the first plane, any value of at least 0.5 is panel.
    private static func mask(from array: MLMultiArray) -> Mask? {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard shape.count >= 2 else { return nil }
        let height = shape[shape.count - 2]
        let width = shape[shape.count - 1]
        guard width > 0, height > 0 else { return nil }
        let rowStride = strides[strides.count - 2]
        let columnStride = strides[strides.count - 1]
        let grid = sampling(width: width, height: height)
        var values = [UInt8](repeating: 0, count: grid.width * grid.height)
        func read(_ offset: Int) -> Double {
            switch array.dataType {
            case .float32: return Double(array.dataPointer.assumingMemoryBound(to: Float.self)[offset])
            case .double: return array.dataPointer.assumingMemoryBound(to: Double.self)[offset]
            case .int32: return Double(array.dataPointer.assumingMemoryBound(to: Int32.self)[offset])
            default: return array[offset].doubleValue
            }
        }
        for y in 0..<grid.height {
            for x in 0..<grid.width {
                let value = read(y * grid.step * rowStride + x * grid.step * columnStride)
                values[y * grid.width + x] = value >= 0.5 ? 255 : 0
            }
        }
        return Mask(values: values, width: grid.width, height: grid.height)
    }

    // MARK: Disk cache (library books only)

    private static func directory() -> URL? {
        _ = legacyCleanup
        guard let directory = cacheURL() else { return nil }
        guard (try? CacheDiskPath.createDirectory(directory)) != nil else { return nil }
        return directory
    }

    private static func cacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ComicPanels", isDirectory: true)
    }

    /// Apply the budget to existing caches even if the first access is a cache hit.
    private static let legacyCleanup: Void = {
        guard let directory = cacheURL(),
              (try? CacheDiskPath.exists(directory, as: .directory)) == true else { return }
        try? AIPersistenceGuard.removeLegacyFiles(in: directory)
        _ = try? trimDisk(in: directory)
    }()

    private static func fileURL(_ key: String, book: UUID) -> URL? {
        directory()?.appendingPathComponent(AIPersistenceGuard.fileName(AIHash.key(["panels.v2", key]) + ".json", book: book))
    }

    private static func readDisk(_ key: String, book: UUID) -> Stored? {
        guard let url = fileURL(key, book: book),
              (try? CacheDiskPath.exists(url, as: .regularFile)) == true,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= diskEntryLimit,
              let data = try? Data(contentsOf: url), data.count <= diskEntryLimit,
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return stored
    }

    private static func writeDisk(_ stored: Stored, key: String, book: UUID) {
        guard let url = fileURL(key, book: book), let data = try? JSONEncoder().encode(stored),
              data.count <= diskEntryLimit,
              (try? trimDisk(in: url.deletingLastPathComponent(), incoming: data.count,
                             replacing: url.lastPathComponent)) == true else { return }
        AIPersistenceGuard.write(data, to: url, book: book)
    }

    private static func trimDisk(in directory: URL, incoming: Int = 0, replacing: String? = nil) throws -> Bool {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            .filter { $0.pathExtension == "json" && $0.lastPathComponent != replacing }
            .compactMap { url -> AIDiskCacheEntry? in
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
                return AIDiskCacheEntry(
                    key: url.lastPathComponent, byteCount: values.fileSize ?? 0,
                    lastAccess: values.contentModificationDate ?? .distantPast
                )
            }
        let plan = diskPolicy.evictionPlan(for: entries, incomingBytes: incoming)
        let overflow = max(0, entries.count + (replacing == nil ? 0 : 1) - diskCountLimit)
        let oldest = entries.sorted {
            if $0.lastAccess != $1.lastAccess { return $0.lastAccess < $1.lastAccess }
            return $0.key < $1.key
        }
        for key in Set(plan.evictedKeys).union(oldest.prefix(overflow).map(\.key)) {
            try CacheDiskPath.removeIfPresent(directory.appendingPathComponent(key), as: .regularFile)
        }
        return plan.admitsIncoming
    }

    /// Bytes of the panel disk cache.
    nonisolated static func diskUsage() -> Int64 {
        cacheURL().map(OnDemandMLModelStore.directorySize) ?? 0
    }
}
