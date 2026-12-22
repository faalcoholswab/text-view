import Foundation

public enum EPUBParser {
    static let maxAuthors = 64
    static let maxMetadataFieldBytes = 4_096
    static let maxTOCLabelBytes = 1_024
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
        let bookPrePaginated = isPrePaginated(fields)
        let manifest = try readManifest(manifestElement, packagePath: packagePath, index: index, limits: limits)
        let obfuscated = try obfuscatedFonts(index: index, limits: limits, mediaTypeByPath: manifest.mediaTypeByPath)
        func isReadable(_ item: EPUBManifestItem) -> Bool {
            isPresent(item, in: index) && !EPUBArchiveIndex.refusesReading(item.path, obfuscatedFonts: obfuscated)
        }

        let spine = package.firstDescendant("spine")
        let asciiWhitespace = CharacterSet(charactersIn: " \t\n\u{0B}\u{0C}\r")
        let pageProgressionDirection = spine?.attribute("page-progression-direction").flatMap {
            EPUBPageProgressionDirection(rawValue: $0.trimmingCharacters(in: asciiWhitespace))
        } ?? .default
        let spineItems = readSpine(spine, manifest: manifest, bookPrePaginated: bookPrePaginated, isReadable: isReadable)
        var chapters = spineItems.chapters
        let chapterIndexByPath = spineItems.chapterIndexByPath
        guard !chapters.isEmpty else { throw EPUBError.emptySpine }

        let toc: [EPUBTOCEntry]
        let tocSource: EPUBTOCSource
        if let declared = try declaredTOC(spine: spine, manifest: manifest, chapterIndexByPath: chapterIndexByPath,
                                          index: index, limits: limits) {
            toc = declared.entries
            tocSource = declared.source
            assignTitles(from: toc, to: &chapters)
        } else {
            toc = spineTOC(chapterCount: chapters.count, limits: limits)
            tocSource = .spine
        }

        return EPUBPackage(
            index: index, version: version, packagePath: packagePath, metadata: metadata,
            manifest: manifest.items, chapters: chapters, toc: toc, tocSource: tocSource,
            coverPath: coverPath(metadataFields: fields, manifest: manifest.items, manifestByID: manifest.byID,
                                 packagePath: packagePath, index: index, isReadable: isReadable),
            chapterIndexByPath: chapterIndexByPath, mediaTypeByPath: manifest.mediaTypeByPath,
            obfuscatedFonts: obfuscated, limits: limits, pageProgressionDirection: pageProgressionDirection
        )
    }

    private struct Manifest {
        var items: [EPUBManifestItem] = []
        var byID: [String: EPUBManifestItem] = [:]
        var mediaTypeByPath: [String: String] = [:]
        var fallbackByID: [String: String] = [:]
    }

    private static func isPresent(_ item: EPUBManifestItem, in index: EPUBArchiveIndex) -> Bool {
        index.existingPath(item.path) == item.path
    }

    private static func isPrePaginated(_ fields: [MarkupElement]) -> Bool {
        fields.contains {
            $0.localName == "meta" && $0.attribute("property") == "rendition:layout"
                && $0.textContent(limit: maxMetadataFieldBytes).trimmingCharacters(in: .whitespacesAndNewlines)
                    == "pre-paginated"
        }
    }

    private static func readManifest(
        _ element: MarkupElement, packagePath: String, index: EPUBArchiveIndex, limits: EPUBLimits
    ) throws -> Manifest {
        let maxItems = Int(clamping: limits.archive.maxEntryCount)
        let maxRetainedBytes = Int(clamping: limits.archive.maxIndexNameBytes)
        let elements = element.descendants("item")
        let initialCapacity = min(elements.count, maxItems)
        let packageBase = EPUBPath.BaseDirectory(filePath: packagePath)
        var retainedCount = 0
        var retainedBytes = 0
        var manifest = Manifest()
        manifest.items.reserveCapacity(initialCapacity)
        manifest.byID.reserveCapacity(initialCapacity)
        manifest.mediaTypeByPath.reserveCapacity(initialCapacity)
        for item in elements {
            guard let id = item.attribute("id"), !id.isEmpty, manifest.byID[id] == nil,
                  let href = item.attribute("href"),
                  let decoded = EPUBPath.percentDecode(EPUBPath.split(href).path), !decoded.isEmpty,
                  let normalized = EPUBPath.normalize(decoded, relativeTo: packageBase),
                  !normalized.isEmpty else { continue }
            let path = index.existingPath(normalized)
            let fallback = item.attribute("fallback").flatMap { $0.isEmpty ? nil : $0 }
            guard let retainedValue = path ?? fallback else { continue }
            if let missingItemIndex = manifest.fallbackByID.index(forKey: id) {
                guard path != nil else { continue }
                let (missingID, missingFallback) = manifest.fallbackByID.remove(at: missingItemIndex)
                retainedBytes -= missingID.utf8.count + missingFallback.utf8.count
            } else {
                retainedCount += 1
            }
            retainedBytes += id.utf8.count + retainedValue.utf8.count
            guard retainedCount <= maxItems, retainedBytes <= maxRetainedBytes else {
                throw EPUBError.malformedPackageDocument
            }
            manifest.fallbackByID[id] = fallback
            guard let path else { continue }
            let mediaType = EPUBMediaType.mimeType(forPath: path, declared: item.attribute("media-type"))
            let propertiesAttr = item.attribute("properties") ?? ""
            let properties: Set<String> = propertiesAttr.isEmpty
                ? []
                : Set(propertiesAttr.split(whereSeparator: \.isWhitespace).map(String.init))
            let entry = EPUBManifestItem(id: id, path: path, mediaType: mediaType, properties: properties)
            manifest.items.append(entry)
            manifest.byID[id] = entry
            if manifest.mediaTypeByPath[path] == nil { manifest.mediaTypeByPath[path] = mediaType }
        }
        return manifest
    }

    private static func readSpine(
        _ spine: MarkupElement?, manifest: Manifest, bookPrePaginated: Bool,
        isReadable: (EPUBManifestItem) -> Bool
    ) -> (chapters: [EPUBChapter], chapterIndexByPath: [String: Int]) {
        let itemrefs = spine?.descendants("itemref") ?? []
        let initialCapacity = min(itemrefs.count, manifest.items.count)
        var chapters: [EPUBChapter] = []
        chapters.reserveCapacity(initialCapacity)
        var spineIDs: Set<String> = []
        spineIDs.reserveCapacity(initialCapacity)
        var chapterIndexBySpinePath: [String: Int] = [:]
        chapterIndexBySpinePath.reserveCapacity(initialCapacity)
        var chapterIndexByPath: [String: Int] = [:]
        chapterIndexByPath.reserveCapacity(initialCapacity)
        for itemref in itemrefs {
            guard let idref = itemref.attribute("idref"), !spineIDs.contains(idref),
                  let item = spineDocument(idref, manifest: manifest, isReadable: isReadable) else { continue }
            spineIDs.insert(idref)
            if let primary = manifest.byID[idref], isReadable(primary), chapterIndexBySpinePath[primary.path] == nil {
                chapterIndexBySpinePath[primary.path] = chapters.count
            }
            if chapterIndexByPath[item.path] == nil { chapterIndexByPath[item.path] = chapters.count }
            let itemProperties = (itemref.attribute("properties") ?? "").split(whereSeparator: \.isWhitespace)
            let prePaginated = itemProperties.contains("rendition:layout-pre-paginated")
                || (bookPrePaginated && !itemProperties.contains("rendition:layout-reflowable"))
            chapters.append(EPUBChapter(
                index: chapters.count, manifestID: item.id, path: item.path, mediaType: item.mediaType,
                isLinear: itemref.attribute("linear")?.lowercased() != "no", title: nil, isPrePaginated: prePaginated
            ))
        }
        chapterIndexByPath.merge(chapterIndexBySpinePath) { _, spineItem in spineItem }
        return (chapters, chapterIndexByPath)
    }

    private static func declaredTOC(
        spine: MarkupElement?, manifest: Manifest, chapterIndexByPath: [String: Int],
        index: EPUBArchiveIndex, limits: EPUBLimits
    ) throws -> (entries: [EPUBTOCEntry], source: EPUBTOCSource)? {
        var builder = TOCBuilder(index: index, chapterIndexByPath: chapterIndexByPath, limits: limits)
        if let nav = manifest.items.first(where: {
            $0.properties.contains("nav") && EPUBMediaType.isHTML($0.mediaType)
        }), isPresent(nav, in: index) {
            try builder.readNavigationDocument(at: nav.path)
            if !builder.entries.isEmpty { return (builder.entries, .navigationDocument) }
        }
        builder.reset()
        let ncx = spine?.attribute("toc").flatMap { manifest.byID[$0] }
            ?? manifest.items.first { $0.mediaType == "application/x-dtbncx+xml" }
        if let ncx, isPresent(ncx, in: index) {
            try builder.readNCX(at: ncx.path)
            if !builder.entries.isEmpty { return (builder.entries, .ncx) }
        }
        return nil
    }

    private static func spineTOC(chapterCount: Int, limits: EPUBLimits) -> [EPUBTOCEntry] {
        (0..<min(chapterCount, max(0, limits.maxTOCEntries))).map {
            EPUBTOCEntry(id: $0, title: "챕터 \($0 + 1)", depth: 0, chapterIndex: $0, fragment: nil)
        }
    }

    private static func assignTitles(from toc: [EPUBTOCEntry], to chapters: inout [EPUBChapter]) {
        var assignedTitles = Set<Int>()
        assignedTitles.reserveCapacity(min(chapters.count, toc.count))
        for entry in toc {
            guard let chapter = entry.chapterIndex, chapters.indices.contains(chapter),
                  assignedTitles.insert(chapter).inserted else { continue }
            let current = chapters[chapter]
            chapters[chapter] = EPUBChapter(
                index: current.index, manifestID: current.manifestID, path: current.path,
                mediaType: current.mediaType, isLinear: current.isLinear, title: entry.title,
                isPrePaginated: current.isPrePaginated
            )
        }
    }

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

    private static func spineDocument(
        _ primaryID: String, manifest: Manifest, isReadable: (EPUBManifestItem) -> Bool
    ) -> EPUBManifestItem? {
        var id = primaryID
        var visited: Set<String> = []
        while visited.count <= maxFallbackChain, visited.insert(id).inserted {
            if let item = manifest.byID[id], EPUBMediaType.isChapterDocument(item.mediaType), isReadable(item) {
                return item
            }
            guard let next = manifest.fallbackByID[id] else { return nil }
            id = next
        }
        return nil
    }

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

    private static let optionalRecordChildren: Set<String> = ["keyinfo", "encryptionproperties"]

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

// An entry cap alone does not bound traversal of TOC nodes that yield nothing.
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
