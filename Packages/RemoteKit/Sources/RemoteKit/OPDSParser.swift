import Foundation

public struct OPDSFeed: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case navigation, acquisition }

    public var kind: Kind
    public var title: String?
    public var navigation: [OPDSNavigationEntry]
    public var publications: [OPDSPublication]
    public var nextURL: URL?
    public var search: OPDSSearchLink?

    public init(kind: Kind, title: String? = nil, navigation: [OPDSNavigationEntry] = [],
                publications: [OPDSPublication] = [], nextURL: URL? = nil, search: OPDSSearchLink? = nil) {
        self.kind = kind
        self.title = title
        self.navigation = navigation
        self.publications = publications
        self.nextURL = nextURL
        self.search = search
    }
}

public struct OPDSNavigationEntry: Sendable, Hashable {
    public var title: String
    public var url: URL
    public var summary: String?

    public init(title: String, url: URL, summary: String? = nil) {
        self.title = title
        self.url = url
        self.summary = summary
    }
}

public struct OPDSPublication: Sendable, Hashable {
    public var identifier: String?
    public var title: String
    public var authors: [String]
    public var summary: String?
    public var thumbnailURL: URL?
    public var acquisitions: [OPDSAcquisition]

    public init(identifier: String? = nil, title: String, authors: [String] = [], summary: String? = nil,
                thumbnailURL: URL? = nil, acquisitions: [OPDSAcquisition] = []) {
        self.identifier = identifier
        self.title = title
        self.authors = authors
        self.summary = summary
        self.thumbnailURL = thumbnailURL
        self.acquisitions = acquisitions
    }
}

public struct OPDSAcquisition: Sendable, Hashable {
    public var url: URL
    public var mediaType: String
    public var fileExtension: String
    public var byteCount: UInt64?

    public init(url: URL, mediaType: String, fileExtension: String, byteCount: UInt64? = nil) {
        self.url = url
        self.mediaType = mediaType
        self.fileExtension = fileExtension
        self.byteCount = byteCount
    }
}

public enum OPDSSearchLink: Sendable, Hashable {
    case openSearchDescription(URL)
    case template(String)
}

public enum OPDSParser {
    public static let maxFeedBytes: Int = 8 * 1024 * 1024

    public static func parseFeed(_ data: Data, contentType: String?, baseURL: URL) throws -> OPDSFeed {
        guard data.count <= maxFeedBytes else { throw RemoteLibraryError.invalidResponse }
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        let first = body.first { ![0x09, 0x0A, 0x0D, 0x20].contains($0) }
        if contentType?.lowercased().contains("json") == true || first == 0x7B {
            return try parseJSONFeed(body, baseURL: baseURL)
        }
        return try parseAtomFeed(data, baseURL: baseURL)
    }

    public static func fileExtension(forMediaType mediaType: String) -> String? {
        switch normalizedMediaType(mediaType) {
        case "application/epub+zip": return "epub"
        case "application/pdf": return "pdf"
        case "application/vnd.comicbook+zip", "application/x-cbz": return "cbz"
        case "application/zip": return "zip"
        case "text/plain": return "txt"
        case "text/markdown": return "md"
        case "text/html": return "html"
        default: return nil
        }
    }
}
