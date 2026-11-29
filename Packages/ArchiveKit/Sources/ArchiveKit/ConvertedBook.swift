import Foundation

/// Chapter order shared with conversion; text search loads one rendered body at a time.
public struct ConvertedChapterSource {
    private let load: () async throws -> ConvertedBook.Chapter?

    public init(count: Int, load: @escaping (Int) throws -> ConvertedBook.Chapter) {
        var index = 0
        self.load = {
            guard index < count else { return nil }
            defer { index += 1 }
            return try load(index)
        }
    }

    public init(next: @escaping () async throws -> ConvertedBook.Chapter?) {
        load = next
    }

    public func next() async throws -> ConvertedBook.Chapter? {
        try Task.checkCancellation()
        return try await load()
    }
}

/// A document converted from another format (FB2, DOCX, MOBI, Markdown) into the parts of an
/// EPUB 3 package. `ConvertedBookEPUBWriter` stores it as an ordinary EPUB, so the reader opens
/// it exactly like an EPUB. Chapter bodies are well-formed XHTML fragments; resources are
/// referenced from them as `ConvertedBook.resourceHref(path)`.
public struct ConvertedBook: Sendable {
    public struct Chapter: Sendable, Hashable {
        public var title: String
        /// Well-formed XHTML placed inside `<body>`.
        public var body: String

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }
    }

    public struct TOCEntry: Sendable, Hashable {
        public var title: String
        /// 0 = top level.
        public var depth: Int
        public var chapterIndex: Int
        /// Element id inside the chapter, without `#`.
        public var fragment: String?

        public init(title: String, depth: Int, chapterIndex: Int, fragment: String? = nil) {
            self.title = title
            self.depth = depth
            self.chapterIndex = chapterIndex
            self.fragment = fragment
        }
    }

    public struct Resource: Sendable, Hashable {
        /// Package-relative path such as `images/img0001.jpg`: ASCII letters, digits, `.`, `-`, `_`, `/`.
        public var path: String
        public var mediaType: String
        public var data: Data

        public init(path: String, mediaType: String, data: Data) {
            self.path = path
            self.mediaType = mediaType
            self.data = data
        }
    }

    public var title: String
    public var authors: [String]
    public var language: String?
    public var chapters: [Chapter]
    public var toc: [TOCEntry]
    public var resources: [Resource]
    /// Path of the cover image among `resources`.
    public var coverPath: String?
    /// Appended to `ConvertedBook.baseStylesheet`.
    public var stylesheet: String

    public init(
        title: String, authors: [String] = [], language: String? = nil, chapters: [Chapter],
        toc: [TOCEntry] = [], resources: [Resource] = [], coverPath: String? = nil, stylesheet: String = ""
    ) {
        self.title = title
        self.authors = authors
        self.language = language
        self.chapters = chapters
        self.toc = toc
        self.resources = resources
        self.coverPath = coverPath
        self.stylesheet = stylesheet
    }

    /// File name of chapter `index`; chapters share one folder, so a link between chapters is
    /// just this name (plus `#fragment`).
    public static func chapterFileName(_ index: Int) -> String {
        "ch" + String(format: "%04d", index + 1) + ".xhtml"
    }

    /// How a chapter document refers to a resource at package-relative `path`.
    public static func resourceHref(_ path: String) -> String { "../" + path }

    /// Href of a chapter (and optional fragment) from another chapter document.
    public static func chapterHref(_ index: Int, fragment: String? = nil) -> String {
        chapterFileName(index) + (fragment.map { "#" + encodeFragment($0) } ?? "")
    }

    /// Percent-encodes the characters an href fragment cannot hold literally.
    public static func encodeFragment(_ fragment: String) -> String {
        var result = ""
        for scalar in fragment.unicodeScalars {
            switch scalar {
            case "%", " ", "\"", "<", ">", "#", "\\", "^", "`", "{", "|", "}", "\t", "\n", "\r":
                for byte in String(scalar).utf8 { result += String(format: "%%%02X", byte) }
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Layout rules shared by every converted format; the reader's own theme CSS still decides
    /// colours, fonts and spacing (and overrides colours on every element).
    public static let baseStylesheet = """
    table { border-collapse: collapse; margin: 1em 0; }
    body table th, body table td { border: 1px solid color-mix(in srgb, currentColor 30%, transparent); \
    padding: 0.3em 0.6em; vertical-align: top; }
    blockquote { margin: 1em 0; padding-inline-start: 1em; \
    border-inline-start: 3px solid color-mix(in srgb, currentColor 30%, transparent); }
    pre { overflow-x: auto; padding: 0.75em; border-radius: 6px; font-size: 0.9em; }
    code, pre, kbd, samp { font-family: ui-monospace, Menlo, monospace; }
    body pre, body :not(pre) > code { background-color: color-mix(in srgb, currentColor 8%, transparent) !important; }
    :not(pre) > code { padding: 0.1em 0.3em; border-radius: 4px; font-size: 0.9em; }
    img { max-width: 100%; }
    .tv-center { text-align: center; }
    .tv-right { text-align: right; }
    .tv-underline { text-decoration: underline; }
    .tv-poem { margin: 1em 2em; }
    .tv-poem .tv-stanza { margin-bottom: 1em; }
    .tv-poem p { margin: 0; text-indent: 0; }
    .tv-epigraph, .tv-annotation { margin: 1em 0 1em 20%; font-style: italic; }
    .tv-text-author { text-align: right; font-style: italic; }
    .tv-subtitle { text-align: center; font-weight: bold; }
    .tv-empty-line { height: 1em; margin: 0; }
    """
}

public enum ConvertedBookError: Error, Equatable, Sendable {
    /// The bytes are not this format at all.
    case notRecognized
    /// The file is this format but its structure cannot be read.
    case damaged(String)
    /// DRM-encrypted: never decrypted (App Store policy).
    case drmProtected
    /// A valid file using a feature this reader does not implement (named in the payload).
    case unsupported(String)
    /// A size, count or depth bound was exceeded (named in the payload).
    case limitExceeded(String)
    /// Nothing readable: no text, no images.
    case empty
}

/// Bounds for every converter, in the spirit of `EPUBLimits`.
public struct ConvertedBookLimits: Sendable, Hashable {
    /// Bytes of the source file the converter reads.
    public var maxInputBytes: UInt64
    /// Decompressed / decoded text bytes (MOBI text records, XML documents).
    public var maxTextBytes: Int
    public var maxChapters: Int
    public var maxResources: Int
    /// One image.
    public var maxResourceBytes: Int
    public var maxTotalResourceBytes: Int
    public var maxTOCEntries: Int
    public var maxTOCDepth: Int
    /// Element nesting followed while converting a document tree.
    public var maxDepth: Int
    /// Elements plus text nodes of one parsed XML/HTML document.
    public var maxNodes: Int

    public init(
        maxInputBytes: UInt64 = 256 * 1_024 * 1_024,
        maxTextBytes: Int = 64 * 1_024 * 1_024,
        maxChapters: Int = 5_000,
        maxResources: Int = 5_000,
        maxResourceBytes: Int = 32 * 1_024 * 1_024,
        maxTotalResourceBytes: Int = 256 * 1_024 * 1_024,
        maxTOCEntries: Int = 10_000,
        maxTOCDepth: Int = 16,
        maxDepth: Int = 128,
        maxNodes: Int = 2_000_000
    ) {
        self.maxInputBytes = maxInputBytes
        self.maxTextBytes = maxTextBytes
        self.maxChapters = maxChapters
        self.maxResources = maxResources
        self.maxResourceBytes = maxResourceBytes
        self.maxTotalResourceBytes = maxTotalResourceBytes
        self.maxTOCEntries = maxTOCEntries
        self.maxTOCDepth = maxTOCDepth
        self.maxDepth = maxDepth
        self.maxNodes = maxNodes
    }

    public static let standard = ConvertedBookLimits()

    var markupBudget: MarkupElement.Budget {
        MarkupElement.Budget(maxNodes: maxNodes, maxAttributes: min(max(0, maxNodes), Int.max / 2) * 2, maxTextBytes: maxTextBytes)
    }

    func parseMarkup(_ data: Data, html: Bool = false, discardingTextIn: Set<String> = []) throws -> MarkupElement {
        let tree = try MarkupElement.parse(data, html: html, strict: !html, budget: markupBudget,
                                           discardingTextIn: discardingTextIn)
        func checkDepth(_ element: MarkupElement, depth: Int) throws {
            guard depth <= maxDepth else { throw MarkupElement.BudgetExceeded() }
            for case let .element(child) in element.children {
                try checkDepth(child, depth: depth + 1)
            }
        }
        try checkDepth(tree, depth: 0)
        return tree
    }

    /// Reads at most `maxInputBytes` of `url`; a larger file is refused before reading.
    func readInput(_ url: URL) throws -> Data {
        let size: UInt64
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let bytes = values.fileSize else { throw ConvertedBookError.notRecognized }
            size = UInt64(bytes)
        } catch let error as ConvertedBookError {
            throw error
        } catch {
            throw ConvertedBookError.damaged("파일을 읽을 수 없어요.")
        }
        guard size > 0 else { throw ConvertedBookError.empty }
        guard size <= maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: Int(clamping: min(size, UInt64(Int.max - 1))) + 1) ?? Data()
        }
        catch { throw ConvertedBookError.damaged("파일을 읽을 수 없어요.") }
        guard UInt64(data.count) <= maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        guard UInt64(data.count) == size else { throw ConvertedBookError.damaged("파일 크기") }
        return data
    }

    func readInput(_ url: URL, checkpoint: () async throws -> Void) async throws -> Data {
        try await checkpoint()
        let file = try ZipFile(url: url)
        guard file.byteCount > 0 else { throw ConvertedBookError.empty }
        guard file.byteCount <= maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        var data = Data()
        var offset: UInt64 = 0
        while offset < file.byteCount {
            try await checkpoint()
            let count = Int(min(file.byteCount - offset, 1 << 20))
            data.append(try file.read(at: offset, count: count))
            offset += UInt64(count)
        }
        return data
    }
}

/// Collects images for a converted book within `ConvertedBookLimits`.
struct ConvertedResourceSet {
    let limits: ConvertedBookLimits
    private(set) var resources: [ConvertedBook.Resource] = []
    private var totalBytes = 0
    private var pathByKey: [String: String] = [:]
    private var attempted = Set<String>()
    private var attemptedBytes = 0

    init(limits: ConvertedBookLimits) { self.limits = limits }

    /// The input budget is spent even if a read, inflate, decode or sniff fails.
    mutating func image(
        key: String, inputBytes: Int, maxInputPerImage: Int? = nil, load: () -> Data?
    ) -> String? {
        if let existing = pathByKey[key] { return existing }
        guard resources.count < limits.maxResources, attempted.insert(key).inserted,
              inputBytes > 0, inputBytes <= (maxInputPerImage ?? limits.maxResourceBytes),
              inputBytes <= limits.maxTotalResourceBytes - totalBytes,
              inputBytes <= limits.maxTotalResourceBytes - attemptedBytes else { return nil }
        attemptedBytes += inputBytes
        guard let data = load(), let type = ConvertedImageType.sniff(data),
              data.count <= limits.maxResourceBytes, data.count <= limits.maxTotalResourceBytes - totalBytes else { return nil }
        let path = "images/img" + String(format: "%04d", resources.count + 1) + "." + type.fileExtension
        resources.append(ConvertedBook.Resource(path: path, mediaType: type.mimeType, data: data))
        totalBytes += data.count
        pathByKey[key] = path
        return path
    }

    func path(forKey key: String) -> String? { pathByKey[key] }
    func hasAttempted(_ key: String) -> Bool { attempted.contains(key) }
}

/// Raster formats the EPUB viewer serves (`EPUBServePolicy.rasterImageTypes`), sniffed from bytes.
enum ConvertedImageType: Sendable {
    case png, jpeg, gif, webp

    static func sniff(_ data: Data) -> ConvertedImageType? {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if head.starts(with: Array("GIF87a".utf8)) || head.starts(with: Array("GIF89a".utf8)) { return .gif }
        if head.count == 12, head.starts(with: Array("RIFF".utf8)), Array(head[8..<12]) == Array("WEBP".utf8) { return .webp }
        return nil
    }

    var mimeType: String {
        switch self {
        case .png: return "image/png"
        case .jpeg: return "image/jpeg"
        case .gif: return "image/gif"
        case .webp: return "image/webp"
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .gif: return "gif"
        case .webp: return "webp"
        }
    }
}

/// XML-safe text for generated XHTML.
public enum XHTMLText {
    /// Escapes `& < > " '` and drops characters XML 1.0 forbids (C0 controls other than tab,
    /// LF and CR, and U+FFFE / U+FFFF). Per scalar, so a combining mark after `<` cannot hide it.
    public static func escape(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result.append(contentsOf: "&amp;".unicodeScalars)
            case "<": result.append(contentsOf: "&lt;".unicodeScalars)
            case ">": result.append(contentsOf: "&gt;".unicodeScalars)
            case "\"": result.append(contentsOf: "&quot;".unicodeScalars)
            case "'": result.append(contentsOf: "&#39;".unicodeScalars)
            default:
                if isAllowed(scalar) { result.append(scalar) }
            }
        }
        return String(result)
    }

    static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: return true
        case 0x00...0x1F, 0xFFFE, 0xFFFF: return false
        default: return true
        }
    }

    /// Whitespace runs collapsed and trimmed, for titles.
    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// A title of at most `limit` characters.
    static func shortTitle(_ text: String, limit: Int = 80) -> String {
        let collapsed = collapsed(text)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}

/// Single-byte legacy charsets that FB2 and MOBI books declare, decoded without Foundation's
/// platform-dependent encoding tables.
enum ConvertedTextDecoding {
    /// Decodes `bytes` declared as `charset` (an IANA name); nil for an unsupported charset.
    static func decode(_ bytes: [UInt8], charset: String) -> String? {
        switch normalizedName(charset) {
        case "utf8", "": return String(decoding: bytes, as: UTF8.self)
        case "windows1251", "cp1251", "xcp1251": return decodeSingleByte(bytes, high: cp1251)
        case "windows1252", "cp1252", "xcp1252": return decodeSingleByte(bytes, high: cp1252)
        case "iso88591", "latin1", "l1", "usascii", "ascii":
            return String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
        default: return nil
        }
    }

    private static func normalizedName(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func decodeSingleByte(_ bytes: [UInt8], high: [UInt16]) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        for byte in bytes {
            let value = byte < 0x80 ? UInt32(byte) : UInt32(high[Int(byte) - 0x80])
            scalars.append(Unicode.Scalar(value) ?? "\u{FFFD}")
        }
        return String(scalars)
    }

    /// 0x80–0xFF of windows-1251; 0x98 is unassigned.
    private static let cp1251: [UInt16] = [
        0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021, 0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F,
        0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0xFFFD, 0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F,
        0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7, 0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407,
        0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7, 0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x0457,
    ] + (0x0410...0x044F).map { UInt16($0) }

    /// 0x80–0xFF of windows-1252; 0x81, 0x8D, 0x8F, 0x90 and 0x9D are unassigned.
    private static let cp1252: [UInt16] = [
        0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD,
        0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178,
    ] + (0xA0...0xFF).map { UInt16($0) }

    /// The `encoding` of an XML declaration at the start of `bytes`, if any.
    static func xmlDeclaredEncoding(_ bytes: [UInt8]) -> String? {
        let head = bytes.prefix(512)
        guard head.starts(with: Array("<?xml".utf8)), let end = head.firstIndex(of: UInt8(ascii: ">")) else { return nil }
        let declaration = String(decoding: head[..<end], as: UTF8.self)
        guard let range = declaration.range(of: "encoding") else { return nil }
        var rest = declaration[range.upperBound...].drop { $0 == " " || $0 == "=" || $0 == "\t" || $0 == "\r" || $0 == "\n" }
        guard let quote = rest.first, quote == "\"" || quote == "'" else { return nil }
        rest = rest.dropFirst()
        guard let close = rest.firstIndex(of: quote) else { return nil }
        return String(rest[..<close])
    }

    /// UTF-8 XML bytes for a document in any charset above (BOM / UTF-16 handled by `MarkupDecoding`).
    static func xmlUTF8(_ data: Data) throws -> Data {
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) || bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE])
            || bytes.starts(with: [0x00, 0x3C]) || bytes.starts(with: [0x3C, 0x00]) {
            return data
        }
        let all = [UInt8](data)
        guard let charset = xmlDeclaredEncoding(all) else { return data }
        let name = normalizedName(charset)
        if name == "utf8" || name.hasPrefix("utf16") { return data }
        guard let text = decode(all, charset: charset) else { throw ConvertedBookError.unsupported("문자 인코딩 \(charset)") }
        return Data(text.utf8)
    }
}

/// Writes a `ConvertedBook` as an EPUB 3 file (`mimetype`, container, OPF, navigation document,
/// stylesheet, chapters and images) that `EPUBParser` opens like any other book.
public enum ConvertedBookEPUBWriter {
    /// Rejects a conversion that the EPUB pipeline could not read back.
    public static func validate(_ book: ConvertedBook) throws {
        let limits = EPUBLimits.standard
        guard !book.chapters.isEmpty else { throw ConvertedBookError.empty }
        guard book.chapters.count + book.resources.count <= Int(limits.archive.maxEntryCount) - 5,
              book.toc.count <= limits.maxTOCEntries else { throw ConvertedBookError.limitExceeded("문서 구성 요소 수") }
        guard book.chapters.allSatisfy({ UInt64($0.body.utf8.count + $0.title.utf8.count * 6 + 1_024) <= limits.maxChapterBytes }),
              book.resources.allSatisfy({ UInt64($0.data.count) <= limits.maxResourceBytes }) else {
            throw ConvertedBookError.limitExceeded("장 또는 이미지 크기")
        }
    }

    /// Vault books use the same EPUB parser without ever making a temporary plaintext package.
    public static func openInMemory(_ book: ConvertedBook) throws -> EPUBPackage {
        var entries: [InMemoryArchive.Record] = []
        try visitEntries(book) { path, data in
            entries.append(.init(entry: ArchiveEntry(path: path, kind: .file), bytes: data))
        }
        return try EPUBParser.parse(archive: InMemoryArchive(entries: entries, limits: .epubBook))
    }

    public static func write(_ book: ConvertedBook, to destination: URL) async throws {
        let metadata = try metadataEntries(book)
        let writer = try ZipArchiveWriter(destinationURL: destination)
        do {
            for (path, bytes) in metadata {
                try await writer.addData(bytes, path: path, compression: .stored)
            }
            for (index, chapter) in book.chapters.enumerated() {
                try Task.checkCancellation()
                let (path, bytes) = try chapterEntry(chapter, index: index, language: book.language)
                try await writer.addData(bytes, path: path, compression: .stored)
            }
            for resource in book.resources {
                try Task.checkCancellation()
                // Images are already compressed.
                try await writer.addData(resource.data, path: "OEBPS/" + resource.path, compression: .stored)
            }
            try await writer.finalize()
        } catch {
            await writer.cancel()
            throw error
        }
    }

    private static func visitEntries(_ book: ConvertedBook, _ visit: (String, Data) throws -> Void) throws {
        for (path, data) in try metadataEntries(book) { try visit(path, data) }
        for (index, chapter) in book.chapters.enumerated() {
            try Task.checkCancellation()
            let (path, bytes) = try chapterEntry(chapter, index: index, language: book.language)
            try visit(path, bytes)
        }
        for resource in book.resources {
            try Task.checkCancellation()
            try visit("OEBPS/" + resource.path, resource.data)
        }
    }

    private static func metadataEntries(_ book: ConvertedBook) throws -> [(String, Data)] {
        try validate(book)
        let limits = EPUBLimits.standard
        let opf = Data(packageDocument(book).utf8)
        let nav = Data(navigationDocument(book).utf8)
        let css = Data((ConvertedBook.baseStylesheet + "\n" + book.stylesheet).utf8)
        guard UInt64(max(opf.count, nav.count)) <= limits.maxMetadataDocumentBytes,
              UInt64(css.count) <= limits.maxResourceBytes else {
            throw ConvertedBookError.limitExceeded("목차 또는 문서 정보 크기")
        }
        return [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/content.opf", opf), ("OEBPS/nav.xhtml", nav), ("OEBPS/style.css", css),
        ]
    }

    private static func chapterEntry(
        _ chapter: ConvertedBook.Chapter, index: Int, language: String?
    ) throws -> (String, Data) {
        let bytes = Data(chapterDocument(chapter, language: language).utf8)
        guard UInt64(bytes.count) <= EPUBLimits.standard.maxChapterBytes else {
            throw ConvertedBookError.limitExceeded("장 크기")
        }
        return ("OEBPS/text/" + ConvertedBook.chapterFileName(index), bytes)
    }

    private static let containerXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
    <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
    </container>
    """

    static func packageDocument(_ book: ConvertedBook) -> String {
        let e = XHTMLText.escape
        var opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book-id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:identifier id="book-id">urn:uuid:\(UUID().uuidString.lowercased())</dc:identifier>
        <dc:title>\(e(book.title.isEmpty ? "제목 없음" : book.title))</dc:title>
        <dc:language>\(e(book.language.flatMap { $0.isEmpty ? nil : $0 } ?? "und"))</dc:language>

        """
        for author in book.authors where !author.isEmpty { opf += "<dc:creator>\(e(author))</dc:creator>\n" }
        let coverIndex = book.coverPath.flatMap { path in book.resources.firstIndex { $0.path == path } }
        if let coverIndex { opf += "<meta name=\"cover\" content=\"img\(coverIndex + 1)\"/>\n" }
        opf += "<meta property=\"dcterms:modified\">2000-01-01T00:00:00Z</meta>\n</metadata>\n<manifest>\n"
        opf += "<item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>\n"
        opf += "<item id=\"css\" href=\"style.css\" media-type=\"text/css\"/>\n"
        for index in book.chapters.indices {
            let svg = book.chapters[index].body.contains("<svg ") ? " properties=\"svg\"" : ""
            opf += "<item id=\"ch\(index + 1)\" href=\"text/\(ConvertedBook.chapterFileName(index))\" media-type=\"application/xhtml+xml\"\(svg)/>\n"
        }
        for (index, resource) in book.resources.enumerated() {
            let cover = index == coverIndex ? " properties=\"cover-image\"" : ""
            opf += "<item id=\"img\(index + 1)\" href=\"\(e(resource.path))\" media-type=\"\(e(resource.mediaType))\"\(cover)/>\n"
        }
        opf += "</manifest>\n<spine>\n"
        for index in book.chapters.indices { opf += "<itemref idref=\"ch\(index + 1)\"/>\n" }
        opf += "</spine>\n</package>\n"
        return opf
    }

    static func navigationDocument(_ book: ConvertedBook) -> String {
        var entries = book.toc.filter { book.chapters.indices.contains($0.chapterIndex) && !$0.title.isEmpty }
        if entries.isEmpty {
            entries = book.chapters.enumerated().map { ConvertedBook.TOCEntry(title: $1.title, depth: 0, chapterIndex: $0) }
        }
        var nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><meta charset="utf-8"/><title>목차</title></head>
        <body><nav epub:type="toc" id="toc"><h1>목차</h1>
        """
        // Depths are clamped so each entry is at most one level below the previous one.
        var open = 0
        var first = true
        for entry in entries {
            let depth = first ? 0 : min(max(entry.depth, 0), open + 1)
            if first {
                nav += "<ol>"
            } else if depth > open {
                nav += "<ol>"
            } else {
                nav += "</li>"
                for _ in 0..<(open - depth) { nav += "</ol></li>" }
            }
            let href = "text/" + ConvertedBook.chapterHref(entry.chapterIndex, fragment: entry.fragment)
            nav += "<li><a href=\"\(XHTMLText.escape(href))\">\(XHTMLText.escape(entry.title))</a>"
            open = depth
            first = false
        }
        nav += "</li>"
        for _ in 0..<open { nav += "</ol></li>" }
        nav += "</ol></nav></body></html>\n"
        return nav
    }

    static func chapterDocument(_ chapter: ConvertedBook.Chapter, language: String?) -> String {
        let lang = language.flatMap { $0.isEmpty ? nil : XHTMLText.escape($0) }
        let langAttributes = lang.map { " lang=\"\($0)\" xml:lang=\"\($0)\"" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"\(langAttributes)>
        <head><meta charset="utf-8"/><title>\(XHTMLText.escape(chapter.title))</title>
        <link rel="stylesheet" type="text/css" href="../style.css"/></head>
        <body>\(chapter.body)</body>
        </html>

        """
    }
}

/// Splits a flat list of top-level blocks into chapters at the shallowest heading level that
/// occurs more than once (a single document title does not split), bounded by `maxChapters`.
struct ConvertedChapterSplitter {
    /// Heading level (1–6) of each block, nil for other blocks.
    static func splitPoints(levels: [Int?], maxChapters: Int) -> [Int] {
        let maxChapters = max(1, maxChapters)
        var counts: [Int: Int] = [:]
        for case let level? in levels { counts[level, default: 0] += 1 }
        guard let splitLevel = counts.keys.sorted().first(where: { counts[$0, default: 0] > 1 }) else { return [0] }
        // Content before the first split heading (a title, a preface) stays a chapter of its own.
        var points = [0]
        for (index, level) in levels.enumerated() where index > 0 {
            if let level, level <= splitLevel { points.append(index) }
        }
        // Merge evenly when there are more headings than the chapter budget allows.
        if points.count > maxChapters {
            let stride = (points.count + maxChapters - 1) / maxChapters
            points = points.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        }
        return points
    }
}
