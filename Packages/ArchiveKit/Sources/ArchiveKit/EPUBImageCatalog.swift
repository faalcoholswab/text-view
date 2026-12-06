import Foundation

public struct EPUBImageEntry: Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case resource(path: String)
        case dataURL(index: Int, fingerprint: UInt64)
        case svgChapter
    }

    public let chapterIndex: Int
    public let occurrenceInChapter: Int
    public let kind: Kind

    public init(chapterIndex: Int, occurrenceInChapter: Int, kind: Kind) {
        self.chapterIndex = chapterIndex
        self.occurrenceInChapter = occurrenceInChapter
        self.kind = kind
    }
}

public enum EPUBImageCatalog {
    public static let supportedMimeTypes: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml",
    ]
    public static let defaultMaxDataURLBytes = 8 * 1024 * 1024

    private static let rawTextElements: Set<String> = ["script", "style"]
    private static let skippedElements: Set<String> = [
        "script", "style", "head", "template", "noscript", "iframe", "object",
    ]

    public static func fingerprint(of dataURL: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in dataURL.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }

    public static func entries(
        in package: EPUBPackage, maxDataURLBytes: Int = defaultMaxDataURLBytes
    ) throws -> [EPUBImageEntry] {
        var result: [EPUBImageEntry] = []
        for (chapterIndex, chapter) in package.chapters.enumerated() {
            try Task.checkCancellation()
            let chapterMime = baseMimeType(
                EPUBMediaType.mimeType(forPath: chapter.path, declared: chapter.mediaType)
            )
            if chapterMime == "image/svg+xml" {
                result.append(EPUBImageEntry(chapterIndex: chapterIndex, occurrenceInChapter: 0, kind: .svgChapter))
                continue
            }
            guard let data = try? package.chapterData(at: chapterIndex) else { continue }
            try appendEntries(
                fromMarkup: data, chapterIndex: chapterIndex, maxDataURLBytes: maxDataURLBytes,
                into: &result
            ) { raw in
                guard let resolved = try? package.resolve(raw, relativeTo: chapter.path),
                      let mime = package.mimeType(atPath: resolved),
                      supportedMimeTypes.contains(baseMimeType(mime)) else { return nil }
                return .resource(path: resolved)
            }
        }
        return result
    }

    public static func entries(
        fromHTMLMarkup data: Data, chapterIndex: Int = 0, maxDataURLBytes: Int = defaultMaxDataURLBytes
    ) throws -> [EPUBImageEntry] {
        var result: [EPUBImageEntry] = []
        try appendEntries(
            fromMarkup: data, chapterIndex: chapterIndex, maxDataURLBytes: maxDataURLBytes,
            into: &result, resolveRelative: { _ in nil }
        )
        return result
    }

    public static func dataURL(
        at targetIndex: Int, inMarkup data: Data, maxDataURLBytes: Int = defaultMaxDataURLBytes
    ) throws -> String? {
        guard targetIndex >= 0 else { return nil }
        var tokenizer = MarkupTokenizer(data: data, rawTextElements: rawTextElements)
        var skipStack: [String] = []
        var dataIndex = 0
        var steps = 0

        while let token = try tokenizer.next(discardText: true) {
            steps += 1
            if steps & 0x3FFF == 0 { try Task.checkCancellation() }
            switch token {
            case let .startTag(tag):
                if !tag.selfClosing, skippedElements.contains(tag.localName) {
                    skipStack.append(tag.localName)
                    continue
                }
                guard skipStack.isEmpty, let raw = rawSource(for: tag),
                      raw.prefix(5).lowercased() == "data:",
                      isSupportedDataURL(raw, maxBytes: maxDataURLBytes) else { continue }
                if dataIndex == targetIndex { return raw }
                dataIndex += 1
            case let .endTag(localName):
                if let match = skipStack.lastIndex(of: localName) {
                    skipStack.removeSubrange(match...)
                }
            case .text:
                break
            }
        }
        return nil
    }

    public static func initialIndex(
        in entries: [EPUBImageEntry], chapterIndex: Int, kind: EPUBImageEntry.Kind, occurrenceInChapter: Int
    ) -> Int? {
        if case let .dataURL(_, fingerprint) = kind {
            return initialDataURLIndex(
                in: entries, chapterIndex: chapterIndex, fingerprint: fingerprint,
                occurrenceInChapter: occurrenceInChapter
            )
        }
        if let exact = entries.firstIndex(where: {
            $0.chapterIndex == chapterIndex && $0.kind == kind && $0.occurrenceInChapter == occurrenceInChapter
        }) {
            return exact
        }
        if let sameChapter = entries.firstIndex(where: {
            $0.chapterIndex == chapterIndex && $0.kind == kind
        }) {
            return sameChapter
        }
        return entries.firstIndex(where: { $0.kind == kind })
    }

    private static func initialDataURLIndex(
        in entries: [EPUBImageEntry], chapterIndex: Int, fingerprint: UInt64, occurrenceInChapter: Int
    ) -> Int? {
        func matches(_ entry: EPUBImageEntry) -> Bool {
            guard case let .dataURL(_, candidate) = entry.kind else { return false }
            return candidate == fingerprint
        }
        if let exact = entries.firstIndex(where: {
            $0.chapterIndex == chapterIndex && matches($0) && $0.occurrenceInChapter == occurrenceInChapter
        }) {
            return exact
        }
        if let sameChapter = entries.firstIndex(where: { $0.chapterIndex == chapterIndex && matches($0) }) {
            return sameChapter
        }
        return entries.firstIndex(where: matches)
    }

    private static func appendEntries(
        fromMarkup data: Data, chapterIndex: Int, maxDataURLBytes: Int,
        into result: inout [EPUBImageEntry], resolveRelative: (String) -> EPUBImageEntry.Kind?
    ) throws {
        var tokenizer = MarkupTokenizer(data: data, rawTextElements: rawTextElements)
        var skipStack: [String] = []
        var resourceCounts: [String: Int] = [:]
        var dataCounts: [UInt64: Int] = [:]
        var dataIndex = 0
        var steps = 0

        while let token = try tokenizer.next(discardText: true) {
            steps += 1
            if steps & 0x3FFF == 0 { try Task.checkCancellation() }
            switch token {
            case let .startTag(tag):
                if !tag.selfClosing, skippedElements.contains(tag.localName) {
                    skipStack.append(tag.localName)
                    continue
                }
                guard skipStack.isEmpty, let raw = rawSource(for: tag) else { continue }
                if raw.prefix(5).lowercased() == "data:" {
                    guard isSupportedDataURL(raw, maxBytes: maxDataURLBytes) else { continue }
                    let digest = fingerprint(of: raw)
                    let occurrence = dataCounts[digest, default: 0]
                    dataCounts[digest] = occurrence + 1
                    result.append(EPUBImageEntry(
                        chapterIndex: chapterIndex, occurrenceInChapter: occurrence,
                        kind: .dataURL(index: dataIndex, fingerprint: digest)
                    ))
                    dataIndex += 1
                } else if case let .resource(path)? = resolveRelative(raw) {
                    let occurrence = resourceCounts[path, default: 0]
                    resourceCounts[path] = occurrence + 1
                    result.append(EPUBImageEntry(
                        chapterIndex: chapterIndex, occurrenceInChapter: occurrence,
                        kind: .resource(path: path)
                    ))
                }
            case let .endTag(localName):
                if let match = skipStack.lastIndex(of: localName) {
                    skipStack.removeSubrange(match...)
                }
            case .text:
                break
            }
        }
    }

    private static func rawSource(for tag: MarkupTag) -> String? {
        let attributeName: String
        switch tag.localName {
        case "img": attributeName = "src"
        case "image": attributeName = "href"
        default: return nil
        }
        for attribute in tag.attributes where attribute.localName == attributeName {
            let trimmed = attribute.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func isSupportedDataURL(_ source: String, maxBytes: Int) -> Bool {
        guard source.utf8.count <= maxBytes * 2, let comma = source.firstIndex(of: ",") else { return false }
        let header = source[source.index(source.startIndex, offsetBy: 5)..<comma]
        let mime = baseMimeType(String(header))
        return supportedMimeTypes.contains(mime)
    }

    private static func baseMimeType(_ mime: String) -> String {
        let base = mime.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
