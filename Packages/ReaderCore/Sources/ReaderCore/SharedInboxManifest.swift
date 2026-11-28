import Foundation

public struct SharedInboxManifest: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case file, webURL }

    public let version: Int
    public let id: UUID
    public let kind: Kind
    public let originalName: String
    public let stagedAt: Date
    public let url: URL?

    public var payloadFileName: String { kind == .file ? originalName : originalName + ".html" }

    public init(id: UUID = UUID(), kind: Kind, originalName: String, stagedAt: Date = Date(), url: URL? = nil) throws {
        version = SharedInboxFormat.version
        self.id = id
        self.kind = kind
        self.originalName = originalName
        self.stagedAt = stagedAt
        self.url = url
        try validate()
    }

    private enum CodingKeys: String, CodingKey { case version, id, kind, originalName, stagedAt, url }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        id = try fields.decode(UUID.self, forKey: .id)
        kind = try fields.decode(Kind.self, forKey: .kind)
        originalName = try fields.decode(String.self, forKey: .originalName)
        stagedAt = try fields.decode(Date.self, forKey: .stagedAt)
        url = try fields.decodeIfPresent(URL.self, forKey: .url)
        try validate()
    }

    fileprivate func validate() throws {
        guard version == SharedInboxFormat.version, stagedAt.timeIntervalSinceReferenceDate.isFinite,
              SharedInboxFormat.isSafeFileName(payloadFileName) else { throw SharedInboxFormat.FormatError.invalidManifest }
        switch (kind, url) {
        case (.file, nil):
            guard BookFormat(fileExtension: (originalName as NSString).pathExtension) != nil else {
                throw SharedInboxFormat.FormatError.unsupportedFile
            }
        case let (.webURL, .some(url)):
            guard SharedInboxFormat.isWebURL(url) else { throw SharedInboxFormat.FormatError.invalidManifest }
        default:
            throw SharedInboxFormat.FormatError.invalidManifest
        }
    }

    private static let bookmarkHeader = """
    <!doctype html><html lang="ko"><head><meta charset="utf-8"><title>
    """
    private static let bookmarkLinkPrefix = """
    </title></head>
    <body><h1>공유한 웹 링크</h1><p><a href="
    """

    /// A local, offline bookmark document that can use the existing HTML importer.
    public func webBookmarkHTML() -> Data? {
        guard kind == .webURL, let url, (try? validate()) != nil else { return nil }
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let link = escape(url.absoluteString)
        return Data("\(Self.bookmarkHeader)\(escape(originalName))\(Self.bookmarkLinkPrefix)\(link)\">\(link)</a></p></body></html>".utf8)
    }

    /// Recognizes only the exact bookmark document we write, including v1 deliveries.
    public static func webBookmarkURL(in data: Data) -> URL? {
        let header = Data(bookmarkHeader.utf8)
        guard data.count <= SharedInboxFormat.maximumWebBookmarkBytes, data.starts(with: header) else { return nil }
        let titleStart = data.index(data.startIndex, offsetBy: header.count)
        guard let delimiter = data.range(of: Data(bookmarkLinkPrefix.utf8), in: titleStart..<data.endIndex),
              let hrefEnd = data[delimiter.upperBound...].firstIndex(of: 0x22),
              let title = String(data: data[titleStart..<delimiter.lowerBound], encoding: .utf8),
              let href = String(data: data[delimiter.upperBound..<hrefEnd], encoding: .utf8) else { return nil }
        func unescape(_ text: String) -> String {
            text.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
        }
        guard let url = URL(string: unescape(href)),
              let item = try? Self(kind: .webURL, originalName: unescape(title), url: url),
              item.webBookmarkHTML() == data else { return nil }
        return url
    }
}

public enum SharedInboxFormat {
    public static let version = 1
    public static let directoryName = "EcosystemInbox"
    public static let manifestFileName = "manifest.json"
    public static let payloadDirectoryName = "Payload"
    public static let maximumItems = 8
    public static let maximumFileBytes = 128 * 1024 * 1024
    public static let maximumManifestBytes = 16 * 1024
    public static let maximumURLBytes = 4 * 1024
    public static let maximumWebBookmarkBytes = 48 * 1024

    public static func slot(_ index: Int, in inbox: URL) -> URL {
        inbox.appendingPathComponent("item-\(index)", isDirectory: true)
    }

    public static func payload(for manifest: SharedInboxManifest, in slot: URL) -> URL {
        slot.appendingPathComponent(payloadDirectoryName, isDirectory: true)
            .appendingPathComponent(manifest.payloadFileName)
    }

    public static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 240 && !name.hasPrefix(".") &&
            !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
            name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    public static func isWebURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else {
            return false
        }
        return url.absoluteString.utf8.count <= maximumURLBytes
    }

    public static func encode(_ item: SharedInboxManifest) throws -> Data {
        try item.validate()
        return try JSONEncoder().encode(item)
    }

    public static func decode(_ data: Data) throws -> SharedInboxManifest {
        guard data.count <= maximumManifestBytes else { throw FormatError.invalidManifest }
        return try JSONDecoder().decode(SharedInboxManifest.self, from: data)
    }

    public static func isRealDirectory(_ directory: URL) -> Bool {
        guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    public static func regularFileSize(at file: URL) -> Int? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
        return values.fileSize
    }

    public enum FormatError: Error { case invalidManifest, unsupportedFile }
}

public struct SharedInboxRetryBudget: Sendable {
    public static let maximumAutomaticAttempts = 3
    public private(set) var failures: UInt8

    public init(failures: UInt8 = 0) {
        self.failures = min(failures, UInt8(Self.maximumAutomaticAttempts))
    }

    public var canRetryAutomatically: Bool { failures < Self.maximumAutomaticAttempts }

    public mutating func recordRetryableFailure() {
        if canRetryAutomatically { failures += 1 }
    }
}
