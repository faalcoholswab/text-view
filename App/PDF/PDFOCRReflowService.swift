import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Vision

enum PDFOCRRecognitionLevel: String, Sendable {
    case accurate, fast

    fileprivate var rasterLimit: CGFloat { self == .fast ? 1_600 : 2_600 }
    fileprivate var rasterScale: CGFloat { self == .fast ? 1.5 : 3 }
}

enum PDFOCRLanguage: String, Sendable {
    case koreanEnglishJapanese, simplifiedChinese, traditionalChinese

    fileprivate var identifiers: [String] {
        switch self {
        case .koreanEnglishJapanese: ["ko-KR", "en-US", "ja-JP"]
        // Vision can pair Chinese with English, but not with other languages.
        case .simplifiedChinese: ["zh-Hans", "en-US"]
        case .traditionalChinese: ["zh-Hant", "en-US"]
        }
    }
}

struct PDFOCRPage: Equatable, Sendable {
    let bookID: UUID
    let url: URL
    let index: Int
    let lease: BookFileAccess.Lease?
    let persistsText: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bookID == rhs.bookID && lhs.url == rhs.url && lhs.index == rhs.index && lhs.persistsText == rhs.persistsText
    }
}

/// Serializes rasterization and Vision without touching the PDFKit document owned by the viewer.
actor PDFOCRReflowService {
    static let shared = PDFOCRReflowService()

    enum RecognitionError: Error {
        case unavailablePage, unsupportedLanguages, changedFile, deferredForHeat
    }

    // Vision supports cancelling a request from a different thread than its handler.
    private final class RequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var request: VNRecognizeTextRequest?

        func install(_ request: VNRecognizeTextRequest) { lock.withLock { self.request = request } }

        func cancel() {
            let request = lock.withLock { self.request }
            request?.cancel()
        }
    }

    private let clock = ContinuousClock()
    private var lastRecognitionEnd: ContinuousClock.Instant?
    private let memory = NSCache<NSString, NSString>()
    private let files = FileManager.default
    private var legacyCacheCleared = false
    private var evictionGeneration: UInt64 = 0
    private static let entryLimit = 256 * 1_024
    private static let diskCountLimit = 128

    private init() {
        memory.countLimit = 64
        memory.totalCostLimit = 4 * 1_024 * 1_024
    }

    func text(for page: PDFOCRPage, level: PDFOCRRecognitionLevel, language: PDFOCRLanguage) async throws -> String {
        defer { withExtendedLifetime(page.lease) {} }
        clearLegacyCache()
        let cancellation = RequestCancellation()
        return try await withTaskCancellationHandler {
            try await self.cachedOrRecognizedText(for: page, level: level, language: language, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func cachedOrRecognizedText(
        for page: PDFOCRPage, level requestedLevel: PDFOCRRecognitionLevel, language: PDFOCRLanguage,
        cancellation: RequestCancellation
    ) async throws -> String {
        let generation = evictionGeneration
        let publicationAllowed = PublicBookCacheFence.allowsPublication(for: page.bookID)
        while true {
            try Task.checkCancellation()
            let power = ReaderPowerPolicy.current
            let level: PDFOCRRecognitionLevel = power.reduced ? .fast : requestedLevel
            let identity = try Self.fileIdentity(page.url)
            func cacheKey(_ level: PDFOCRRecognitionLevel) -> String {
                "\(page.bookID.uuidString)-\(identity)-\(page.index)-\(level.rawValue)-\(language.rawValue)"
            }
            let key = cacheKey(level)
            let mayCache = page.persistsText && publicationAllowed && generation == evictionGeneration
                && legacyCacheCleared && PublicBookCacheFence.allowsPublication(for: page.bookID)
            let directory = mayCache ? try? cacheDirectory() : nil
            func diskURL(for key: String) -> URL? {
                directory?.appendingPathComponent(key).appendingPathExtension("txt")
            }
            if mayCache {
                if let result = cachedText(for: key, diskURL: diskURL(for: key)) {
                    try Task.checkCancellation()
                    return result
                }
            }
            if ProcessInfo.processInfo.thermalState == .critical {
                if mayCache {
                    let alternate = cacheKey(level == .fast ? .accurate : .fast)
                    if let result = cachedText(for: alternate, diskURL: diskURL(for: alternate)) {
                        try Task.checkCancellation()
                        return result
                    }
                }
                throw RecognitionError.deferredForHeat
            }

            if level == .fast, let lastRecognitionEnd {
                let deadline = lastRecognitionEnd.advanced(by: .milliseconds(750))
                if clock.now < deadline {
                    try await clock.sleep(until: deadline)
                    continue
                }
            }

            let result = try recognize(page, level: level, language: language, cancellation: cancellation)
            try Task.checkCancellation()
            guard try Self.fileIdentity(page.url) == identity else { throw RecognitionError.changedFile }
            if mayCache, PublicBookCacheFence.allowsPublication(for: page.bookID) {
                cache(result, for: key, diskURL: diskURL(for: key))
            }
            return result
        }
    }

    private func recognize(
        _ page: PDFOCRPage, level: PDFOCRRecognitionLevel, language: PDFOCRLanguage, cancellation: RequestCancellation
    ) throws -> String {
        guard ProcessInfo.processInfo.thermalState != .critical else { throw RecognitionError.deferredForHeat }
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = level == .fast ? .fast : .accurate
        let supported = Set(try request.supportedRecognitionLanguages())
        let identifiers = language.identifiers
        let languages = identifiers.filter(supported.contains)
        let isDefaultGroup = language == .koreanEnglishJapanese
        // An explicit Chinese choice must not silently degrade to English-only recognition.
        guard !languages.isEmpty, isDefaultGroup || languages.first == identifiers.first else {
            throw RecognitionError.unsupportedLanguages
        }
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = level == .accurate && isDefaultGroup

        try Task.checkCancellation()
        guard ProcessInfo.processInfo.thermalState != .critical else { throw RecognitionError.deferredForHeat }
        defer { lastRecognitionEnd = clock.now }
        let image = try Self.rasterize(page, level: level)
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        cancellation.install(request)
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.thermalState != .critical else { throw RecognitionError.deferredForHeat }
        try handler.perform([request])
        try Task.checkCancellation()
        let fragments = (request.results ?? []).compactMap { observation -> PDFOCRLayout.Fragment? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = observation.boundingBox
            guard !text.isEmpty, box.width > 0, box.height > 0 else { return nil }
            return .init(text: text, box: box)
        }
        return PDFOCRLayout.reflow(fragments, aspectRatio: CGFloat(image.width) / CGFloat(image.height))
    }

    private static func rasterize(_ source: PDFOCRPage, level: PDFOCRRecognitionLevel) throws -> CGImage {
        guard source.index >= 0, let document = CGPDFDocument(source.url as CFURL),
              source.index < document.numberOfPages, let page = document.page(at: source.index + 1) else {
            throw RecognitionError.unavailablePage
        }
        let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        let rotated = page.rotationAngle % 180 != 0
        let width = rotated ? box.height : box.width
        let height = rotated ? box.width : box.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw RecognitionError.unavailablePage
        }
        let scale = min(level.rasterScale, level.rasterLimit / max(width, height))
        let pixelsWide = Int(min(level.rasterLimit, max(1, ceil(width * scale))))
        let pixelsHigh = Int(min(level.rasterLimit, max(1, ceil(height * scale))))
        let bounds = CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh)
        guard let context = CGContext(
            data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw RecognitionError.unavailablePage
        }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(bounds)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
        context.clip(to: box)
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { throw RecognitionError.unavailablePage }
        return image
    }

    /// Invalidate on replacement or in-place edits without hashing an entire scan for each page.
    private static func fileIdentity(_ url: URL) throws -> String {
        var info = stat()
        guard url.isFileURL, Darwin.lstat(url.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw RecognitionError.unavailablePage
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let version = "\(info.st_dev):\(info.st_ino):\(info.st_size):"
            + "\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):"
            + "\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec):\(resolved.path)"
        return SHA256.hash(data: Data(version.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func evictThrowing(bookIDs: Set<UUID>) throws {
        guard !bookIDs.isEmpty else { return }
        evictionGeneration &+= 1
        memory.removeAllObjects()
        var failure: Error?
        do { try removeLegacyCache() } catch { failure = error }
        do { try removeCurrentFiles(bookIDs: bookIDs) } catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }

    private func removeCurrentFiles(bookIDs: Set<UUID>) throws {
        let directory = try cacheDirectory()
        guard try CacheDiskPath.exists(directory, as: .directory) else { return }
        let names = Set(bookIDs.map { $0.uuidString.lowercased() + "-" })
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var failure: Error?
        for entry in entries where entry.pathExtension.lowercased() == "txt"
            && names.contains(String(entry.lastPathComponent.lowercased().prefix(37))) {
            do { try CacheDiskPath.removeIfPresent(entry, as: .regularFile) }
            catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    func clearCache() throws {
        // Fence suspended requests even when there are no disk entries (or deletion fails).
        evictionGeneration &+= 1
        memory.removeAllObjects()
        var failure: Error?
        do { try removeLegacyCache() } catch { failure = error }
        do { try CacheDiskPath.removeIfPresent(cacheDirectory(), as: .directory) } catch { failure = error }
        if let failure { throw failure }
    }

    private func clearLegacyCache() {
        // Retry on later use if file protection temporarily made the directory unavailable.
        if !legacyCacheCleared { try? removeLegacyCache() }
    }

    private func removeLegacyCache() throws {
        guard let root = files.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileReadUnknown)
        }
        legacyCacheCleared = false
        try CacheDiskPath.removeIfPresent(root.appendingPathComponent("PDFOCR-v1", isDirectory: true), as: .directory)
        legacyCacheCleared = true
    }

    private func cacheDirectory() throws -> URL {
        guard let root = files.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileReadUnknown)
        }
        return root.appendingPathComponent("PDFOCR-v2", isDirectory: true)
    }

    private func cachedText(for key: String, diskURL: URL?) -> String? {
        if let value = memory.object(forKey: key as NSString) { return value as String }
        guard let diskURL, (try? CacheDiskPath.exists(diskURL, as: .regularFile)) == true else { return nil }
        let descriptor = Darwin.open(diskURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let data = try? (handle.read(upToCount: Self.entryLimit + 1) ?? Data()),
              data.count <= Self.entryLimit, let value = String(data: data, encoding: .utf8) else { return nil }
        memory.setObject(value as NSString, forKey: key as NSString, cost: data.count)
        return value
    }

    private func cache(_ text: String, for key: String, diskURL: URL?) {
        let data = Data(text.utf8)
        guard data.count <= Self.entryLimit else { return }
        memory.setObject(text as NSString, forKey: key as NSString, cost: data.count)
        guard let diskURL else { return }
        let directory = diskURL.deletingLastPathComponent()
        do {
            try CacheDiskPath.createDirectory(directory)
            _ = try CacheDiskPath.exists(diskURL, as: .regularFile)
            let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
                .filter { $0.pathExtension == "txt" && $0.lastPathComponent != diskURL.lastPathComponent }
            if entries.count >= Self.diskCountLimit {
                let oldestFirst = entries.map { url in
                    (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                        ?? Date.distantPast)
                }.sorted { $0.1 < $1.1 }
                for (url, _) in oldestFirst.prefix(entries.count - Self.diskCountLimit + 1) {
                    try CacheDiskPath.removeIfPresent(url, as: .regularFile)
                }
            }
            try data.write(to: diskURL, options: [.atomic, .completeFileProtection])
        } catch {
            // Low storage or file protection must not prevent reading the recognized text.
        }
    }
}

private enum PDFOCRLayout {
    struct Fragment {
        var text: String
        var box: CGRect // Vision uses normalized coordinates with a bottom-left origin.
    }

    static func reflow(_ fragments: [Fragment], aspectRatio: CGFloat) -> String {
        guard !fragments.isEmpty else { return "" }
        // Best effort when Vision recognizes upright vertical runs; do not rotate/re-OCR the page.
        let tall = fragments.filter { $0.box.height > $0.box.width * aspectRatio * 1.5 }
        if tall.count > fragments.count / 2 {
            let cellWidth = median(tall.map(\.box.width))
            let columns = grouped(fragments, axis: \.midX, tolerance: 0.55 * cellWidth)
            return columns.map { column in
                column.sorted { $0.box.midY > $1.box.midY }.map(\.text).joined()
            }.joined(separator: "\n")
        }
        return horizontalColumns(fragments).map { paragraphs(in: $0) }.joined(separator: "\n\n")
    }

    /// A clear central gutter lets two columns read top-to-bottom instead of alternating rows.
    private static func horizontalColumns(_ fragments: [Fragment]) -> [[Fragment]] {
        let ordered = fragments.sorted { $0.box.minX < $1.box.minX }
        guard let first = ordered.first else { return [] }
        var right = first.box.maxX
        var split: Int?
        var gap: CGFloat = 0.045
        for index in ordered.indices.dropFirst() {
            let box = ordered[index].box
            let distance = box.minX - right
            if index >= 3, ordered.count - index >= 3, distance > gap,
               (0.28...0.72).contains((right + box.minX) / 2) {
                split = index
                gap = distance
            }
            right = max(right, box.maxX)
        }
        guard let split else { return [fragments] }
        return [Array(ordered[..<split]), Array(ordered[split...])]
    }

    private static func paragraphs(in fragments: [Fragment]) -> String {
        let height = median(fragments.map(\.box.height))
        let rows = grouped(fragments, axis: \.midY, tolerance: 0.45 * height)
        let lines = rows.compactMap { row -> Fragment? in
            let ordered = row.sorted { $0.box.minX < $1.box.minX }
            guard var line = ordered.first else { return nil }
            for part in ordered.dropFirst() {
                append(part.text, to: &line.text)
                line.box = line.box.union(part.box)
            }
            return line
        }
        guard let first = lines.first else { return "" }
        let left = lines.map(\.box.minX).min() ?? first.box.minX
        var result = first.text
        for (previous, line) in zip(lines, lines.dropFirst()) {
            let gap = previous.box.minY - line.box.maxY
            let indented = line.box.minX - max(left, previous.box.minX) > 0.025
            if gap > 0.85 * height || indented {
                result += "\n\n" + line.text
            } else {
                append(line.text, to: &result)
            }
        }
        return result
    }

    private static func grouped(
        _ fragments: [Fragment], axis: KeyPath<CGRect, CGFloat>, tolerance: CGFloat
    ) -> [[Fragment]] {
        var groups: [[Fragment]] = []
        var anchor: CGFloat?
        for fragment in fragments.sorted(by: { $0.box[keyPath: axis] > $1.box[keyPath: axis] }) {
            let position = fragment.box[keyPath: axis]
            if let anchor, anchor - position <= tolerance {
                groups[groups.count - 1].append(fragment)
            } else {
                groups.append([fragment])
                anchor = position
            }
        }
        return groups
    }

    private static func median(_ values: [CGFloat]) -> CGFloat {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    private static func append(_ text: String, to result: inout String) {
        // Han and kana runs do not need a space at a soft line wrap; Korean and Latin generally do.
        if !isHanOrKana(result.unicodeScalars.last) || !isHanOrKana(text.unicodeScalars.first) {
            result.append(" ")
        }
        result += text
    }

    private static func isHanOrKana(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        switch scalar.value {
        case 0x3040...0x30ff, 0x3400...0x9fff, 0xf900...0xfaff, 0x20000...0x323af: return true
        default: return false
        }
    }
}
