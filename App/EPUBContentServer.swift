import ArchiveKit
import Foundation
import ReaderCore
import TextEngine

/// The document behind an opened chapter-based book.
enum EPUBBookContent: Sendable {
    case epub(EPUBPackage)
    case html(HTMLBookDocument)
}

/// A single HTML library file. It is decoded on first use and kept only until the viewer
/// closes or memory runs low; it is the whole book, so it is never larger than the HTML limit.
final class HTMLBookDocument: @unchecked Sendable {
    /// The one path the web view may load for an HTML book; relative resources are never served.
    static let documentPath = "document.html"

    let fileURL: URL
    private let encodingOverride: TextEncodingKind?
    private let lock = NSLock()
    private var cached: String?
    /// Bumped by `purge`; a decode that started before the purge does not refill the cache.
    private var generation = 0

    init(fileURL: URL, encodingOverride: TextEncodingKind?) {
        self.fileURL = fileURL
        self.encodingOverride = encodingOverride
    }

    func markup() async throws -> String {
        let (cachedText, started) = lock.withLock { (cached, generation) }
        if let cachedText { return cachedText }
        let text = try await Self.decode(fileURL, encodingOverride: encodingOverride)
        lock.withLock {
            if generation == started { cached = text }
        }
        return text
    }

    func purge() {
        lock.withLock {
            cached = nil
            generation += 1
        }
    }

    /// TextEngine detects the encoding exactly as for plain text; the result is served as UTF-8.
    /// Also decodes Markdown sources (`ConvertedBookStore`, the raw source view).
    static func decode(
        _ url: URL, encodingOverride: TextEncodingKind?, beforeChunk: (@Sendable () async throws -> Void)? = nil
    ) async throws -> String {
        let loader = try FileTextChunkLoader(
            fileURL: url, encodingOverride: encodingOverride, chunkSize: FileTextChunkLoader.maximumChunkSize
        )
        do {
            guard loader.fileSize <= HTMLDocumentLimits.maxBytes else { throw FileImportError.htmlTooLarge }
            try await beforeChunk?()
            var chunk = try await loader.chunk(at: 0)
            var text = chunk.text
            while chunk.byteRange.upperBound < loader.fileSize {
                try await beforeChunk?()
                guard let next = try await loader.chunk(after: chunk) else { break }
                text += next.text
                chunk = next
            }
            await loader.close()
            return text
        } catch {
            await loader.close()
            throw error
        }
    }
}

struct EPUBLinkTarget: Sendable, Equatable {
    let chapterIndex: Int
    let fragment: String?
}

/// Bytes answered to one scheme request.
struct EPUBServedResource: Sendable {
    let data: Data
    let mimeType: String
    /// Generated or transcoded text is always UTF-8; book files keep their own declaration.
    let charset: String?
    /// Read-budget bytes `data` holds until WebKit has it; the scheme handler releases them.
    var reservation: EPUBByteReservation? = nil

    var contentType: String { charset.map { "\(mimeType); charset=\($0)" } ?? mimeType }
}

enum EPUBImageBytes: Sendable {
    case raster(Data)
    /// An SVG document the zoom view loads through the book's scheme handler.
    case vector(URL)
}

enum EPUBServeError: Error {
    case notFound, unsupportedType, tooLarge
}

/// What the viewer hands to WebKit, shared with the import check so a book is rejected only for
/// files the viewer would actually serve. Spine documents are capped by `EPUBLimits.maxChapterBytes`,
/// everything else by `resourceCap`.
enum EPUBServePolicy {
    /// Spine documents loaded as a page.
    static let chapterTypes: Set<String> = ["application/xhtml+xml", "text/html", "image/svg+xml"]
    /// Bitmaps the web view shows and the zoom view decodes.
    static let rasterImageTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    /// An SVG drawing the reader tapped (an inline `<svg>` or a `data:` image), held for the zoom view.
    static let maxStagedVectorBytes = 8 * 1_024 * 1_024
    /// Upper bound for decoded raster `data:` URLs tapped for the zoom view.
    static let maxDataURLBytes = 16 * 1_024 * 1_024

    /// Lowercased type without parameters, aliases (such as `image/jpg`) resolved.
    static func baseType(_ mimeType: String) -> String {
        let base = String(mimeType.split(separator: ";", maxSplits: 1).first ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        return base.isEmpty ? base : EPUBMediaType.mimeType(forPath: "", declared: base)
    }

    /// Non-spine files served on request: stylesheets, PNG/JPEG/GIF/WebP and SVG images, fonts.
    /// Scripts, media, other documents, and any other type are never served.
    static func servesResource(_ mimeType: String) -> Bool {
        let type = baseType(mimeType)
        return type == "text/css" || type == "image/svg+xml" || rasterImageTypes.contains(type) || EPUBMediaType.isFont(type)
    }

    static func resourceCap(_ limits: EPUBLimits) -> UInt64 { limits.maxResourceBytes }
}

/// SVG drawings staged for the zoom view, by random name; dropped on dismissal or purge.
private final class EPUBStagedVectors: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    func insert(_ data: Data) -> String {
        let name = UUID().uuidString.lowercased() + ".svg"
        lock.withLock { items[name] = data }
        return name
    }

    func data(named name: String) -> Data? { lock.withLock { items[name] } }
    func remove(named name: String) { lock.withLock { items[name] = nil } }
    func removeAll() { lock.withLock { items.removeAll() } }
}

/// A prepared chapter document in `EPUBContentServer`'s chapter cache.
private struct EPUBPreparedChapterKey: Hashable, Sendable {
    let chapter: Int
    let mode: EPUBRenderMode
}

/// Memory-budgeted LRU cache for shared book subresources (stylesheets, fonts, and small recurring images)
/// so turning chapters across a 1,000+ chapter book does not repeatedly inflate the same assets from the ZIP.
private final class EPUBSubresourceCache: @unchecked Sendable {
    private struct Entry {
        let path: String
        let resource: EPUBServedResource
        var cost: Int { resource.data.count }
    }

    static let maxBytes = 20 * 1_024 * 1_024
    static let maxSingleEntryBytes = 1 * 1_024 * 1_024
    /// Embedded fonts (CJK faces are often several megabytes) and stylesheets are requested again by
    /// every chapter document; above the image limit they would be inflated from the ZIP each time.
    static let maxSharedAssetBytes = 8 * 1_024 * 1_024
    static let maxEntries = 32

    static func maxEntryBytes(forType type: String) -> Int {
        type == "text/css" || EPUBMediaType.isFont(type) ? maxSharedAssetBytes : maxSingleEntryBytes
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var totalBytes = 0

    func resource(forPath path: String) -> EPUBServedResource? {
        lock.withLock {
            guard let index = entries.firstIndex(where: { $0.path == path }) else { return nil }
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.resource
        }
    }

    func insert(_ resource: EPUBServedResource, forPath path: String) {
        let cost = resource.data.count
        guard cost <= Self.maxEntryBytes(forType: resource.mimeType), cost <= Self.maxBytes else { return }
        lock.withLock {
            if let index = entries.firstIndex(where: { $0.path == path }) {
                let removed = entries.remove(at: index)
                totalBytes -= removed.cost
            }
            while !entries.isEmpty && (entries.count >= Self.maxEntries || totalBytes + cost > Self.maxBytes) {
                let oldest = entries.removeFirst()
                totalBytes -= oldest.cost
            }
            entries.append(Entry(path: path, resource: resource))
            totalBytes += cost
        }
    }

    func removeAll() {
        lock.withLock {
            entries.removeAll()
            totalBytes = 0
        }
    }
}

/// Answers the requests of one opened book's web view. Book content is served from
/// `tv-epub://<content host>/<archive path>` (a spine document only with `?c=<chapter index>`,
/// which binds it to that spine item even when several share one file), text-only chapters from
/// `tv-epub://<text host>/<chapter index>`, and drawings staged for the zoom view from
/// `tv-epub://<vector host>/<name>.svg`. The hosts are random per opened book, so a page can
/// never address another book or another session. Call `serve` off the main actor.
final class EPUBContentServer: Sendable {
    static let scheme = "tv-epub"
    static let contentSecurityPolicy =
        "default-src 'none'; img-src tv-epub: data:; style-src 'unsafe-inline' tv-epub:; font-src tv-epub: data:; script-src 'none'; form-action 'none'; base-uri 'none';"
    /// Placed first in every served document's head: the policy above and a phone-width layout.
    static let headMarkup =
        "<meta http-equiv=\"Content-Security-Policy\" content=\"\(contentSecurityPolicy)\"/>"
        + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"/>"

    let content: EPUBBookContent
    let contentHost: String
    let textHost: String
    let vectorHost: String
    let chapterPaths: [String]
    let chapterTitles: [String]
    let language: String?
    private let staged = EPUBStagedVectors()
    /// The current chapter and its prefetched neighbours, ready to serve, so crossing a chapter
    /// boundary skips ZIP decompression, the XML conformance scan and head injection.
    private let preparedChapters = EPUBCoalescingCache<EPUBPreparedChapterKey, EPUBServedResource>(
        maxCost: 12 * 1_024 * 1_024, maxEntries: 6, cost: { $0.data.count }
    )
    private let subresources = EPUBSubresourceCache()
    /// WebKit asks for a chapter's images all at once; reads wait their turn so the decompressed
    /// bytes held at once stay within this budget (or one oversized file).
    private let subresourceReads = EPUBByteBudget(capacity: 32 * 1_024 * 1_024)

    init(content: EPUBBookContent, chapterPaths: [String], chapterTitles: [String], language: String?) {
        let token = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        self.content = content
        contentHost = "b" + token
        textHost = "t" + token
        vectorHost = "v" + token
        self.chapterPaths = chapterPaths
        self.chapterTitles = chapterTitles
        self.language = language
    }

    var chapterCount: Int { chapterTitles.count }

    /// The document URL for one chapter; `token` makes every load of a chapter distinct.
    func documentURL(chapter: Int, mode: EPUBRenderMode, token: Int) -> URL? {
        guard chapterPaths.indices.contains(chapter) else { return nil }
        var components = URLComponents()
        components.scheme = Self.scheme
        var query: [URLQueryItem] = []
        switch mode {
        case .richWithImages:
            components.host = contentHost
            components.percentEncodedPath = Self.encodedPath(chapterPaths[chapter])
            query.append(URLQueryItem(name: "c", value: String(chapter)))
        case .textOnly:
            components.host = textHost
            components.path = "/\(chapter)"
        }
        query.append(URLQueryItem(name: "g", value: String(token)))
        components.queryItems = query
        return components.url
    }

    func serve(_ url: URL) async throws -> EPUBServedResource {
        try Task.checkCancellation()
        guard let parts = Self.parts(of: url) else { throw EPUBServeError.notFound }
        if parts.host == textHost {
            guard let index = Int(parts.encodedPath), chapterTitles.indices.contains(index) else {
                throw EPUBServeError.notFound
            }
            return try await preparedChapter(index, mode: .textOnly)
        }
        if parts.host == vectorHost {
            guard let data = staged.data(named: parts.encodedPath) else { throw EPUBServeError.notFound }
            return EPUBServedResource(data: data, mimeType: "image/svg+xml", charset: nil)
        }
        guard parts.host == contentHost else { throw EPUBServeError.notFound }
        switch content {
        case let .epub(package):
            let path = try package.resolve(parts.encodedPath, relativeTo: "")
            if let chapter = Self.chapterQuery(of: url) {
                guard Self.chapter(chapter, of: package, isAt: path) else { throw EPUBServeError.notFound }
                return try await preparedChapter(chapter, mode: .richWithImages)
            }
            if let cached = subresources.resource(forPath: path) { return cached }
            // The type is known from the path and manifest, so refused files are never decompressed.
            guard let declaredType = package.mimeType(atPath: path),
                  EPUBServePolicy.servesResource(declaredType) else { throw EPUBServeError.unsupportedType }
            let cap = EPUBServePolicy.resourceCap(package.limits)
            let reservation = try await subresourceReads.reserve(min(package.declaredSize(atPath: path) ?? cap, cap))
            let resource: EPUBResource
            do {
                resource = try package.resource(atPath: path, maxBytes: cap)
            } catch {
                reservation.release()
                throw error
            }
            var served = EPUBServedResource(
                data: resource.data, mimeType: EPUBServePolicy.baseType(resource.mimeType), charset: nil
            )
            subresources.insert(served, forPath: path)
            served.reservation = reservation
            return served
        case .html:
            guard parts.encodedPath == HTMLBookDocument.documentPath, Self.chapterQuery(of: url) == 0 else {
                throw EPUBServeError.notFound
            }
            return try await preparedChapter(0, mode: .richWithImages)
        }
    }

    /// Pre-loads and prepares the given chapters into the memory-budgeted LRU cache off the main actor.
    func prefetch(chapters: [Int], mode: EPUBRenderMode) async {
        for chapter in chapters where chapterPaths.indices.contains(chapter) {
            if Task.isCancelled || ReaderPowerPolicy.current.reduced { return }
            _ = try? await preparedChapter(chapter, mode: mode)
        }
    }

    private func preparedChapter(_ index: Int, mode: EPUBRenderMode) async throws -> EPUBServedResource {
        guard chapterPaths.indices.contains(index) else { throw EPUBServeError.notFound }
        let key = EPUBPreparedChapterKey(chapter: index, mode: mode)
        return try await preparedChapters.value(for: key) { [self] in
            let preparation = ReaderMetrics.begin("EPUB/HTML Chapter Preparation")
            defer { preparation?.end() }
            switch mode {
            case .richWithImages:
                switch content {
                case let .epub(package):
                    return try Self.chapterDocument(index, from: package)
                case let .html(document):
                    guard index == 0 else { throw EPUBServeError.notFound }
                    let markup = try await document.markup()
                    try Task.checkCancellation()
                    return EPUBServedResource(
                        data: Self.injectingHead(into: Data(markup.utf8), allowsPrepend: true),
                        mimeType: "text/html", charset: "utf-8"
                    )
                }
            case .textOnly:
                return try await buildTextDocument(index)
            }
        }
    }

    /// Where an in-book link leads, or nil when it leaves the book or names no chapter. A link to
    /// the file of `currentChapter` stays in that chapter, even when other spine items share the file.
    func linkTarget(for url: URL, currentChapter: Int?) -> EPUBLinkTarget? {
        guard let parts = Self.parts(of: url), parts.host == contentHost else { return nil }
        let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment.flatMap { $0.isEmpty ? nil : $0 }
        switch content {
        case let .epub(package):
            guard let path = try? package.resolve(parts.encodedPath, relativeTo: "") else { return nil }
            if let currentChapter, Self.chapter(currentChapter, of: package, isAt: path) {
                return EPUBLinkTarget(chapterIndex: currentChapter, fragment: fragment)
            }
            guard let index = package.chapterIndex(forPath: path) else { return nil }
            return EPUBLinkTarget(chapterIndex: index, fragment: fragment)
        case .html:
            return parts.encodedPath == HTMLBookDocument.documentPath
                ? EPUBLinkTarget(chapterIndex: 0, fragment: fragment) : nil
        }
    }

    /// Runs `body` with the bytes of an image a reader tapped: a book image, an SVG chapter, or an
    /// inline `data:` image. A book image is read within the subresource budget and holds its
    /// share until `body` returns.
    func withImageBytes<T>(for source: String, _ body: (EPUBImageBytes) throws -> T) async throws -> T {
        try Task.checkCancellation()
        if source.prefix(5).lowercased() == "data:" {
            let maxRasterBytes: Int
            switch content {
            case let .epub(package):
                maxRasterBytes = Int(min(EPUBServePolicy.resourceCap(package.limits), UInt64(EPUBServePolicy.maxDataURLBytes)))
            case .html:
                maxRasterBytes = EPUBServePolicy.maxDataURLBytes
            }
            switch try Self.decodeDataURL(source, maxRasterBytes: maxRasterBytes) {
            case let .raster(data): return try body(.raster(data))
            case let .vector(data): return try body(.vector(try stageVector(data)))
            }
        }
        guard let url = URL(string: source), let parts = Self.parts(of: url), parts.host == contentHost,
              case let .epub(package) = content else { throw EPUBServeError.notFound }
        let path = try package.resolve(parts.encodedPath, relativeTo: "")
        if let chapter = Self.chapterQuery(of: url) {
            // A tapped SVG chapter: the zoom view loads the same spine item.
            guard Self.chapter(chapter, of: package, isAt: path),
                  Self.chapterType(package.chapters[chapter]) == "image/svg+xml",
                  let documentURL = documentURL(chapter: chapter, mode: .richWithImages, token: 0) else {
                throw EPUBServeError.unsupportedType
            }
            return try body(.vector(documentURL))
        }
        // The zoom view loads an SVG file itself; anything else but a bitmap is never read.
        let mime = EPUBServePolicy.baseType(package.mimeType(atPath: path) ?? "")
        if mime == "image/svg+xml" { return try body(.vector(contentURL(encodedPath: Self.encodedPath(path)))) }
        guard EPUBServePolicy.rasterImageTypes.contains(mime) else { throw EPUBServeError.unsupportedType }
        let cap = EPUBServePolicy.resourceCap(package.limits)
        return try await subresourceReads.withReservation(of: min(package.declaredSize(atPath: path) ?? cap, cap)) {
            try body(.raster(try package.resource(atPath: path, maxBytes: cap).data))
        }
    }

    /// Holds an SVG drawing for the zoom view and returns the address it is served from.
    func stageVector(_ data: Data) throws -> URL {
        guard !data.isEmpty, data.count <= EPUBServePolicy.maxStagedVectorBytes else { throw EPUBServeError.tooLarge }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = vectorHost
        components.path = "/" + staged.insert(data)
        guard let url = components.url else { throw EPUBServeError.notFound }
        return url
    }

    /// Drops a staged drawing; book addresses are left alone.
    func releaseVector(_ url: URL) {
        guard let parts = Self.parts(of: url), parts.host == vectorHost else { return }
        staged.remove(named: parts.encodedPath)
    }

    private func contentURL(encodedPath: String) -> URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = contentHost
        components.percentEncodedPath = encodedPath.hasPrefix("/") ? encodedPath : "/" + encodedPath
        // Scheme and host are fixed ASCII and the path is percent-encoded, so this always forms.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    func search(_ query: String) async throws -> [EPUBSearchResult] {
        switch content {
        case let .epub(package):
            return try EPUBSearchEngine.search(query, in: package)
        case let .html(document):
            let markup = try await document.markup()
            let title = chapterTitles.first ?? ""
            return try EPUBSearchEngine.search(
                query, chapterCount: 1, chapterTitle: { _ in title },
                chapterText: { _ in try EPUBTextExtractor.plainText(fromMarkup: markup, maxCharacters: .max) }
            )
        }
    }

    /// Drops cached chapters, subresources, staged vectors, and the decoded HTML document.
    func purge() {
        staged.removeAll()
        preparedChapters.purge()
        subresources.removeAll()
        if case let .html(document) = content { document.purge() }
    }

    // MARK: Serving

    private static let pathComponentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/;?#"))

    private static func encodedPath(_ archivePath: String) -> String {
        "/" + archivePath.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: pathComponentAllowed) ?? "" }
            .joined(separator: "/")
    }
    /// Lowercased host and the percent-encoded path without its leading slash.
    private static func parts(of url: URL) -> (host: String, encodedPath: String)? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme, let host = components.host?.lowercased() else { return nil }
        return (host, String(components.percentEncodedPath.drop { $0 == "/" }))
    }

    /// The spine index an app-generated document address carries; book references never have one.
    private static func chapterQuery(of url: URL) -> Int? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "c" }?.value.flatMap { Int($0) }
    }

    /// Whether spine item `index` is the file at the resolved archive `path`.
    private static func chapter(_ index: Int, of package: EPUBPackage, isAt path: String) -> Bool {
        guard package.chapters.indices.contains(index) else { return false }
        let chapterPath = package.chapters[index].path
        if chapterPath == path { return true }
        return (try? package.resolve(String(encodedPath(chapterPath).dropFirst()), relativeTo: "")) == path
    }

    private static func chapterType(_ chapter: EPUBChapter) -> String {
        EPUBServePolicy.baseType(EPUBMediaType.mimeType(forPath: chapter.path, declared: chapter.mediaType))
    }

    /// The bytes and type of the spine item itself. XHTML that is not well-formed XML would stop
    /// at the first error in WebKit's XML parser, so it is served as HTML instead (same policy).
    private static func chapterDocument(_ index: Int, from package: EPUBPackage) throws -> EPUBServedResource {
        var mime = chapterType(package.chapters[index])
        guard EPUBServePolicy.chapterTypes.contains(mime) else { throw EPUBServeError.unsupportedType }
        let data = try package.chapterData(at: index)
        var charset: String?
        if mime == "application/xhtml+xml", try !EPUBMarkupCheck.isWellFormedXML(data) {
            mime = "text/html"
            // The HTML parser would not default to XML's UTF-8.
            charset = xmlCharset(of: data)
        }
        let served = mime == "image/svg+xml" ? data : injectingHead(into: data, allowsPrepend: mime == "text/html")
        return EPUBServedResource(data: served, mimeType: mime, charset: charset)
    }

    /// The XML declaration's encoding, or UTF-8 (XML's default); nil when a byte order mark decides.
    private static func xmlCharset(of data: Data) -> String? {
        let head = [UInt8](data.prefix(256))
        if head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) || head.prefix(4).contains(0) { return nil }
        // Bytes, not Characters: "\r\n" is a single Character and XML whitespace includes CR and LF.
        var bytes = head[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard bytes.starts(with: Array("<?xml".utf8)),
              let end = bytes.indices.first(where: { bytes[$0...].starts(with: [0x3F, 0x3E]) }) else { return "utf-8" }
        let declaration = Array(bytes[..<end])
        let key = Array("encoding".utf8)
        let isSpace = { (byte: UInt8) in byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A }
        guard let start = declaration.indices.first(where: { index in
            index > 0 && isSpace(declaration[index - 1]) && declaration[index...].starts(with: key)
        }) else { return "utf-8" }
        // EncodingDecl ::= S 'encoding' Eq ('"' EncName '"' | "'" EncName "'"), Eq ::= S? '=' S?
        var index = start + key.count
        while index < declaration.count, isSpace(declaration[index]) { index += 1 }
        guard index < declaration.count, declaration[index] == 0x3D else { return "utf-8" }
        index += 1
        while index < declaration.count, isSpace(declaration[index]) { index += 1 }
        guard index < declaration.count, declaration[index] == 0x22 || declaration[index] == 0x27 else { return "utf-8" }
        let quote = declaration[index]
        index += 1
        guard let close = declaration[index...].firstIndex(of: quote) else { return "utf-8" }
        let name = declaration[index..<close]
        // EncName ::= [A-Za-z] ([A-Za-z0-9._] | '-')*
        let isLetter = { (byte: UInt8) in (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
        guard let first = name.first, isLetter(first), name.count <= 40,
              name.allSatisfy({ isLetter($0) || (0x30...0x39).contains($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D })
        else { return "utf-8" }
        return String(decoding: name, as: UTF8.self).lowercased()
    }

    private func buildTextDocument(_ index: Int) async throws -> EPUBServedResource {
        guard chapterTitles.indices.contains(index) else { throw EPUBServeError.notFound }
        let extraction: EPUBTextAnchors.Extraction
        switch content {
        case let .epub(package):
            let data = try package.chapterData(at: index)
            extraction = try EPUBTextAnchors.extract(fromMarkup: [UInt8](data))
        case let .html(document):
            let markup = try await document.markup()
            extraction = try EPUBTextAnchors.extract(fromMarkup: Array(markup.utf8))
        }
        try Task.checkCancellation()
        let paragraphs = extraction.paragraphs
        // Empty spans carry the source ids, so fragment links and TOC entries land on their
        // paragraph; they add no text, so search positions are unchanged.
        let spans = { (paragraph: Int) -> String in
            (extraction.anchors[paragraph] ?? []).map { "<span id=\"\(Self.escaped($0))\"></span>" }.joined()
        }
        var html = ""
        html.reserveCapacity(paragraphs.reduce(384) { $0 + $1.utf8.count + 16 })
        html += "<!DOCTYPE html><html"
        if let language, !language.isEmpty { html += " lang=\"\(Self.escaped(language))\"" }
        html += "><head><meta charset=\"utf-8\"/>" + Self.headMarkup
        html += "<title>\(Self.escaped(chapterTitles[index]))</title></head><body class=\"tv-text\">"
        for (offset, paragraph) in paragraphs.enumerated() {
            html += "<p>" + spans(offset) + Self.escaped(paragraph) + "</p>"
        }
        html += spans(paragraphs.count)
        if paragraphs.isEmpty {
            html += "<p class=\"tv-empty\">이 장에는 글자로 보여 줄 내용이 없어요. 그림만 있는 장이라면 보기 설정에서 ‘그림과 원래 서식’을 고르면 볼 수 있어요.</p>"
        }
        html += "</body></html>"
        return EPUBServedResource(data: Data(html.utf8), mimeType: "text/html", charset: "utf-8")
    }

    /// Escapes per Unicode scalar: a delimiter followed by a combining mark forms one `Character`
    /// that compares unequal to the bare delimiter, so a `Character` switch would let it through.
    static func escaped(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result.append(contentsOf: "&amp;".unicodeScalars)
            case "<": result.append(contentsOf: "&lt;".unicodeScalars)
            case ">": result.append(contentsOf: "&gt;".unicodeScalars)
            case "\"": result.append(contentsOf: "&quot;".unicodeScalars)
            case "'": result.append(contentsOf: "&#39;".unicodeScalars)
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    // MARK: Head injection

    /// Inserts `headMarkup` right after the document's `<head>` start tag (or a new head after
    /// `<html>`), keeping XHTML well formed. Documents in a non-ASCII-compatible encoding are left
    /// alone; the response header carries the same policy.
    static func injectingHead(into data: Data, allowsPrepend: Bool) -> Data {
        let meta = Array(headMarkup.utf8)
        enum Insertion {
            case keep
            case insert([UInt8], at: Int)
        }
        let action: Insertion = data.prefix(65_536).withUnsafeBytes { raw in
            let window = raw.bindMemory(to: UInt8.self)
            if window.starts(with: [0xFE, 0xFF]) || window.starts(with: [0xFF, 0xFE]) || window.prefix(512).contains(0) {
                return .keep
            }
            if let end = startTagEnd("head", in: window) {
                guard window[end - 1] != UInt8(ascii: "/") else { return .keep }
                return .insert(meta, at: end + 1)
            }
            if let end = startTagEnd("html", in: window), window[end - 1] != UInt8(ascii: "/") {
                return .insert(Array("<head>".utf8) + meta + Array("</head>".utf8), at: end + 1)
            }
            guard allowsPrepend else { return .keep }
            return .insert(meta, at: startTagEnd("!doctype", in: window).map { $0 + 1 } ?? 0)
        }
        switch action {
        case .keep:
            return data
        case let .insert(bytes, offset):
            return inserting(bytes, into: data, at: offset)
        }
    }

    private static func inserting(_ bytes: [UInt8], into data: Data, at offset: Int) -> Data {
        var result = Data(capacity: data.count + bytes.count)
        result.append(data.prefix(offset))
        result.append(contentsOf: bytes)
        result.append(data.dropFirst(offset))
        return result
    }

    /// Index of the `>` closing the first `<name …>` start tag, honoring quoted attribute values
    /// and skipping HTML/XML comments, processing instructions, and CDATA sections.
    private static func startTagEnd(_ name: String, in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        let pattern = Array(("<" + name).utf8)
        let commentOpen = Array("<!--".utf8)
        let commentClose = Array("-->".utf8)
        let piOpen = Array("<?".utf8)
        let piClose = Array("?>".utf8)
        let cdataOpen = Array("<![cdata[".utf8)
        let cdataClose = Array("]]>".utf8)

        guard bytes.count > pattern.count else { return nil }
        var index = 0
        while index + pattern.count < bytes.count {
            if bytes[index] == UInt8(ascii: "<") {
                if index + commentOpen.count <= bytes.count, matches(commentOpen, in: bytes, at: index) {
                    guard let close = indexOf(commentClose, in: bytes, from: index + commentOpen.count) else {
                        return nil
                    }
                    index = close + commentClose.count
                    continue
                }
                if index + piOpen.count <= bytes.count, matches(piOpen, in: bytes, at: index) {
                    guard let close = indexOf(piClose, in: bytes, from: index + piOpen.count) else {
                        return nil
                    }
                    index = close + piClose.count
                    continue
                }
                if index + cdataOpen.count <= bytes.count, matches(cdataOpen, in: bytes, at: index) {
                    guard let close = indexOf(cdataClose, in: bytes, from: index + cdataOpen.count) else {
                        return nil
                    }
                    index = close + cdataClose.count
                    continue
                }
                if matches(pattern, in: bytes, at: index) {
                    let next = bytes[index + pattern.count]
                    if next == UInt8(ascii: ">") || next == UInt8(ascii: "/") || next == 0x20 || next == 0x09
                        || next == 0x0A || next == 0x0D {
                        var cursor = index + pattern.count
                        var quote: UInt8?
                        while cursor < bytes.count {
                            let byte = bytes[cursor]
                            if let open = quote {
                                if byte == open { quote = nil }
                            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                                quote = byte
                            } else if byte == UInt8(ascii: ">") {
                                return cursor
                            }
                            cursor += 1
                        }
                        return nil
                    }
                }
            }
            index += 1
        }
        return nil
    }

    private static func indexOf(_ needle: [UInt8], in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, bytes.count >= start + needle.count else { return nil }
        let limit = bytes.count - needle.count
        var index = start
        while index <= limit {
            var matched = true
            for offset in 0..<needle.count {
                if bytes[index + offset] != needle[offset] {
                    matched = false
                    break
                }
            }
            if matched { return index }
            index += 1
        }
        return nil
    }

    private static func matches(_ pattern: [UInt8], in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        for offset in 0..<pattern.count {
            var byte = bytes[index + offset]
            if (0x41...0x5A).contains(byte) { byte += 0x20 }
            if byte != pattern[offset] { return false }
        }
        return true
    }

    // MARK: data: URLs

    private enum DataImage {
        case raster(Data)
        case vector(Data)
    }

    private static func decodeDataURL(_ source: String, maxRasterBytes: Int) throws -> DataImage {
        guard let comma = source.firstIndex(of: ",") else { throw EPUBServeError.unsupportedType }
        let header = source[source.index(source.startIndex, offsetBy: 5)..<comma].lowercased()
        let mime = EPUBServePolicy.baseType(String(header))
        let payload = source[source.index(after: comma)...]
        let isVector = mime == "image/svg+xml"
        guard isVector || EPUBServePolicy.rasterImageTypes.contains(mime) else { throw EPUBServeError.unsupportedType }
        let maxDecodedBytes = isVector ? EPUBServePolicy.maxStagedVectorBytes : maxRasterBytes
        let data: Data?
        if header.hasSuffix(";base64") {
            let maxEncodedBytes = ((maxDecodedBytes + 2) / 3) * 4 + (maxDecodedBytes / 32)
            guard payload.utf8.count <= maxEncodedBytes else { throw EPUBServeError.tooLarge }
            data = Data(base64Encoded: String(payload), options: .ignoreUnknownCharacters)
        } else {
            let maxEncodedBytes = maxDecodedBytes * 3
            guard payload.utf8.count <= maxEncodedBytes else { throw EPUBServeError.tooLarge }
            data = String(payload).removingPercentEncoding.map { Data($0.utf8) }
        }
        guard let data, !data.isEmpty else { throw EPUBServeError.unsupportedType }
        guard data.count <= maxDecodedBytes else { throw EPUBServeError.tooLarge }
        return isVector ? .vector(data) : .raster(data)
    }
}
