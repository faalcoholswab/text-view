import Foundation

public enum EPUBError: Error, Equatable, Sendable {
    case notEPUB
    case malformedContainer
    case missingPackageDocument
    case malformedPackageDocument
    case emptySpine
    case drmProtected
    case unsafeResourcePath(String)
    case resourceNotFound(String)
    case resourceTooLarge(limit: UInt64)
    case archive(ArchiveOpenError)
    case read(ArchiveReadError)
}

public struct EPUBLimits: Sendable, Hashable {
    public var archive: ArchiveOpenLimits
    public var maxMetadataDocumentBytes: UInt64
    public var maxChapterBytes: UInt64
    public var maxResourceBytes: UInt64
    public var maxCoverBytes: UInt64
    public var maxTOCEntries: Int
    public var maxTOCDepth: Int

    public init(
        archive: ArchiveOpenLimits = .epubBook,
        maxMetadataDocumentBytes: UInt64 = 8 * 1_024 * 1_024,
        maxChapterBytes: UInt64 = 32 * 1_024 * 1_024,
        maxResourceBytes: UInt64 = 64 * 1_024 * 1_024,
        maxCoverBytes: UInt64 = 32 * 1_024 * 1_024,
        maxTOCEntries: Int = 10_000,
        maxTOCDepth: Int = 16
    ) {
        self.archive = archive
        self.maxMetadataDocumentBytes = maxMetadataDocumentBytes
        self.maxChapterBytes = maxChapterBytes
        self.maxResourceBytes = maxResourceBytes
        self.maxCoverBytes = maxCoverBytes
        self.maxTOCEntries = maxTOCEntries
        self.maxTOCDepth = maxTOCDepth
    }

    public static let standard = EPUBLimits()
}

extension ArchiveOpenLimits {
    public static let epubBook = ArchiveOpenLimits(
        maxEntryCount: 10_000,
        maxTotalUncompressedBytes: 2 * 1_024 * 1_024 * 1_024,
        maxEntryBytes: 256 * 1_024 * 1_024,
        maxCompressionRatio: 200,
        compressionRatioFloorBytes: 256 * 1_024,
        maxPathBytes: 1_024,
        maxPathComponents: 64,
        maxIndexNameBytes: 16 * 1_024 * 1_024
    )
}

public enum EPUBVersion: Sendable, Hashable {
    case epub2, epub3
}

public enum EPUBPageProgressionDirection: String, Equatable, Hashable, Codable, Sendable {
    case ltr, rtl, `default`
}

public enum EPUBTOCSource: Sendable, Hashable {
    case navigationDocument, ncx, spine
}

public struct EPUBMetadata: Sendable, Hashable {
    public let title: String?
    public let authors: [String]
    public let language: String?
    public let identifier: String?

    public init(title: String?, authors: [String], language: String?, identifier: String?) {
        self.title = title
        self.authors = authors
        self.language = language
        self.identifier = identifier
    }
}

public struct EPUBManifestItem: Sendable, Hashable {
    public let id: String
    public let path: String
    public let mediaType: String
    public let properties: Set<String>

    public init(id: String, path: String, mediaType: String, properties: Set<String>) {
        self.id = id
        self.path = path
        self.mediaType = mediaType
        self.properties = properties
    }
}

public struct EPUBChapter: Sendable, Hashable, Identifiable {
    public var id: Int { index }
    public let index: Int
    public let manifestID: String
    public let path: String
    public let mediaType: String
    public let isLinear: Bool
    public let title: String?
    public let isPrePaginated: Bool

    public init(
        index: Int, manifestID: String, path: String, mediaType: String, isLinear: Bool, title: String?,
        isPrePaginated: Bool = false
    ) {
        self.index = index
        self.manifestID = manifestID
        self.path = path
        self.mediaType = mediaType
        self.isLinear = isLinear
        self.title = title
        self.isPrePaginated = isPrePaginated
    }
}

public struct EPUBTOCEntry: Sendable, Hashable, Identifiable {
    public let id: Int
    public let title: String
    public let depth: Int
    public let chapterIndex: Int?
    public let fragment: String?

    public init(id: Int, title: String, depth: Int, chapterIndex: Int?, fragment: String?) {
        self.id = id
        self.title = title
        self.depth = depth
        self.chapterIndex = chapterIndex
        self.fragment = fragment
    }
}

public struct EPUBResource: Sendable, Hashable {
    public let path: String
    public let mimeType: String
    public let data: Data

    public init(path: String, mimeType: String, data: Data) {
        self.path = path
        self.mimeType = mimeType
        self.data = data
    }
}

public enum EPUBMediaType {
    public static func mimeType(forPath path: String, declared: String? = nil) -> String {
        if let declared {
            let normalized = normalize(declared)
            if !normalized.isEmpty, normalized != "application/octet-stream" {
                return aliases[normalized] ?? normalized
            }
        }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: ".") else { return "application/octet-stream" }
        let ext = String(name[name.index(after: dot)...]).lowercased()
        return byExtension[ext] ?? "application/octet-stream"
    }

    public static func isImage(_ mimeType: String) -> Bool {
        imageTypes.contains(normalize(mimeType))
    }

    public static func isHTML(_ mimeType: String) -> Bool {
        let type = normalize(mimeType)
        return type == "application/xhtml+xml" || type == "text/html"
    }

    public static func isFont(_ mimeType: String) -> Bool {
        let type = normalize(mimeType)
        return type.hasPrefix("font/") || type.hasPrefix("application/font-") || type.hasPrefix("application/x-font")
            || type == "application/vnd.ms-opentype"
    }

    static func isChapterDocument(_ mimeType: String) -> Bool {
        isHTML(mimeType) || normalize(mimeType) == "image/svg+xml"
    }

    private static func normalize(_ type: String) -> String {
        let base = type.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return base.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static let imageTypes: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml", "image/bmp",
    ]

    private static let aliases: [String: String] = [
        "image/jpg": "image/jpeg", "image/pjpeg": "image/jpeg", "image/x-png": "image/png",
        "image/x-ms-bmp": "image/bmp", "image/x-bmp": "image/bmp", "image/svg": "image/svg+xml",
    ]

    private static let byExtension: [String: String] = [
        "xhtml": "application/xhtml+xml", "xht": "application/xhtml+xml",
        "html": "text/html", "htm": "text/html",
        "css": "text/css", "js": "text/javascript", "txt": "text/plain",
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "jpe": "image/jpeg",
        "gif": "image/gif", "webp": "image/webp", "svg": "image/svg+xml", "bmp": "image/bmp",
        "ttf": "font/ttf", "otf": "font/otf", "woff": "font/woff", "woff2": "font/woff2",
        "ncx": "application/x-dtbncx+xml", "opf": "application/oebps-package+xml",
        "xml": "application/xml", "smil": "application/smil+xml", "pls": "application/pls+xml",
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "mp4": "video/mp4", "ogg": "audio/ogg",
    ]
}
