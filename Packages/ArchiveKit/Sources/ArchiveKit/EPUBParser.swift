import Foundation

public enum EPUBParser {
    /// `dc:creator` values kept; later creators are ignored.
    static let maxAuthors = 64
    /// UTF-8 bytes kept per metadata field.
    static let maxMetadataFieldBytes = 4_096
    /// UTF-8 bytes kept per TOC label.
    static let maxTOCLabelBytes = 1_024
    /// Manifest `fallback` hops followed from one spine item.
    static let maxFallbackChain = 16

    public static func open(fileURL: URL, limits: EPUBLimits = .standard) throws -> EPUBPackage {
        let reader: ZipArchiveReader
        do {
            reader = try ZipArchiveReader(fileURL: fileURL, limits: limits.archive)
        } catch let error as ArchiveOpenError {
            throw EPUBError.archive(error)
        }
        return try parse(archive: reader, limits: limits)
    }

    /// Reads only container.xml, encryption.xml, the package document and its
    /// navigation document or NCX; chapters and resources are read on demand.
    public static func parse(archive: any ArchiveReading, limits: EPUBLimits = .standard) throws -> EPUBPackage {
        try Task.checkCancellation()
        let index = try EPUBArchiveIndex(archive: archive)
        let packagePath = try packageDocumentPath(index: index, limits: limits)
        let opf = try document(at: packagePath, index: index, limits: limits, overBudget: .malformedPackageDocument)
        guard let opf, let package = opf.firstDescendant("package"),
              let manifestElement = package.firstDescendant("manifest") else {
            throw EPUBError.malformedPackageDocument
        }
        let version: EPUBVersion = (package.attribute("version") ?? "").hasPrefix("3") ? .epub3 : .epub2
        let fields = package.firstDescendant("metadata").map { metadataFields($0) } ?? []
        let metadata = readMetadata(fields, uniqueID: package.attribute("unique-identifier"))
        let bookPrePaginated = fields.contains {
            $0.localName == "meta" && $0.attribute("property") == "rendition:layout"
                && $0.textContent(limit: maxMetadataFieldBytes).trimmingCharacters(in: .whitespacesAndNewlines)
                    == "pre-paginated"
        }

        // Only items naming an existing file are kept, and their count and retained id/path
        // bytes stay within the archive's own entry and name budgets.
        let maxManifestItems = Int(clamping: limits.archive.maxEntryCount)
        let maxRetainedBytes = Int(clamping: limits.archive.maxIndexNameBytes)
        let manifestItems = manifestElement.descendants("item")
        let initialManifestCapacity = min(manifestItems.count, maxManifestItems)
        let packageBase = EPUBPath.BaseDirectory(filePath: packagePath)
        var retainedBytes = 0
        var manifest: [EPUBManifestItem] = []
        manifest.reserveCapacity(initialManifestCapacity)
        var manifestByID: [String: EPUBManifestItem] = [:]
        manifestByID.reserveCapacity(initialManifestCapacity)
        var mediaTypeByPath: [String: String] = [:]
        mediaTypeByPath.reserveCapacity(initialManifestCapacity)
        var fallbackByID: [String: String] = [:]
        for item in manifestItems {
            guard let id = item.attribute("id"), !id.isEmpty, manifestByID[id] == nil,
                  let href = item.attribute("href"),
                  let decoded = EPUBPath.percentDecode(EPUBPath.split(href).path),
                  let normalized = EPUBPath.normalize(decoded, relativeTo: packageBase),
                  !normalized.isEmpty, let path = index.existingPath(normalized) else { continue }
            retainedBytes += id.utf8.count + path.utf8.count
            guard manifest.count < maxManifestItems, retainedBytes <= maxRetainedBytes else {
                throw EPUBError.malformedPackageDocument
            }
            let mediaType = EPUBMediaType.mimeType(forPath: path, declared: item.attribute("media-type"))
            let propertiesAttr = item.attribute("properties") ?? ""
            let properties: Set<String> = propertiesAttr.isEmpty
                ? []
                : Set(propertiesAttr.split(whereSeparator: \.isWhitespace).map(String.init))
            let entry = EPUBManifestItem(id: id, path: path, mediaType: mediaType, properties: properties)
            manifest.append(entry)
            manifestByID[id] = entry
            if mediaTypeByPath[path] == nil { mediaTypeByPath[path] = mediaType }
            if let fallback = item.attribute("fallback"), !fallback.isEmpty { fallbackByID[id] = fallback }
        }
        let obfuscated = try obfuscatedFonts(index: index, limits: limits, mediaTypeByPath: mediaTypeByPath)
        func isReadable(_ item: EPUBManifestItem) -> Bool {
            index.existingPath(item.path) == item.path
                && !EPUBArchiveIndex.refusesReading(item.path, obfuscatedFonts: obfuscated)
        }

        let spine = package.firstDescendant("spine")
        let itemrefs = spine?.descendants("itemref") ?? []
        let initialSpineCapacity = min(itemrefs.count, manifest.count)
        // A chapter is one spine item: only a repeated itemref is dropped, so distinct items that
        // share a fallback document stay separate chapters.
        var chapters: [EPUBChapter] = []
        chapters.reserveCapacity(initialSpineCapacity)
        var spineIDs: Set<String> = []
        spineIDs.reserveCapacity(initialSpineCapacity)
        // A target naming a spine item's own document lands on that item's chapter; a target
        // naming a resolved fallback document lands on the first chapter showing it.
        var chapterIndexBySpinePath: [String: Int] = [:]
        chapterIndexBySpinePath.reserveCapacity(initialSpineCapacity)
        var chapterIndexByPath: [String: Int] = [:]
        chapterIndexByPath.reserveCapacity(initialSpineCapacity)
        for itemref in itemrefs {
            guard let idref = itemref.attribute("idref"), let primary = manifestByID[idref],
                  !spineIDs.contains(primary.id),
                  let item = spineDocument(primary, manifestByID: manifestByID, fallbackByID: fallbackByID,
                                           isReadable: isReadable) else { continue }
            spineIDs.insert(primary.id)
            if isReadable(primary), chapterIndexBySpinePath[primary.path] == nil {
                chapterIndexBySpinePath[primary.path] = chapters.count
            }
            if chapterIndexByPath[item.path] == nil { chapterIndexByPath[item.path] = chapters.count }
            // An itemref's own rendition:layout property overrides the book's.
            let itemProperties = (itemref.attribute("properties") ?? "").split(whereSeparator: \.isWhitespace)
            let prePaginated = itemProperties.contains("rendition:layout-pre-paginated")
                || (bookPrePaginated && !itemProperties.contains("rendition:layout-reflowable"))
            chapters.append(EPUBChapter(
                index: chapters.count, manifestID: item.id, path: item.path, mediaType: item.mediaType,
                isLinear: itemref.attribute("linear")?.lowercased() != "no", title: nil, isPrePaginated: prePaginated
            ))
        }
        guard !chapters.isEmpty else { throw EPUBError.emptySpine }
        chapterIndexByPath.merge(chapterIndexBySpinePath) { _, spineItem in spineItem }

        var builder = TOCBuilder(index: index, chapterIndexByPath: chapterIndexByPath, limits: limits)
        var tocSource = EPUBTOCSource.spine
        if let nav = manifest.first(where: { $0.properties.contains("nav") && EPUBMediaType.isHTML($0.mediaType) }),
           index.existingPath(nav.path) == nav.path {
            try builder.readNavigationDocument(at: nav.path)
            if !builder.entries.isEmpty { tocSource = .navigationDocument }
        }
        if builder.entries.isEmpty {
            builder.reset()
            let ncxID = spine?.attribute("toc")
            let ncx = ncxID.flatMap { manifestByID[$0] }
                ?? manifest.first { $0.mediaType == "application/x-dtbncx+xml" }
            if let ncx, index.existingPath(ncx.path) == ncx.path {
                try builder.readNCX(at: ncx.path)
                if !builder.entries.isEmpty { tocSource = .ncx }
            }
        }
        let toc: [EPUBTOCEntry]
        if builder.entries.isEmpty {
            let count = min(chapters.count, max(0, limits.maxTOCEntries))
            var fallbackTOC: [EPUBTOCEntry] = []
            fallbackTOC.reserveCapacity(count)
            for i in 0..<count {
                fallbackTOC.append(EPUBTOCEntry(id: i, title: "\(i + 1)장", depth: 0, chapterIndex: i, fragment: nil))
            }
            toc = fallbackTOC
        } else {
            toc = builder.entries
            var assignedTitles = Set<Int>()
            assignedTitles.reserveCapacity(min(chapters.count, toc.count))
            for entry in toc {
                if let chapter = entry.chapterIndex, chapters.indices.contains(chapter),
                   assignedTitles.insert(chapter).inserted {
                    let current = chapters[chapter]
                    chapters[chapter] = EPUBChapter(
                        index: current.index, manifestID: current.manifestID, path: current.path,
                        mediaType: current.mediaType, isLinear: current.isLinear, title: entry.title,
                        isPrePaginated: current.isPrePaginated
                    )
                }
            }
        }

        return EPUBPackage(
            index: index, version: version, packagePath: packagePath, metadata: metadata,
            manifest: manifest, chapters: chapters, toc: toc, tocSource: tocSource,
            coverPath: coverPath(metadataFields: fields, manifest: manifest, manifestByID: manifestByID,
                                 packagePath: packagePath, index: index, isReadable: isReadable),
            chapterIndexByPath: chapterIndexByPath, mediaTypeByPath: mediaTypeByPath,
            obfuscatedFonts: obfuscated, limits: limits
        )
    }

    /// Reads and parses a bounded metadata document. A tree over `MarkupElement.Budget.metadata`
    /// throws `overBudget`, or yields nil when `overBudget` is nil. A non-nil `notWellFormed`
    /// parses strictly and throws it for any markup that is not well-formed.
    static func document(
        at path: String, index: EPUBArchiveIndex, limits: EPUBLimits, html: Bool = false, overBudget: EPUBError?,
        notWellFormed: EPUBError? = nil
    ) throws -> MarkupElement? {
        let data = try index.read(path, maxBytes: limits.maxMetadataDocumentBytes)
        do {
            return try MarkupElement.parse(data, html: html, strict: notWellFormed != nil)
        } catch is MarkupElement.BudgetExceeded {
            if let overBudget { throw overBudget }
            return nil
        } catch is MarkupElement.NotWellFormed {
            throw notWellFormed ?? EPUBError.malformedPackageDocument
        }
    }

    /// The spine item itself when it is a readable chapter document, else the first readable
    /// one along its manifest `fallback` chain (bounded, cycles stop the walk).
    private static func spineDocument(
        _ primary: EPUBManifestItem, manifestByID: [String: EPUBManifestItem], fallbackByID: [String: String],
        isReadable: (EPUBManifestItem) -> Bool
    ) -> EPUBManifestItem? {
        var item = primary
        var visited: Set<String> = []
        while visited.count <= maxFallbackChain, visited.insert(item.id).inserted {
            if EPUBMediaType.isChapterDocument(item.mediaType), isReadable(item) { return item }
            guard let next = fallbackByID[item.id].flatMap({ manifestByID[$0] }) else { return nil }
            item = next
        }
        return nil
    }

    // MARK: Container and encryption

    private static func packageDocumentPath(index: EPUBArchiveIndex, limits: EPUBLimits) throws -> String {
        guard let containerPath = index.existingPath("META-INF/container.xml") else { throw EPUBError.notEPUB }
        guard let container = try document(at: containerPath, index: index, limits: limits,
                                           overBudget: .malformedContainer, notWellFormed: .malformedContainer) else {
            throw EPUBError.malformedContainer
        }
        let rootfiles = container.descendants("rootfile").filter { !($0.attribute("full-path") ?? "").isEmpty }
        let rootfile = rootfiles.first { $0.attribute("media-type")?.lowercased() == "application/oebps-package+xml" }
            ?? rootfiles.first
        guard let fullPath = rootfile?.attribute("full-path") else { throw EPUBError.malformedContainer }
        guard let normalized = EPUBPath.normalize(fullPath, relativeToFile: ""), !normalized.isEmpty else {
            throw EPUBError.unsafeResourcePath(fullPath)
        }
        if let path = index.existingPath(normalized) { return path }
        // OCF full-path is a plain path, but some packagers percent-encode it.
        if let decoded = EPUBPath.percentDecode(fullPath[...]),
           let normalized = EPUBPath.normalize(decoded, relativeToFile: ""),
           let path = index.existingPath(normalized) {
            return path
        }
        throw EPUBError.missingPackageDocument
    }

    private static let fontObfuscationMethods: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#rc",
    ]

    /// Children an obfuscation record may carry besides its method and cipher data.
    private static let optionalRecordChildren: Set<String> = ["keyinfo", "encryptionproperties"]

    /// Archive paths of obfuscated fonts. Fails closed: when encryption.xml exists, a document
    /// that is not well-formed, and everything that is not a complete font-obfuscation record,
    /// throws `drmProtected` (see `EPUBError`).
    /// `META-INF/rights.xml` alone does not mark a book as protected.
    private static func obfuscatedFonts(
        index: EPUBArchiveIndex, limits: EPUBLimits, mediaTypeByPath: [String: String]
    ) throws -> Set<String> {
        guard let path = index.existingPath("META-INF/encryption.xml") else { return [] }
        guard let document = try document(at: path, index: index, limits: limits, overBudget: .drmProtected,
                                          notWellFormed: .drmProtected) else {
            throw EPUBError.drmProtected
        }
        let roots = document.childElements
        guard roots.count == 1, let root = roots.first, root.localName == "encryption" else {
            throw EPUBError.drmProtected
        }
        var fonts: Set<String> = []
        for record in root.childElements {
            guard record.localName == "encrypteddata" else { throw EPUBError.drmProtected }
            let parts = record.childElements
            let methods = parts.filter { $0.localName == "encryptionmethod" }
            let cipherData = parts.filter { $0.localName == "cipherdata" }
            guard methods.count == 1, cipherData.count == 1,
                  parts.allSatisfy({ ["encryptionmethod", "cipherdata"].contains($0.localName)
                      || optionalRecordChildren.contains($0.localName) }),
                  let method = methods[0].attribute("algorithm")?.trimmingCharacters(in: .whitespaces).lowercased(),
                  fontObfuscationMethods.contains(method) else {
                throw EPUBError.drmProtected
            }
            let references = cipherData[0].childElements
            guard references.count == 1, references[0].localName == "cipherreference",
                  let uri = references[0].attribute("uri"),
                  let font = obfuscatedFontPath(uri, index: index, mediaTypeByPath: mediaTypeByPath) else {
                throw EPUBError.drmProtected
            }
            fonts.insert(font)
        }
        return fonts
    }

    /// An OCF-root-relative reference to one existing font entry: no fragment, query or scheme.
    private static func obfuscatedFontPath(
        _ uri: String, index: EPUBArchiveIndex, mediaTypeByPath: [String: String]
    ) -> String? {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("#"), !trimmed.contains("?"),
              let decoded = EPUBPath.percentDecode(trimmed[...]),
              let normalized = EPUBPath.normalize(decoded, relativeToFile: ""),
              let path = index.existingPath(normalized),
              !EPUBArchiveIndex.refusesReading(path, obfuscatedFonts: []),
              EPUBMediaType.isFont(EPUBMediaType.mimeType(forPath: path, declared: mediaTypeByPath[path])) else {
            return nil
        }
        return path
    }

    // MARK: Package document

    /// Direct children of `<metadata>` (and of a legacy OPF 1.x `<dc-metadata>` or
    /// `<x-metadata>` child); nested elements are never package metadata.
    private static func metadataFields(_ metadata: MarkupElement) -> [MarkupElement] {
        metadata.childElements.flatMap {
            $0.localName == "dc-metadata" || $0.localName == "x-metadata" ? $0.childElements : [$0]
        }
    }

    private static func readMetadata(_ fields: [MarkupElement], uniqueID: String?) -> EPUBMetadata {
        func text(_ field: MarkupElement) -> String { field.textContent(limit: maxMetadataFieldBytes) }
        func first(_ name: String) -> String? {
            for field in fields where field.localName == name {
                let value = text(field)
                if !value.isEmpty { return value }
            }
            return nil
        }
        var authors: [String] = []
        for field in fields where field.localName == "creator" {
            guard authors.count < maxAuthors else { break }
            let value = text(field)
            if !value.isEmpty { authors.append(value) }
        }
        let identifiers = fields.filter { $0.localName == "identifier" }
        let identifier = identifiers.first { uniqueID != nil && $0.attribute("id") == uniqueID }
            .map(text).flatMap { $0.isEmpty ? nil : $0 } ?? first("identifier")
        return EPUBMetadata(title: first("title"), authors: authors, language: first("language"), identifier: identifier)
    }

    /// Image candidates in priority order: EPUB 3 `cover-image`, EPUB 2 `<meta name="cover">`
    /// as a manifest id, then as an href resolved against the OPF, then an image named "cover".
    /// When no candidate is an image, a declared non-image cover document is returned.
    private static func coverPath(
        metadataFields: [MarkupElement], manifest: [EPUBManifestItem],
        manifestByID: [String: EPUBManifestItem], packagePath: String, index: EPUBArchiveIndex,
        isReadable: (EPUBManifestItem) -> Bool
    ) -> String? {
        var declared = manifest.filter { $0.properties.contains("cover-image") }
        let coverMeta = metadataFields.first { $0.localName == "meta" && $0.attribute("name")?.lowercased() == "cover" }
        if let content = coverMeta?.attribute("content")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !content.isEmpty {
            if let item = manifestByID[content] { declared.append(item) }
            // Some packagers write the cover's href instead of its manifest id.
            if let decoded = EPUBPath.percentDecode(EPUBPath.split(content).path),
               let normalized = EPUBPath.normalize(decoded, relativeToFile: packagePath),
               let path = index.existingPath(normalized) {
                declared += manifest.filter { $0.path == path }
            }
        }
        let readable = declared.filter(isReadable)
        if let image = readable.first(where: { EPUBMediaType.isImage($0.mediaType) }) { return image.path }
        if let named = manifest.first(where: {
            EPUBMediaType.isImage($0.mediaType) && isReadable($0) &&
                ($0.id.lowercased().contains("cover") ||
                    ($0.path.split(separator: "/").last ?? "").lowercased().contains("cover"))
        }) {
            return named.path
        }
        return readable.first?.path
    }
}

/// Flattens nav `<ol>` trees and NCX `navPoint` trees, keeping depth and bounded by the limits.
/// Work is bounded too: at most four list items or nav points are visited per allowed entry,
/// and each label reads at most `EPUBParser.maxTOCLabelBytes`.
private struct TOCBuilder {
    let index: EPUBArchiveIndex
    let chapterIndexByPath: [String: Int]
    let limits: EPUBLimits
    private(set) var entries: [EPUBTOCEntry] = []
    private var visits = 0
    private let maxVisits: Int

    init(index: EPUBArchiveIndex, chapterIndexByPath: [String: Int], limits: EPUBLimits) {
        self.index = index
        self.chapterIndexByPath = chapterIndexByPath
        self.limits = limits
        maxVisits = min(max(0, limits.maxTOCEntries), Int.max / 4) * 4
    }

    mutating func reset() {
        entries = []
        visits = 0
    }

    /// A navigation document over the tree budget is ignored so the next TOC source is tried.
    mutating func readNavigationDocument(at path: String) throws {
        guard let document = try EPUBParser.document(at: path, index: index, limits: limits, html: true,
                                                     overBudget: nil) else { return }
        let navs = document.descendants("nav")
        guard let toc = navs.first(where: {
            ($0.attribute("type") ?? "").split(whereSeparator: \.isWhitespace).contains("toc")
        }), let list = toc.firstDescendant("ol") else { return }
        entries.reserveCapacity(min(chapterIndexByPath.count, max(0, limits.maxTOCEntries)))
        walkList(list, depth: 0, base: path, baseDirectory: EPUBPath.BaseDirectory(filePath: path))
    }

    mutating func readNCX(at path: String) throws {
        guard let document = try EPUBParser.document(at: path, index: index, limits: limits, overBudget: nil),
              let navMap = document.firstDescendant("navmap") else { return }
        entries.reserveCapacity(min(chapterIndexByPath.count, max(0, limits.maxTOCEntries)))
        walkNavPoints(navMap, depth: 0, base: path, baseDirectory: EPUBPath.BaseDirectory(filePath: path))
    }

    private var isFull: Bool { entries.count >= limits.maxTOCEntries || visits >= maxVisits }

    private mutating func walkList(_ list: MarkupElement, depth: Int, base: String, baseDirectory: EPUBPath.BaseDirectory) {
        guard depth < limits.maxTOCDepth else { return }
        for case .element(let item) in list.children where item.localName == "li" {
            guard !isFull else { return }
            visits += 1
            var label: MarkupElement?
            for case .element(let child) in item.children where child.localName == "a" || child.localName == "span" {
                label = child
                break
            }
            let title = label?.textContent(limit: EPUBParser.maxTOCLabelBytes, alternatives: true) ?? ""
            append(
                title: title, href: label?.localName == "a" ? label?.attribute("href") : nil,
                depth: depth, base: base, baseDirectory: baseDirectory
            )
            if let nested = item.firstChild("ol") {
                walkList(nested, depth: depth + 1, base: base, baseDirectory: baseDirectory)
            }
        }
    }

    private mutating func walkNavPoints(_ parent: MarkupElement, depth: Int, base: String, baseDirectory: EPUBPath.BaseDirectory) {
        guard depth < limits.maxTOCDepth else { return }
        for case .element(let point) in parent.children where point.localName == "navpoint" {
            guard !isFull else { return }
            visits += 1
            let title = point.firstChild("navlabel")?.firstChild("text")?
                .textContent(limit: EPUBParser.maxTOCLabelBytes) ?? ""
            append(
                title: title, href: point.firstChild("content")?.attribute("src"),
                depth: depth, base: base, baseDirectory: baseDirectory
            )
            walkNavPoints(point, depth: depth + 1, base: base, baseDirectory: baseDirectory)
        }
    }

    private mutating func append(
        title: String, href: String?, depth: Int, base: String, baseDirectory: EPUBPath.BaseDirectory
    ) {
        guard !title.isEmpty else { return }
        var chapterIndex: Int?
        var fragment: String?
        if let href {
            let reference = EPUBPath.split(href)
            fragment = reference.fragment.flatMap { $0.isEmpty ? nil : EPUBPath.percentDecode($0) }
            if reference.path.isEmpty {
                chapterIndex = chapterIndexByPath[base]
            } else if let decoded = EPUBPath.percentDecode(reference.path),
                      let normalized = EPUBPath.normalize(decoded, relativeTo: baseDirectory),
                      let path = index.existingPath(normalized) {
                chapterIndex = chapterIndexByPath[path]
            }
            if chapterIndex == nil { fragment = nil }
        }
        entries.append(EPUBTOCEntry(id: entries.count, title: title, depth: depth,
                                    chapterIndex: chapterIndex, fragment: fragment))
    }
}
