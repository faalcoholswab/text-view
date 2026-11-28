import ArchiveKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Observation
import PDFKit
import ReaderCore
import UniformTypeIdentifiers

/// Isolated observable revision entry for a single book so updating one cover never invalidates other rows.
@MainActor
@Observable
final class CoverRevisionBox {
    fileprivate(set) var value: UInt64
    let bookID: UUID
    private let registration: UInt64

    fileprivate init(bookID: UUID, revision: UInt64) {
        self.bookID = bookID
        self.registration = revision
        self.value = revision
    }

    deinit {
        CoverStore.releaseRevision(for: bookID, registration: registration)
    }
}

/// Derived images only. Failures here must not affect a library transaction.
enum CoverStore {
    static let directoryName = "Covers"
    private static let storedMaxPixels = 300
    private static let minDisplayPixels = 96
    private static let pixelBucketStep = 32
    private static let maxJPEGBytes: UInt64 = 512 * 1_024
    private static let maxDiskBytes: UInt64 = 768 * 1_024
    private static let maxImageBytes: UInt64 = 32 * 1_024 * 1_024
    private static let maxSourcePixels = 40_000_000.0

    struct Source: Hashable, Sendable {
        let id: UUID
        let path: String
        let size: UInt64
        let format: BookFormat

        init(_ book: Book) {
            id = book.id
            path = book.relativePath
            size = book.fileSizeBytes
            format = book.format
        }
    }

    // Persist the identity of the actual book, not just its ID or the row's byte count:
    // reimport can reuse both. Change time also detects in-place edits with restored mtime.
    private struct SourceStamp: Codable, Equatable, Sendable {
        let size: UInt64
        let device: Int32
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard Darwin.lstat(url.path, &info) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0 else { return nil }
            size = UInt64(info.st_size)
            device = info.st_dev
            inode = info.st_ino
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct DiskThumbnail: Codable {
        let format: BookFormat
        let stamp: SourceStamp
        let maxPixels: Int
        let jpeg: Data
    }

    // CGImage is immutable. PDFKit and its local UIImage never leave the worker.
    final class Thumbnail: @unchecked Sendable {
        let image: CGImage
        let maxPixels: Int

        fileprivate init(image: CGImage, maxPixels: Int) {
            self.image = image
            self.maxPixels = maxPixels
        }
    }

    private final class CacheEntry: @unchecked Sendable {
        enum Value: Sendable {
            case thumbnail(Thumbnail)
            case missing(until: ContinuousClock.Instant)
        }

        let value: Value
        let source: Source
        let stamp: SourceStamp

        init(_ value: Value, source: Source, stamp: SourceStamp) {
            self.value = value
            self.source = source
            self.stamp = stamp
        }
    }

    /// Revision checks and cache publication use the same lock; filesystem work never holds it.
    private final class CoverCacheStore: @unchecked Sendable {
        private struct Revision {
            weak var box: CoverRevisionBox?
            let registration: UInt64
            var value: UInt64
        }

        private let lock = NSLock()
        private var revisions: [UUID: Revision] = [:]
        private var generation: UInt64 = 0
        private var clearEpoch: UInt64 = 0
        private let cache: NSCache<NSUUID, CacheEntry> = {
            let cache = NSCache<NSUUID, CacheEntry>()
            cache.countLimit = 180
            cache.totalCostLimit = 20 * 1_024 * 1_024
            return cache
        }()

        @MainActor
        func observeRevision(for id: UUID) -> CoverRevisionBox {
            lock.lock()
            defer { lock.unlock() }
            if let box = revisions[id]?.box { return box }
            generation += 1
            let box = CoverRevisionBox(bookID: id, revision: generation)
            revisions[id] = Revision(box: box, registration: generation, value: generation)
            return box
        }

        func releaseRevision(for id: UUID, registration: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            if revisions[id]?.registration == registration {
                revisions[id] = nil
            }
        }

        @MainActor
        func observedRevision(for id: UUID) -> (box: CoverRevisionBox, value: UInt64)? {
            lock.lock()
            defer { lock.unlock() }
            guard let revision = revisions[id], let box = revision.box else { return nil }
            return (box, revision.value)
        }

        func revision(for id: UUID) -> UInt64? {
            lock.lock()
            defer { lock.unlock() }
            return revisions[id]?.value
        }

        @discardableResult
        func bumpAndInvalidate(_ id: UUID) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            cache.removeObject(forKey: id as NSUUID)
            guard revisions[id] != nil else { return false }
            generation += 1
            revisions[id]?.value = generation
            return true
        }

        func lookup(_ key: WorkKey, stamp: SourceStamp, maxPixels: Int) -> CacheEntry.Value? {
            lock.lock()
            defer { lock.unlock() }
            let id = key.source.id
            guard revisions[id]?.value == key.revision,
                  let entry = cache.object(forKey: id as NSUUID),
                  entry.source == key.source, entry.stamp == stamp else { return nil }
            switch entry.value {
            case .thumbnail(let thumbnail) where thumbnail.maxPixels >= maxPixels:
                return entry.value
            case .missing(let until) where ContinuousClock.now < until:
                return entry.value
            default:
                return nil
            }
        }

        func storeIfCurrent(_ entry: CacheEntry, key: WorkKey, cost: Int, epoch: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let id = key.source.id
            guard revisions[id]?.value == key.revision else { return false }
            if clearEpoch == epoch {
                cache.setObject(entry, forKey: id as NSUUID, cost: cost)
            }
            return true
        }

        func currentClearEpoch() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return clearEpoch
        }

        func removeAll(invalidateWorkers: Bool = false) {
            lock.lock()
            if invalidateWorkers { clearEpoch &+= 1 }
            cache.removeAllObjects()
            lock.unlock()
        }
    }

    private struct WorkKey: Hashable, Sendable {
        let source: Source
        let revision: UInt64
    }

    private enum WorkResult: Sendable {
        case loaded(Thumbnail?)
        case cancelled
    }

    private actor DecodeQueue {
        private struct Waiter {
            let maxPixels: Int
            let continuation: CheckedContinuation<Thumbnail?, Never>
        }

        private struct Job {
            let book: Book
            let store: LibraryStoreActor?
            var waiters: [UUID: Waiter] = [:]
            var worker: Task<Void, Never>?
        }

        private var jobs: [WorkKey: Job] = [:]
        private var pending: [WorkKey] = []
        private var running: Set<UUID> = []

        func load(_ book: Book, store: LibraryStoreActor?, key: WorkKey, maxPixels: Int) async -> Thumbnail? {
            let token = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if jobs[key] == nil {
                        jobs[key] = Job(book: book, store: store)
                        pending.append(key)
                    }
                    jobs[key]?.waiters[token] = Waiter(maxPixels: maxPixels, continuation: continuation)
                    startPending()
                }
            } onCancel: {
                Task { await self.cancel(key, token: token) }
            }
        }

        private func cancel(_ key: WorkKey, token: UUID) {
            guard let waiter = jobs[key]?.waiters.removeValue(forKey: token) else { return }
            waiter.continuation.resume(returning: nil)
            guard jobs[key]?.waiters.isEmpty == true else { return }
            if let worker = jobs[key]?.worker {
                worker.cancel()
            } else {
                jobs[key] = nil
                pending.removeAll { $0 == key }
            }
        }

        private func startPending() {
            while running.count < ReaderPowerPolicy.current.coverDecodeConcurrency,
                  let index = pending.firstIndex(where: { !running.contains($0.source.id) }) {
                let key = pending.remove(at: index)
                guard let job = jobs[key], let pixels = job.waiters.values.map(\.maxPixels).max() else { continue }
                guard CoverStore.revision(for: key.source.id) == key.revision else {
                    jobs[key] = nil
                    for waiter in job.waiters.values { waiter.continuation.resume(returning: nil) }
                    continue
                }
                running.insert(key.source.id)
                let book = job.book
                let store = job.store
                jobs[key]?.worker = Task.detached(priority: .utility) {
                    guard !Task.isCancelled, CoverStore.revision(for: key.source.id) == key.revision else {
                        await self.finish(key, result: .cancelled)
                        return
                    }
                    let access: BookFileAccess.Lease?
                    if book.storageMode == .linked, let store {
                        access = try? await BookFileAccess.open(book, in: store, allowDownload: false)
                    } else {
                        access = nil
                    }
                    let result = CoverStore.load(book, access: access, key: key, maxPixels: pixels)
                    await self.finish(key, result: result)
                }
            }
        }

        private func finish(_ key: WorkKey, result: WorkResult) {
            running.remove(key.source.id)
            defer { startPending() }
            guard var job = jobs.removeValue(forKey: key) else { return }
            let isCurrent = CoverStore.revision(for: key.source.id) == key.revision
            for (token, waiter) in job.waiters {
                let thumbnail: Thumbnail?
                switch result {
                case .loaded(let image) where isCurrent:
                    if let image, image.maxPixels < waiter.maxPixels { continue }
                    thumbnail = image
                case .cancelled where isCurrent:
                    // The last old cell cancelled the worker; a new cell joined before it exited.
                    continue
                default:
                    thumbnail = nil
                }
                job.waiters.removeValue(forKey: token)
                waiter.continuation.resume(returning: thumbnail)
            }
            if !job.waiters.isEmpty {
                job.worker = nil
                jobs[key] = job
                pending.append(key)
            }
        }
    }

    private static let cacheStore = CoverCacheStore()
    private static let decodeQueue = DecodeQueue()
    // Disk publication and import/deletion are ordered without holding the UI's revision lock.
    private static let diskLock = NSLock()

    /// Rounds the displayed pixel dimension up to a small bucket so re-renders reuse cached bitmaps.
    static func bucketedMaxPixels(for pointSize: CGSize, scale: CGFloat) -> Int {
        let raw = Int(ceil(max(pointSize.width, pointSize.height) * max(scale, 1)))
        let clamped = min(max(raw, minDisplayPixels), storedMaxPixels)
        let remainder = clamped % pixelBucketStep
        if remainder == 0 { return clamped }
        return min(clamped + (pixelBucketStep - remainder), storedMaxPixels)
    }

    @MainActor
    static func observeRevision(for id: UUID) -> CoverRevisionBox {
        cacheStore.observeRevision(for: id)
    }

    fileprivate static func releaseRevision(for id: UUID, registration: UInt64) {
        cacheStore.releaseRevision(for: id, registration: registration)
    }

    // Unobserved books have no current generation: even a surviving worker cannot publish.
    static func revision(for id: UUID) -> UInt64? {
        cacheStore.revision(for: id)
    }

    /// Drops decoded cover bitmaps from memory without invalidating active loads.
    static func clearMemoryCache() {
        cacheStore.removeAll()
    }

    static func derivedCacheSize() throws -> UInt64 {
        diskLock.lock()
        defer { diskLock.unlock() }
        var bytes: UInt64 = 0
        try forEachDerivedFile { _, size in bytes += size }
        return bytes
    }

    static func clearDerivedCache() throws {
        diskLock.lock()
        defer { diskLock.unlock() }
        // Running loads can still deliver to their row, but must not undo the purge.
        cacheStore.removeAll(invalidateWorkers: true)
        try forEachDerivedFile { file, _ in try FileManager.default.removeItem(at: file) }
    }

    /// Loads a cover off the main actor with bounded concurrency and prompt cancellation.
    static func loadAsync(
        for book: Book, store: LibraryStoreActor? = nil, revision: UInt64, maxPixels: Int
    ) async -> Thumbnail? {
        guard !Task.isCancelled, !book.isSecretVault, Self.revision(for: book.id) == revision else { return nil }
        let key = WorkKey(source: Source(book), revision: revision)
        let pixels = min(max(maxPixels, minDisplayPixels), storedMaxPixels)
        return await decodeQueue.load(book, store: store, key: key, maxPixels: pixels)
    }

    /// Runs on the staging/recovery worker, or the background library actor during replay.
    static func makeJPEG(from package: EPUBPackage) -> Data? {
        autoreleasepool {
            guard !Task.isCancelled, let resource = try? package.coverImage(),
                  let source = CGImageSourceCreateWithData(resource.data as CFData, sourceOptions),
                  let image = downsample(source, maxPixels: storedMaxPixels) else { return nil }
            return encodeJPEG(image)
        }
    }

    /// Called by the library actor after saving the row. Nil also clears a previous cover on replacement.
    /// Returns `false` if removing or replacing a cover file failed on disk.
    @discardableResult
    static func replace(for id: UUID, jpeg: Data?) -> Bool {
        diskLock.lock()
        cacheStore.bumpAndInvalidate(id)
        defer {
            let isObserved = cacheStore.bumpAndInvalidate(id)
            diskLock.unlock()
            if isObserved { notifyRevision(id: id) }
        }
        do {
            let cachedRemoved: Bool
            do {
                cachedRemoved = try removeCoverFile(derivedURL(for: id, in: cacheDirectory(create: false)))
            } catch let error as NSError {
                cachedRemoved = LibraryPaths.isMissing(error)
            }
            let folder = try originalDirectory(create: jpeg != nil)
            let legacyDerivedRemoved = removeCoverFile(derivedURL(for: id, in: folder))
            let file = originalJPEG(for: id, in: folder)
            if let jpeg {
                // Never replace an unexpected filesystem object, such as a symlink or a directory.
                guard try !LibraryPaths.itemExists(file) || LibraryPaths.regularSize(file) != nil else { return false }
                do {
                    try jpeg.write(to: file, options: .atomic)
                    return cachedRemoved && legacyDerivedRemoved
                } catch {
                    // If this was a replacement, don't leave the previous book's art on screen.
                    ImportJournal.removeRegularFile(file)
                    return false
                }
            } else {
                let originalRemoved = removeCoverFile(file)
                return originalRemoved && cachedRemoved && legacyDerivedRemoved
            }
        } catch let error as NSError where jpeg == nil && LibraryPaths.isMissing(error) {
            return true
        } catch {
            // A missing or inaccessible Covers directory never blocks the library.
            return false
        }
    }

    static func removeOrphans(keeping ids: Set<UUID>) {
        var orphans = Set<UUID>()
        func collect(in folder: URL?, extensions: Set<String>) {
            guard let folder,
                  let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            else { return }
            for file in files {
                guard extensions.contains(file.pathExtension),
                      let id = ImportJournal.transaction(at: file, extensionName: file.pathExtension),
                      !ids.contains(id) else { continue }
                orphans.insert(id)
            }
        }
        collect(in: try? originalDirectory(create: false), extensions: ["jpg", "thumb"])
        collect(in: try? cacheDirectory(create: false), extensions: ["thumb"])
        for id in orphans {
            replace(for: id, jpeg: nil)
        }
    }

    private static func load(_ book: Book, access: BookFileAccess.Lease?, key: WorkKey, maxPixels: Int) -> WorkResult {
        defer { withExtendedLifetime(access) {} }
        return autoreleasepool {
            guard !Task.isCancelled else { return .cancelled }
            guard revision(for: book.id) == key.revision,
                  let input = access?.url ?? (try? BookFileAccess.managedURL(for: book)),
                  let stamp = SourceStamp(input) else { return .loaded(nil) }
            if book.storageMode == .linked {
                let values = try? input.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                if values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus != .current {
                    return .loaded(nil)
                }
            }
            let epoch = cacheStore.currentClearEpoch()
            if let cached = cacheStore.lookup(key, stamp: stamp, maxPixels: maxPixels) {
                switch cached {
                case .thumbnail(let thumbnail): return .loaded(thumbnail)
                case .missing: return .loaded(nil)
                }
            }
            let cachedImage = readDisk(book, stamp: stamp, maxPixels: maxPixels)
            let image = cachedImage ?? extract(book.format, at: input, size: stamp.size, maxPixels: maxPixels)
            guard !Task.isCancelled else { return .cancelled }
            guard SourceStamp(input) == stamp else { return .loaded(nil) }

            let thumbnail: Thumbnail?
            let value: CacheEntry.Value
            if let image {
                if cachedImage == nil, let jpeg = encodeJPEG(image) {
                    writeDisk(DiskThumbnail(format: book.format, stamp: stamp, maxPixels: maxPixels, jpeg: jpeg),
                              for: key, input: input, epoch: epoch)
                }
                guard !Task.isCancelled else { return .cancelled }
                let loaded = Thumbnail(image: image, maxPixels: maxPixels)
                thumbnail = loaded
                value = .thumbnail(loaded)
            } else {
                thumbnail = nil
                value = .missing(until: ContinuousClock.now.advanced(by: .seconds(300)))
            }
            guard SourceStamp(input) == stamp else { return .loaded(nil) }
            let published = cacheStore.storeIfCurrent(
                CacheEntry(value, source: key.source, stamp: stamp),
                key: key,
                cost: image.map { $0.bytesPerRow * $0.height } ?? 64,
                epoch: epoch
            )
            return .loaded(published ? thumbnail : nil)
        }
    }

    private static func readDisk(_ book: Book, stamp: SourceStamp, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let originalFolder = try? originalDirectory(create: false)
        if let originalFolder {
            diskLock.lock()
            _ = removeCoverFile(derivedURL(for: book.id, in: originalFolder))
            diskLock.unlock()
        }
        if let folder = try? cacheDirectory(create: false),
           let bytes = boundedRead(derivedURL(for: book.id, in: folder), cap: maxDiskBytes),
           let entry = try? PropertyListDecoder().decode(DiskThumbnail.self, from: bytes),
           entry.format == book.format, entry.stamp == stamp, entry.maxPixels >= maxPixels,
           let image = decodeJPEG(entry.jpeg, maxPixels: maxPixels) {
            return image
        }
        guard book.format == .epub, let originalFolder else { return nil }
        // Existing import JPEGs have no source stamp. Don't reuse one older than the source file.
        let original = originalJPEG(for: book.id, in: originalFolder)
        guard let cover = SourceStamp(original),
              (cover.modifiedSeconds, cover.modifiedNanoseconds) >= (stamp.changedSeconds, stamp.changedNanoseconds),
              let bytes = boundedRead(original, cap: maxJPEGBytes) else { return nil }
        return decodeJPEG(bytes, maxPixels: maxPixels)
    }

    private static func writeDisk(_ entry: DiskThumbnail, for key: WorkKey, input: URL, epoch: UInt64) {
        guard !Task.isCancelled else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let bytes = try? encoder.encode(entry), UInt64(bytes.count) <= maxDiskBytes else { return }

        diskLock.lock()
        defer { diskLock.unlock() }
        let id = key.source.id
        guard !Task.isCancelled, epoch == cacheStore.currentClearEpoch(),
              revision(for: id) == key.revision, SourceStamp(input) == entry.stamp,
              let folder = try? cacheDirectory(create: true) else { return }
        let file = derivedURL(for: id, in: folder)
        guard (try? LibraryPaths.itemExists(file)) == false || SourceStamp(file) != nil else { return }
        try? bytes.write(to: file, options: .atomic)
    }

    private static func boundedRead(_ file: URL, cap: UInt64) -> Data? {
        guard !Task.isCancelled, let stamp = SourceStamp(file), stamp.size <= cap,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: Int(cap) + 1), UInt64(bytes.count) == stamp.size,
              SourceStamp(file) == stamp else { return nil }
        return bytes
    }

    private static func removeCoverFile(_ file: URL) -> Bool {
        do {
            guard try LibraryPaths.itemExists(file) else { return true }
            guard try LibraryPaths.regularSize(file) != nil else { return false }
            try FileManager.default.removeItem(at: file)
            return true
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return true
        } catch {
            return false
        }
    }

    private static func forEachDerivedFile(_ visit: (URL, UInt64) throws -> Void) throws {
        var failure: Error?
        for directory in [cacheDirectory(create:), originalDirectory(create:)] {
            do {
                let folder = try directory(false)
                let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                for file in files where ImportJournal.transaction(at: file, extensionName: "thumb") != nil {
                    do {
                        if let size = try LibraryPaths.regularSize(file) { try visit(file, size) }
                    } catch let error as NSError where LibraryPaths.isMissing(error) {
                        continue
                    } catch {
                        if failure == nil { failure = error }
                    }
                }
            } catch let error as NSError where LibraryPaths.isMissing(error) {
                continue
            } catch {
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
    }

    private static func notifyRevision(id: UUID) {
        Task { @MainActor in
            guard let (box, value) = cacheStore.observedRevision(for: id), box.value != value else { return }
            box.value = value
        }
    }

    private static func originalDirectory(create: Bool) throws -> URL {
        try coverDirectory(in: LibraryPaths.directory(create: create), create: create)
    }

    private static func cacheDirectory(create: Bool) throws -> URL {
        let caches = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
        return try coverDirectory(in: caches, create: create)
    }

    private static func coverDirectory(in parent: URL, create: Bool) throws -> URL {
        let folder = parent.appendingPathComponent(directoryName, isDirectory: true)
        guard folder.resolvingSymlinksInPath().path == folder.path else { throw FileImportError.invalidFile }
        if try LibraryPaths.itemExists(folder) {
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw FileImportError.invalidFile }
        } else if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        return folder
    }

    private static func originalJPEG(for id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("\(id.uuidString).jpg")
    }

    private static func derivedURL(for id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("\(id.uuidString).thumb")
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        guard !Task.isCancelled else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let properties = [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination), UInt64(data.length) <= maxJPEGBytes else { return nil }
        return data as Data
    }

    private static func decodeJPEG(_ data: Data, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled, UInt64(data.count) <= maxJPEGBytes,
              let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let type = CGImageSourceGetType(source), (type as String) == UTType.jpeg.identifier else { return nil }
        return downsample(source, maxPixels: maxPixels)
    }

    private static func extract(_ format: BookFormat, at url: URL, size: UInt64, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        switch format {
        case .epub:
            guard let book = try? EPUBParser.open(fileURL: url) else { return nil }
            return extractEPUB(book, maxPixels: maxPixels)
        case .pdf:
            return extractPDF(url, size: size, maxPixels: maxPixels)
        case .comicArchive:
            guard let archive = try? ArchiveOpener(fileURL: url).open(limits: .comicBook), !Task.isCancelled,
                  let first = (try? archive.imagePages())?.first,
                  let data = try? archive.readEntry(id: first.id, maxOutputBytes: maxImageBytes) else { return nil }
            return decodeImage(data, maxPixels: maxPixels)
        case .fb2, .mobi:
            guard let data = ConvertedBookStore.coverImageData(
                for: url, size: size, format: format, maxBytes: maxImageBytes
            ) else { return nil }
            return decodeImage(data, maxPixels: maxPixels)
        case .plainText, .html, .markdown, .docx:
            return nil
        }
    }

    private static func extractEPUB(_ book: EPUBPackage, maxPixels: Int) -> CGImage? {
        var tried = Set<String>()
        var remainingImageAttempts = 12
        var remainingImageBytes = 2 * maxImageBytes
        var remainingDocuments = 6

        func image(at path: String) -> CGImage? {
            guard !Task.isCancelled, remainingImageAttempts > 0, remainingImageBytes > 0,
                  tried.insert(path).inserted else { return nil }
            let cap = min(maxImageBytes, book.limits.maxCoverBytes, remainingImageBytes)
            if let size = book.declaredSize(atPath: path), size > cap { return nil }
            remainingImageAttempts -= 1
            return autoreleasepool {
                guard let resource = try? book.resource(atPath: path, maxBytes: cap) else { return nil }
                remainingImageBytes -= UInt64(resource.data.count)
                return decodeImage(resource.data, maxPixels: maxPixels)
            }
        }

        func follow(_ path: String) -> CGImage? {
            let mime = book.mimeType(atPath: path)
            if mime?.hasPrefix("image/") == true, let cover = image(at: path) { return cover }
            guard !Task.isCancelled, remainingDocuments > 0,
                  mime == "application/xhtml+xml" || mime == "text/html" || mime == "image/svg+xml" else { return nil }
            remainingDocuments -= 1
            let markupLimit: UInt64 = 512 * 1_024
            guard let markup = try? book.resource(atPath: path, maxBytes: markupLimit) else { return nil }
            let references = EPUBCoverReferences.read(markup.data, mode: .document)
            for href in references.images {
                guard !Task.isCancelled else { return nil }
                if let resolved = try? book.resolve(href, relativeTo: path), let cover = image(at: resolved) {
                    return cover
                }
            }
            return nil
        }

        if let path = book.coverPath, let cover = follow(path) { return cover }
        for item in book.manifest where item.properties.contains("cover-image") {
            if let cover = follow(item.path) { return cover }
        }
        // ArchiveKit resolves the standard image metadata. Its package API does not expose the
        // guide or wrapper images, so read those references on the cache-miss path only.
        if !Task.isCancelled,
           let opf = try? book.resource(atPath: book.packagePath, maxBytes: book.limits.maxMetadataDocumentBytes) {
            let references = EPUBCoverReferences.read(opf.data, mode: .package)
            if let meta = references.meta {
                let path = book.manifest.first(where: { $0.id == meta })?.path
                    ?? (try? book.resolve(meta, relativeTo: book.packagePath))
                if let path, let cover = follow(path) { return cover }
            }
            for href in references.guide {
                if let path = try? book.resolve(href, relativeTo: book.packagePath), let cover = follow(path) {
                    return cover
                }
            }
        }
        for chapter in book.chapters.prefix(2) {
            if let cover = follow(chapter.path) { return cover }
        }
        for item in book.manifest where item.mediaType.hasPrefix("image/") {
            guard !Task.isCancelled, remainingImageAttempts > 0, remainingImageBytes > 0 else { return nil }
            if let cover = image(at: item.path) { return cover }
        }
        return nil
    }

    private final class EPUBCoverReferences: NSObject, XMLParserDelegate {
        enum Mode { case package, document }

        private let mode: Mode
        private(set) var meta: String?
        private(set) var guide: [String] = []
        private(set) var images: [String] = []

        private init(_ mode: Mode) { self.mode = mode }

        static func read(_ data: Data, mode: Mode) -> EPUBCoverReferences {
            let references = EPUBCoverReferences(mode)
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = references
            _ = parser.parse()
            return references
        }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            guard !Task.isCancelled else {
                parser.abortParsing()
                return
            }
            let localName = (name.split(separator: ":").last ?? "").lowercased()
            switch mode {
            case .package:
                if localName == "meta", attributes["name"]?.lowercased() == "cover", meta == nil {
                    meta = attributes["content"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if localName == "reference", attributes["type"]?.lowercased() == "cover",
                   let href = attributes["href"], guide.count < 4 {
                    guide.append(href)
                }
            case .document:
                let href: String?
                switch localName {
                case "img": href = attributes["src"]
                case "image": href = attributes["href"] ?? attributes["xlink:href"]
                case "object": href = attributes["data"]
                default: href = nil
                }
                if let href, !href.isEmpty {
                    images.append(href)
                    if images.count == 8 { parser.abortParsing() }
                }
            }
        }
    }

    private static func decodeImage(_ data: Data, maxPixels: Int) -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }
        return downsample(source, maxPixels: maxPixels)
    }

    private static func extractPDF(_ url: URL, size: UInt64, maxPixels: Int) -> CGImage? {
        guard size <= 128 * 1_024 * 1_024, let document = PDFDocument(url: url),
              !document.isLocked, !Task.isCancelled, let page = document.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let longest = max(bounds.width, bounds.height)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              longest <= 50_000 else { return nil }
        let factor = CGFloat(maxPixels) / longest
        let target = CGSize(width: max(1, (bounds.width * factor).rounded()),
                            height: max(1, (bounds.height * factor).rounded()))
        guard let image = page.thumbnail(of: target, for: .cropBox).cgImage, !Task.isCancelled else { return nil }
        let imageLongest = max(image.width, image.height)
        guard min(image.width, image.height) > 0, imageLongest <= 4 * maxPixels else { return nil }
        if imageLongest <= maxPixels { return image }
        let scale = Double(maxPixels) / Double(imageLongest)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static var sourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    private static func downsample(_ source: CGImageSource, maxPixels: Int) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0, width * height <= maxSourcePixels else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width <= maxPixels, image.height <= maxPixels else { return nil }
        return image
    }
}
