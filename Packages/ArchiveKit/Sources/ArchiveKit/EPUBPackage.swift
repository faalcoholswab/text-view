import Foundation

public final class EPUBPackage: Sendable {
    public let version: EPUBVersion
    public let packagePath: String
    public let metadata: EPUBMetadata
    public let manifest: [EPUBManifestItem]
    public let chapters: [EPUBChapter]
    public let pageProgressionDirection: EPUBPageProgressionDirection
    public let toc: [EPUBTOCEntry]
    public let tocSource: EPUBTOCSource
    public let coverPath: String?
    public let limits: EPUBLimits

    private let index: EPUBArchiveIndex
    private let obfuscatedFonts: Set<String>
    private let chapterIndexByPath: [String: Int]
    private let mediaTypeByPath: [String: String]
    private let searchCache = SearchCache()

    init(
        index: EPUBArchiveIndex, version: EPUBVersion, packagePath: String, metadata: EPUBMetadata,
        manifest: [EPUBManifestItem], chapters: [EPUBChapter], toc: [EPUBTOCEntry], tocSource: EPUBTOCSource,
        coverPath: String?, chapterIndexByPath: [String: Int], mediaTypeByPath: [String: String],
        obfuscatedFonts: Set<String>, limits: EPUBLimits, pageProgressionDirection: EPUBPageProgressionDirection = .default
    ) {
        self.index = index
        self.version = version
        self.packagePath = packagePath
        self.metadata = metadata
        self.manifest = manifest
        self.chapters = chapters
        self.pageProgressionDirection = pageProgressionDirection
        self.toc = toc
        self.tocSource = tocSource
        self.coverPath = coverPath
        self.obfuscatedFonts = obfuscatedFonts
        self.limits = limits
        self.chapterIndexByPath = chapterIndexByPath
        self.mediaTypeByPath = mediaTypeByPath
    }

    public func chapterData(at index: Int) throws -> Data {
        guard chapters.indices.contains(index) else { throw EPUBError.resourceNotFound(String(index)) }
        let path = chapters[index].path
        guard !EPUBArchiveIndex.refusesReading(path, obfuscatedFonts: obfuscatedFonts) else {
            throw EPUBError.unsafeResourcePath(path)
        }
        return try self.index.read(path, maxBytes: limits.maxChapterBytes)
    }

    public func chapterText(at index: Int) throws -> String {
        try EPUBTextExtractor.plainText(fromMarkup: chapterData(at: index), maxCharacters: .max)
    }

    func preparedSearchChapter(at index: Int) throws -> EPUBSearchEngine.PreparedChapter {
        let markup = try chapterData(at: index)
        try Task.checkCancellation()
        if let chapter = searchCache.chapter(at: index, matching: markup) { return chapter }
        let text = try EPUBTextExtractor.plainText(fromMarkup: markup, maxCharacters: .max)
        let chapter = try EPUBSearchEngine.PreparedChapter(text)
        try Task.checkCancellation()
        searchCache.insert(chapter, markup: markup, at: index)
        return chapter
    }

    public func chapterIndex(forPath path: String) -> Int? {
        if let chapter = chapterIndexByPath[path] { return chapter }
        return index.existingPath(path).flatMap { chapterIndexByPath[$0] }
    }

    public func resolve(_ href: String, relativeTo basePath: String) throws -> String {
        guard !href.utf8.contains(where: { $0 == 0 || $0 == 0x5C }) else { throw EPUBError.unsafeResourcePath(href) }
        let reference = EPUBPath.split(href)
        if reference.path.isEmpty {
            guard let path = index.existingPath(basePath), !basePath.isEmpty else {
                throw EPUBError.resourceNotFound(basePath)
            }
            return path
        }
        guard !reference.path.contains(":"), let decoded = EPUBPath.percentDecode(reference.path),
              let normalized = EPUBPath.normalize(decoded, relativeToFile: basePath) else {
            throw EPUBError.unsafeResourcePath(href)
        }
        guard let path = index.existingPath(normalized) else { throw EPUBError.resourceNotFound(normalized) }
        return path
    }

    public func resource(atPath path: String, maxBytes: UInt64? = nil) throws -> EPUBResource {
        guard let normalized = EPUBPath.normalize(path, relativeToFile: ""), !normalized.isEmpty else {
            throw EPUBError.unsafeResourcePath(path)
        }
        guard let existing = index.existingPath(normalized) else { throw EPUBError.resourceNotFound(normalized) }
        guard !EPUBArchiveIndex.refusesReading(existing, obfuscatedFonts: obfuscatedFonts) else {
            throw EPUBError.unsafeResourcePath(path)
        }
        let isChapter = chapterIndexByPath[existing].map { chapters[$0].path == existing } ?? false
        let cap = min(maxBytes ?? .max, isChapter ? limits.maxChapterBytes : limits.maxResourceBytes)
        let data = try index.read(existing, maxBytes: cap)
        return EPUBResource(
            path: existing, mimeType: EPUBMediaType.mimeType(forPath: existing, declared: mediaTypeByPath[existing]),
            data: data
        )
    }

    public func declaredSize(atPath path: String) -> UInt64? {
        existingPath(path).flatMap { index.declaredSize($0) }
    }

    public func mimeType(atPath path: String) -> String? {
        existingPath(path).map { EPUBMediaType.mimeType(forPath: $0, declared: mediaTypeByPath[$0]) }
    }

    private func existingPath(_ path: String) -> String? {
        guard let normalized = EPUBPath.normalize(path, relativeToFile: ""), !normalized.isEmpty else { return nil }
        return index.existingPath(normalized)
    }

    public func coverImage() throws -> EPUBResource? {
        guard let coverPath else { return nil }
        let mimeType = EPUBMediaType.mimeType(forPath: coverPath, declared: mediaTypeByPath[coverPath])
        guard EPUBMediaType.isImage(mimeType) else { return nil }
        return try resource(atPath: coverPath, maxBytes: limits.maxCoverBytes)
    }

    private final class SearchCache: @unchecked Sendable {
        private static let maxBytes = 8 * 1_024 * 1_024
        private static let maxEntryBytes = 1_024 * 1_024
        private static let maxEntries = 512

        private struct Entry {
            let markup: Data
            let chapter: EPUBSearchEngine.PreparedChapter
            let cost: Int
        }

        private let lock = NSLock()
        private var entries: [Int: Entry] = [:]
        private var insertionOrder: [Int] = []
        private var bytes = 0

        func chapter(at index: Int, matching markup: Data) -> EPUBSearchEngine.PreparedChapter? {
            let entry = lock.withLock { entries[index] }
            guard let entry, entry.markup == markup else { return nil }
            return entry.chapter
        }

        func insert(_ chapter: EPUBSearchEngine.PreparedChapter, markup: Data, at index: Int) {
            guard markup.count <= Self.maxEntryBytes else { return }
            let cost = markup.count + chapter.text.utf8.count + chapter.foldedText.utf8.count
            guard cost <= Self.maxEntryBytes else { return }
            lock.withLock {
                if let previous = entries.removeValue(forKey: index) {
                    bytes -= previous.cost
                    insertionOrder.removeAll { $0 == index }
                }
                while bytes + cost > Self.maxBytes || entries.count == Self.maxEntries {
                    bytes -= entries.removeValue(forKey: insertionOrder.removeFirst())!.cost
                }
                // An archive may return a Data slice backed by a larger allocation.
                let ownedMarkup = markup.withUnsafeBytes { Data($0) }
                entries[index] = Entry(markup: ownedMarkup, chapter: chapter, cost: cost)
                insertionOrder.append(index)
                bytes += cost
            }
        }
    }
}
