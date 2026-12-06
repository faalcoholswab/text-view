import Foundation

public final class EPUBPackage: Sendable {
    public let version: EPUBVersion
    public let packagePath: String
    public let metadata: EPUBMetadata
    public let manifest: [EPUBManifestItem]
    public let chapters: [EPUBChapter]
    public let toc: [EPUBTOCEntry]
    public let tocSource: EPUBTOCSource
    public let coverPath: String?
    public let limits: EPUBLimits

    private let index: EPUBArchiveIndex
    private let obfuscatedFonts: Set<String>
    private let chapterIndexByPath: [String: Int]
    private let mediaTypeByPath: [String: String]

    init(
        index: EPUBArchiveIndex, version: EPUBVersion, packagePath: String, metadata: EPUBMetadata,
        manifest: [EPUBManifestItem], chapters: [EPUBChapter], toc: [EPUBTOCEntry], tocSource: EPUBTOCSource,
        coverPath: String?, chapterIndexByPath: [String: Int], mediaTypeByPath: [String: String],
        obfuscatedFonts: Set<String>, limits: EPUBLimits
    ) {
        self.index = index
        self.version = version
        self.packagePath = packagePath
        self.metadata = metadata
        self.manifest = manifest
        self.chapters = chapters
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
}
