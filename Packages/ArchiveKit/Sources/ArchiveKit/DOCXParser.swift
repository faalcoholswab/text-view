import Foundation

/// Converts a Word document (OOXML `.docx`) into a `ConvertedBook`, reading the ZIP with
/// `ZipArchiveReader` under EPUB-like limits: `word/document.xml` (paragraphs, runs with bold /
/// italic / underline / strike / super- and subscript, hyperlinks, bookmarks, tables, numbered and
/// bulleted lists, images), `word/_rels/document.xml.rels`, `word/styles.xml` (heading levels and
/// list styles), `word/numbering.xml` and `docProps/core.xml` (title, author, language). Headings
/// make the TOC; the document is split into chapters at its main heading level.
public enum DOCXParser {
    public static let archiveLimits = ArchiveOpenLimits.epubBook

    /// Whether a ZIP holds a Word main document.
    public static func isDOCX(fileURL: URL) throws -> Bool {
        let index = try EPUBArchiveIndex(archive: ZipArchiveReader(fileURL: fileURL, limits: archiveLimits))
        return try mainDocumentPath(index, limits: .standard) != nil
    }

    public static func convert(fileURL: URL, limits: ConvertedBookLimits = .standard) throws -> ConvertedBook {
        try convert(archive: openArchive(fileURL, limits: limits), limits: limits)
    }

    public static func chapterSource(
        fileURL: URL, limits: ConvertedBookLimits = .standard, checkpoint: () async throws -> Void
    ) async throws -> ConvertedChapterSource {
        try await checkpoint()
        return try await chapterSource(archive: openArchive(fileURL, limits: limits), limits: limits, checkpoint: checkpoint)
    }

    public static func chapterSource(
        archive: any ArchiveReading, limits: ConvertedBookLimits = .standard, checkpoint: () async throws -> Void
    ) async throws -> ConvertedChapterSource {
        try await checkpoint()
        var converter = try makeConverter(archive: archive, limits: limits, textOnly: true)
        return try await converter.chapterSource(checkpoint: checkpoint)
    }

    private static func openArchive(_ fileURL: URL, limits: ConvertedBookLimits) throws -> ZipArchiveReader {
        let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        guard UInt64(size) <= limits.maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        do {
            return try ZipArchiveReader(fileURL: fileURL, limits: archiveLimits)
        } catch ArchiveOpenError.notZipArchive {
            throw ConvertedBookError.notRecognized
        } catch ArchiveOpenError.encryptedArchive {
            throw ConvertedBookError.drmProtected
        } catch let error as ArchiveOpenError {
            throw Self.error(for: error)
        }
    }

    public static func convert(archive: any ArchiveReading, limits: ConvertedBookLimits = .standard) throws -> ConvertedBook {
        var converter = try makeConverter(archive: archive, limits: limits, textOnly: false)
        return try converter.convert()
    }

    private static func makeConverter(
        archive: any ArchiveReading, limits: ConvertedBookLimits, textOnly: Bool
    ) throws -> DOCXConverter {
        let index: EPUBArchiveIndex
        do { index = try EPUBArchiveIndex(archive: archive) }
        catch { throw ConvertedBookError.damaged("ZIP 목록") }
        // Password-protected Word files are an OLE compound file, not a ZIP; a ZIP without the
        // main document is not Word.
        guard let documentPath = try mainDocumentPath(index, limits: limits) else { throw ConvertedBookError.notRecognized }
        return DOCXConverter(index: index, documentPath: documentPath, limits: limits, textOnly: textOnly)
    }

    static func error(for error: ArchiveOpenError) -> ConvertedBookError {
        switch error {
        case .entryCountLimitExceeded, .totalUncompressedLimitExceeded, .entryTooLarge, .compressionRatioExceeded,
             .pathByteLimitExceeded, .pathComponentLimitExceeded, .indexNameByteLimitExceeded:
            return .limitExceeded("ZIP 구성")
        case .encryptedArchive:
            return .drmProtected
        default:
            return .damaged("ZIP")
        }
    }

    /// `_rels/.rels` officeDocument target, else `word/document.xml`.
    private static func mainDocumentPath(_ index: EPUBArchiveIndex, limits: ConvertedBookLimits) throws -> String? {
        guard let path = index.existingPath("_rels/.rels") else {
            return index.existingPath("word/document.xml")
        }
        let data = try index.read(path, maxBytes: 1_024 * 1_024)
        let rels = try limits.parseMarkup(data)
        for element in rels.descendants("relationship") {
            guard let relation = DOCXRelationship(element), relation.kind == .officeDocument else { continue }
            if let document = relation.resolve(in: index, from: "", under: "word/"),
               document.lowercased().hasSuffix(".xml") { return document }
        }
        return nil
    }
}

private struct DOCXRelationship {
    enum Kind: String { case officeDocument, image, hyperlink }

    let kind: Kind
    let target: String
    let mode: String

    init?(_ element: MarkupElement) {
        guard let type = element.attribute("type"), let target = element.attribute("target") else { return nil }
        let namespaces = [
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/",
            "http://purl.oclc.org/ooxml/officeDocument/relationships/",
        ]
        guard let ns = namespaces.first(where: { type.hasPrefix($0) }),
              let kind = Kind(rawValue: String(type.dropFirst(ns.count))) else { return nil }
        self.kind = kind
        self.target = target
        self.mode = element.attribute("targetmode")?.lowercased() ?? "internal"
    }

    func resolve(in index: EPUBArchiveIndex, from document: String, under directory: String) -> String? {
        guard mode == "internal", target.utf8.count <= 3_072,
              let decoded = target.removingPercentEncoding,
              !decoded.utf8.contains(where: { $0 < 32 || $0 == 127 || [37, 58, 63, 35, 92].contains($0) }) else { return nil }
        let path = decoded.hasPrefix("/") ? String(decoded.dropFirst()) : decoded
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let base = decoded.hasPrefix("/") ? "" : document
        guard let normalized = EPUBPath.normalize(path, relativeToFile: base),
              normalized.lowercased().hasPrefix(directory),
              let canonical = index.existingPath(normalized), canonical.lowercased().hasPrefix(directory) else { return nil }
        return canonical
    }
}

private struct DOCXConverter {
    let index: EPUBArchiveIndex
    let documentPath: String
    let limits: ConvertedBookLimits
    let textOnly: Bool
    private var resources: ConvertedResourceSet
    private var relationships: [String: DOCXRelationship] = [:]
    private var styles: [String: Style] = [:]
    private var numberingOrdered: [String: [Int: Bool]] = [:]
    private var chapterByAnchor: [String: Int] = [:]

    private struct Style {
        var name: String
        var basedOn: String?
        var outlineLevel: Int?
        var numbering: (id: String, level: Int)?
    }

    /// One top-level block of the body.
    private enum Block {
        case paragraph(MarkupElement, Paragraph)
        case table(MarkupElement)
    }

    private struct Paragraph {
        var headingLevel: Int?
        var list: (ordered: Bool, level: Int)?
        var anchor: String?
    }

    init(index: EPUBArchiveIndex, documentPath: String, limits: ConvertedBookLimits, textOnly: Bool) {
        self.index = index
        self.documentPath = documentPath
        self.limits = limits
        self.textOnly = textOnly
        resources = ConvertedResourceSet(limits: limits)
    }

    private func readXML(_ path: String) throws -> MarkupElement? {
        guard let existing = index.existingPath(path) else { return nil }
        let data: Data
        do {
            data = try index.read(existing, maxBytes: UInt64(limits.maxTextBytes))
        } catch EPUBError.resourceTooLarge {
            throw ConvertedBookError.limitExceeded("문서 크기")
        } catch {
            throw ConvertedBookError.damaged(existing)
        }
        do {
            return try limits.parseMarkup(data)
        } catch is MarkupElement.BudgetExceeded {
            throw ConvertedBookError.limitExceeded("문서 구성 요소 수")
        } catch is MarkupElement.NotWellFormed {
            throw ConvertedBookError.damaged(existing)
        }
    }

    private func relatedPath(_ name: String) -> String {
        let directory = documentPath.split(separator: "/").dropLast().joined(separator: "/")
        let file = documentPath.split(separator: "/").last.map(String.init) ?? "document.xml"
        return (directory.isEmpty ? "" : directory + "/") + name.replacingOccurrences(of: "{file}", with: file)
    }

    mutating func convert() throws -> ConvertedBook {
        let (blocks, levels, ranges) = try prepareChapters()
        try readRelationships()
        let metadata = try readCoreProperties()

        // Anchors (heading ids and bookmarks) by chapter, for links and the TOC.
        var toc: [ConvertedBook.TOCEntry] = []
        let minLevel = levels.compactMap { $0 }.min() ?? 1
        for (chapter, range) in ranges.enumerated() {
            for blockIndex in range {
                guard case let .paragraph(element, info) = blocks[blockIndex] else {
                    if case let .table(table) = blocks[blockIndex] { indexBookmarks(table, chapter: chapter, depth: 0) }
                    continue
                }
                indexBookmarks(element, chapter: chapter, depth: 0)
                guard let level = info.headingLevel, let anchor = info.anchor else { continue }
                chapterByAnchor[anchor] = chapter
                let title = XHTMLText.shortTitle(element.textContent(limit: 1_024), limit: 120)
                if !title.isEmpty, toc.count < limits.maxTOCEntries {
                    toc.append(ConvertedBook.TOCEntry(
                        title: title, depth: min(level - minLevel, limits.maxTOCDepth - 1), chapterIndex: chapter,
                        fragment: blockIndex == range.lowerBound ? nil : anchor
                    ))
                }
            }
        }
        var chapters: [ConvertedBook.Chapter] = []
        for (chapter, range) in ranges.enumerated() {
            let fallback = chapter == 0 && !metadata.title.isEmpty ? metadata.title : "\(chapter + 1)장"
            chapters.append(try renderChapter(blocks[range], fallback: fallback))
        }
        let firstHeading = toc.first?.title ?? ""
        return ConvertedBook(
            title: metadata.title.isEmpty ? firstHeading : metadata.title, authors: metadata.authors,
            language: metadata.language, chapters: chapters, toc: toc, resources: resources.resources
        )
    }

    mutating func chapterSource(checkpoint: () async throws -> Void) async throws -> ConvertedChapterSource {
        try await checkpoint()
        let body = try documentBody()
        try await checkpoint()
        try readStyles()
        try await checkpoint()
        try readNumbering()
        try await checkpoint()
        let (blocks, _, ranges) = try chapterPlan(body)
        var converter = self
        return ConvertedChapterSource(count: ranges.count) { chapter in
            try converter.renderChapter(blocks[ranges[chapter]], fallback: "\(chapter + 1)장")
        }
    }

    private mutating func prepareChapters() throws -> ([Block], [Int?], [Range<Int>]) {
        let body = try documentBody()
        try readStyles()
        try readNumbering()
        return try chapterPlan(body)
    }

    private func documentBody() throws -> MarkupElement {
        guard let document = try readXML(documentPath),
              let body = document.firstDescendant("document")?.firstChild("body") ?? document.firstDescendant("body") else {
            throw ConvertedBookError.damaged("word/document.xml")
        }
        return body
    }

    private mutating func chapterPlan(_ body: MarkupElement) throws -> ([Block], [Int?], [Range<Int>]) {
        var blocks: [Block] = []
        collectBlocks(body, depth: 0, into: &blocks)
        guard !blocks.isEmpty else { throw ConvertedBookError.empty }
        let levels = blocks.map { block -> Int? in
            if case let .paragraph(_, info) = block { return info.headingLevel }
            return nil
        }
        let points = ConvertedChapterSplitter.splitPoints(levels: levels, maxChapters: limits.maxChapters)
        let ranges = points.enumerated().map { offset, start in start..<(offset + 1 < points.count ? points[offset + 1] : blocks.count) }
        return (blocks, levels, ranges)
    }

    private mutating func renderChapter(_ blocks: ArraySlice<Block>, fallback: String) throws -> ConvertedBook.Chapter {
        var html = ""
        var lists = ListState()
        var title: String?
        for block in blocks {
            try Task.checkCancellation()
            switch block {
            case let .paragraph(element, info):
                if let list = info.list {
                    lists.item(ordered: list.ordered, level: list.level, into: &html)
                    renderInline(element, depth: 0, into: &html)
                } else {
                    lists.closeAll(into: &html)
                    renderParagraph(element, info: info, into: &html)
                    if title == nil, info.headingLevel != nil {
                        title = XHTMLText.shortTitle(element.textContent(limit: 1_024), limit: 80)
                    }
                }
            case let .table(table):
                lists.closeAll(into: &html)
                renderTable(table, depth: 0, into: &html)
            }
        }
        lists.closeAll(into: &html)
        return ConvertedBook.Chapter(title: title.flatMap { $0.isEmpty ? nil : $0 } ?? fallback, body: html)
    }

    // MARK: Parts

    private mutating func readRelationships() throws {
        guard let rels = try readXML(relatedPath("_rels/{file}.rels")) else { return }
        for relation in rels.descendants("relationship") {
            guard let id = relation.attribute("id"), let parsed = DOCXRelationship(relation) else { continue }
            if relationships[id] == nil { relationships[id] = parsed }
        }
    }

    private mutating func readStyles() throws {
        guard let document = try readXML(relatedPath("styles.xml")) else { return }
        for style in document.descendants("style") {
            guard let id = style.attribute("styleid") else { continue }
            let properties = style.firstChild("ppr")
            let numbering = properties?.firstChild("numpr").flatMap { numPr -> (String, Int)? in
                guard let numID = numPr.firstChild("numid")?.attribute("val") else { return nil }
                return (numID, Int(numPr.firstChild("ilvl")?.attribute("val") ?? "0") ?? 0)
            }
            styles[id] = Style(
                name: (style.firstChild("name")?.attribute("val") ?? "").lowercased(),
                basedOn: style.firstChild("basedon")?.attribute("val"),
                outlineLevel: properties?.firstChild("outlinelvl")?.attribute("val").flatMap { Int($0) },
                numbering: numbering.map { (id: $0.0, level: $0.1) }
            )
        }
    }

    private mutating func readNumbering() throws {
        guard let document = try readXML(relatedPath("numbering.xml")) else { return }
        var abstract: [String: [Int: Bool]] = [:]
        for definition in document.descendants("abstractnum") {
            guard let id = definition.attribute("abstractnumid") else { continue }
            var levels: [Int: Bool] = [:]
            for level in definition.childElements where level.localName == "lvl" {
                let format = level.firstChild("numfmt")?.attribute("val") ?? "bullet"
                levels[Int(level.attribute("ilvl") ?? "0") ?? 0] = format != "bullet" && format != "none"
            }
            abstract[id] = levels
        }
        for num in document.descendants("num") {
            guard let id = num.attribute("numid"), let abstractID = num.firstChild("abstractnumid")?.attribute("val") else { continue }
            numberingOrdered[id] = abstract[abstractID] ?? [:]
        }
    }

    private func readCoreProperties() throws -> (title: String, authors: [String], language: String?) {
        guard let core = try readXML("docProps/core.xml") else { return ("", [], nil) }
        let title = core.firstDescendant("title").map { XHTMLText.collapsed($0.textContent) } ?? ""
        let authors = core.descendants("creator").map { XHTMLText.collapsed($0.textContent) }.filter { !$0.isEmpty }
        let language = core.firstDescendant("language").map { XHTMLText.collapsed($0.textContent) }.flatMap { $0.isEmpty ? nil : $0 }
        return (title, authors, language)
    }

    // MARK: Blocks

    private mutating func collectBlocks(_ container: MarkupElement, depth: Int, into blocks: inout [Block]) {
        guard depth < limits.maxDepth else { return }
        for element in container.childElements {
            switch element.localName {
            case "p":
                let info = paragraphInfo(element, ordinal: blocks.count)
                guard info.headingLevel != nil || info.list != nil || hasContent(element, depth: 0) else { continue }
                blocks.append(.paragraph(element, info))
            case "tbl":
                blocks.append(.table(element))
            case "sdt":
                if let content = element.firstChild("sdtcontent") { collectBlocks(content, depth: depth + 1, into: &blocks) }
            case "customxml", "ins", "smarttag":
                collectBlocks(element, depth: depth + 1, into: &blocks)
            default:
                continue
            }
        }
    }

    private func paragraphInfo(_ paragraph: MarkupElement, ordinal: Int) -> Paragraph {
        let properties = paragraph.firstChild("ppr")
        let styleID = properties?.firstChild("pstyle")?.attribute("val")
        var level: Int?
        if let outline = properties?.firstChild("outlinelvl")?.attribute("val").flatMap({ Int($0) }), outline < 9 {
            level = outline + 1
        } else if let styleID {
            level = headingLevel(style: styleID, depth: 0)
        }
        var list: (Bool, Int)?
        if level == nil {
            var numbering: (id: String, level: Int)?
            if let numPr = properties?.firstChild("numpr"), let numID = numPr.firstChild("numid")?.attribute("val") {
                numbering = (numID, Int(numPr.firstChild("ilvl")?.attribute("val") ?? "0") ?? 0)
            } else if let styleID {
                numbering = styleNumbering(styleID, depth: 0)
            }
            // numId 0 removes numbering.
            if let numbering, numbering.id != "0" {
                let itemLevel = min(max(numbering.level, 0), 8)
                list = (numberingOrdered[numbering.id]?[itemLevel] ?? false, itemLevel)
            }
        }
        return Paragraph(
            headingLevel: level.map { min(max($0, 1), 6) }, list: list.map { (ordered: $0.0, level: $0.1) },
            anchor: level == nil ? nil : "tv-h\(ordinal + 1)"
        )
    }

    private func headingLevel(style id: String, depth: Int) -> Int? {
        guard depth < 16, let style = styles[id] else { return nil }
        if style.name == "title" { return 1 }
        if style.name.hasPrefix("heading "), let level = Int(style.name.dropFirst("heading ".count)) { return level }
        if let outline = style.outlineLevel, outline < 9 { return outline + 1 }
        return style.basedOn.flatMap { headingLevel(style: $0, depth: depth + 1) }
    }

    private func styleNumbering(_ id: String, depth: Int) -> (id: String, level: Int)? {
        guard depth < 16, let style = styles[id] else { return nil }
        return style.numbering ?? style.basedOn.flatMap { styleNumbering($0, depth: depth + 1) }
    }

    private func hasContent(_ element: MarkupElement, depth: Int) -> Bool {
        guard depth < limits.maxDepth else { return false }
        for case let .element(child) in element.children {
            switch child.localName {
            case "t": if child.textContent.contains(where: { !$0.isWhitespace }) { return true }
            case "drawing", "pict", "object": return true
            case "del", "ppr", "rpr", "instrtext": continue
            default: if hasContent(child, depth: depth + 1) { return true }
            }
        }
        return false
    }

    private mutating func indexBookmarks(_ element: MarkupElement, chapter: Int, depth: Int) {
        guard depth < limits.maxDepth else { return }
        for child in element.childElements {
            if child.localName == "bookmarkstart", let name = ConvertedHTMLSerializer.identifier(child.attribute("name")),
               chapterByAnchor[name] == nil {
                chapterByAnchor[name] = chapter
            }
            indexBookmarks(child, chapter: chapter, depth: depth + 1)
        }
    }

    // MARK: Rendering

    private struct ListState {
        /// Open lists, outermost first: ordered flag of each.
        private var open: [Bool] = []

        mutating func item(ordered: Bool, level: Int, into html: inout String) {
            while open.count > level + 1 { closeTop(into: &html) }
            if open.count == level + 1 {
                if open[level] != ordered {
                    closeTop(into: &html)
                } else {
                    html += "</li><li>"
                    return
                }
            }
            // A deeper list opens inside the current item (skipped levels get an empty item).
            while open.count < level + 1 {
                open.append(ordered)
                html += ordered ? "<ol><li>" : "<ul><li>"
            }
        }

        mutating func closeAll(into html: inout String) {
            while !open.isEmpty { closeTop(into: &html) }
        }

        private mutating func closeTop(into html: inout String) {
            let ordered = open.removeLast()
            html += ordered ? "</li></ol>" : "</li></ul>"
        }
    }

    private mutating func renderParagraph(_ paragraph: MarkupElement, info: Paragraph, into html: inout String) {
        let alignment = paragraph.firstChild("ppr")?.firstChild("jc")?.attribute("val")
        let cls: String
        switch alignment {
        case "center": cls = " class=\"tv-center\""
        case "right", "end": cls = " class=\"tv-right\""
        default: cls = ""
        }
        if let level = info.headingLevel {
            html += "<h\(level) id=\"\(info.anchor ?? "")\"\(cls)>"
            renderInline(paragraph, depth: 0, into: &html)
            html += "</h\(level)>"
        } else {
            html += "<p\(cls)>"
            renderInline(paragraph, depth: 0, into: &html)
            html += "</p>"
        }
    }

    private mutating func renderTable(_ table: MarkupElement, depth: Int, into html: inout String) {
        guard depth < 16 else { return }
        html += "<table>"
        for row in table.childElements where row.localName == "tr" {
            html += "<tr>"
            for cell in row.childElements where cell.localName == "tc" || cell.localName == "sdt" {
                let cellElement = cell.localName == "sdt" ? (cell.firstChild("sdtcontent")?.firstChild("tc") ?? cell) : cell
                let properties = cellElement.firstChild("tcpr")
                let span = properties?.firstChild("gridspan")?.attribute("val").flatMap { Int($0) } ?? 1
                html += span > 1 && span <= 1_000 ? "<td colspan=\"\(span)\">" : "<td>"
                for child in cellElement.childElements {
                    switch child.localName {
                    case "p": renderParagraph(child, info: Paragraph(headingLevel: nil, list: nil, anchor: nil), into: &html)
                    case "tbl": renderTable(child, depth: depth + 1, into: &html)
                    default: continue
                    }
                }
                html += "</td>"
            }
            html += "</tr>"
        }
        html += "</table>"
    }

    private struct RunFormat: Equatable {
        var bold = false, italic = false, underline = false, strike = false
        var vertical: String?
    }

    /// Field codes (between `begin` and `separate`) are hidden; their results show.
    private struct FieldState { var hidesCode = 0 }

    private mutating func renderInline(_ container: MarkupElement, depth: Int, into html: inout String) {
        var field = FieldState()
        renderInline(container, depth: depth, field: &field, into: &html)
    }

    private mutating func renderInline(_ container: MarkupElement, depth: Int, field: inout FieldState, into html: inout String) {
        guard depth < limits.maxDepth else { return }
        for child in container.childElements {
            switch child.localName {
            case "r":
                renderRun(child, field: &field, into: &html)
            case "hyperlink":
                if let href = hyperlinkHref(child) {
                    html += "<a href=\"\(XHTMLText.escape(href))\">"
                    renderInline(child, depth: depth + 1, field: &field, into: &html)
                    html += "</a>"
                } else {
                    renderInline(child, depth: depth + 1, field: &field, into: &html)
                }
            case "bookmarkstart":
                if let name = ConvertedHTMLSerializer.identifier(child.attribute("name")), name != "_GoBack" {
                    html += "<a id=\"\(XHTMLText.escape(name))\"></a>"
                }
            case "ins", "smarttag", "customxml", "fldsimple", "dir", "bdo":
                renderInline(child, depth: depth + 1, field: &field, into: &html)
            case "sdt":
                if let content = child.firstChild("sdtcontent") { renderInline(content, depth: depth + 1, field: &field, into: &html) }
            default:
                continue
            }
        }
    }

    private mutating func renderRun(_ run: MarkupElement, field: inout FieldState, into html: inout String) {
        let format = Self.format(run.firstChild("rpr"))
        var text = ""
        func flushText() {
            guard !text.isEmpty else { return }
            html += Self.wrap(XHTMLText.escape(text), format: format)
            text = ""
        }
        for child in run.childElements {
            switch child.localName {
            case "fldchar":
                switch child.attribute("fldchartype") {
                case "begin": field.hidesCode += 1
                case "separate", "end": field.hidesCode = max(0, field.hidesCode - 1)
                default: break
                }
            case "t":
                if field.hidesCode == 0 { text += Self.rawText(child) }
            case "tab", "ptab": if field.hidesCode == 0 { text += " " }
            case "nobreakhyphen": text += "\u{2011}"
            case "softhyphen": text += "\u{00AD}"
            case "sym":
                if let code = child.attribute("char").flatMap({ UInt32($0, radix: 16) }), let scalar = Unicode.Scalar(code),
                   code >= 0x20, !(0xF000...0xF0FF).contains(code) {
                    text.unicodeScalars.append(scalar)
                }
            case "br", "cr":
                flushText()
                if child.attribute("type") != "page", child.attribute("type") != "column" { html += "<br/>" }
            case "drawing", "pict", "object":
                flushText()
                for tag in imageTags(child) { html += tag }
            default:
                continue
            }
        }
        flushText()
    }

    /// `<w:t>` keeps its spaces (`xml:space="preserve"`); the tree's text nodes hold them as written.
    private static func rawText(_ element: MarkupElement) -> String {
        element.children.reduce(into: "") { result, node in
            if case let .text(text) = node { result += text }
        }
    }

    private static func format(_ properties: MarkupElement?) -> RunFormat {
        guard let properties else { return RunFormat() }
        func on(_ name: String) -> Bool {
            guard let element = properties.firstChild(name) else { return false }
            let value = element.attribute("val")?.lowercased()
            return value == nil || !(value == "0" || value == "false" || value == "off" || value == "none")
        }
        var format = RunFormat()
        format.bold = on("b")
        format.italic = on("i")
        format.underline = on("u")
        format.strike = on("strike") || on("dstrike")
        switch properties.firstChild("vertalign")?.attribute("val") {
        case "superscript": format.vertical = "sup"
        case "subscript": format.vertical = "sub"
        default: break
        }
        return format
    }

    private static func wrap(_ escaped: String, format: RunFormat) -> String {
        var result = escaped
        if format.bold { result = "<strong>\(result)</strong>" }
        if format.italic { result = "<em>\(result)</em>" }
        if format.underline { result = "<span class=\"tv-underline\">\(result)</span>" }
        if format.strike { result = "<s>\(result)</s>" }
        if let vertical = format.vertical { result = "<\(vertical)>\(result)</\(vertical)>" }
        return result
    }

    private func hyperlinkHref(_ link: MarkupElement) -> String? {
        if let anchor = link.attribute("anchor"), let chapter = chapterByAnchor[anchor] {
            return ConvertedBook.chapterHref(chapter, fragment: anchor)
        }
        guard let id = qualifiedAttribute(link, "r:id"), let relation = relationships[id],
              relation.kind == .hyperlink, relation.mode == "external" else { return nil }
        let lower = relation.target.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") ? relation.target : nil
    }

    /// An attribute by qualified name (the relationship namespace is conventionally `r:`).
    private func qualifiedAttribute(_ element: MarkupElement, _ name: String) -> String? {
        element.attributes.first { $0.name == name }?.value
            ?? element.attributes.first { $0.localName == name.split(separator: ":").last.map(String.init) && $0.name != "w:id" }?.value
    }

    /// `<img>` tags for the images a drawing or VML picture embeds.
    private mutating func imageTags(_ element: MarkupElement) -> [String] {
        guard !textOnly else { return [] }
        let alt = element.firstDescendant("docpr")?.attribute("descr") ?? ""
        var ids: [String] = []
        for blip in element.descendants("blip") { if let id = blip.attribute("embed") { ids.append(id) } }
        for data in element.descendants("imagedata") { if let id = qualifiedAttribute(data, "r:id") { ids.append(id) } }
        var tags: [String] = []
        let index = self.index
        let document = self.documentPath
        for id in ids {
            guard let relation = relationships[id], relation.kind == .image,
                  let path = relation.resolve(in: index, from: document, under: "word/media/") else { continue }
            let size = index.declaredSize(path).map { Int(clamping: $0) } ?? limits.maxResourceBytes
            let resourcePath = resources.image(key: path, inputBytes: size) {
                try? index.read(path, maxBytes: UInt64(size))
            }
            if let resourcePath {
                tags.append("<img src=\"\(XHTMLText.escape(ConvertedBook.resourceHref(resourcePath)))\" alt=\"\(XHTMLText.escape(alt))\"/>")
            }
        }
        return tags
    }
}
