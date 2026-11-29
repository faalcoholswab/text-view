import Foundation

/// Converts a FictionBook 2 document into a `ConvertedBook`: `<description>` metadata (title,
/// authors, language, cover), one chapter per top-level `<section>` of the main `<body>` (nested
/// sections become headings and TOC entries), further bodies (notes, comments) as chapters of
/// their own, and `<binary>` base64 images as package images. XML is read with the bounded
/// tokenizer, which never expands entities; UTF-8, UTF-16, windows-1251/1252 and Latin-1 are read.
public enum FB2Parser {
    public static func convert(fileURL: URL, limits: ConvertedBookLimits = .standard) throws -> ConvertedBook {
        try convert(data: limits.readInput(fileURL), limits: limits)
    }

    public static func convert(data: Data, limits: ConvertedBookLimits = .standard) throws -> ConvertedBook {
        var converter = try makeConverter(data, limits: limits, textOnly: false)
        return try converter.convert()
    }

    public static func chapterSource(
        fileURL: URL, limits: ConvertedBookLimits = .standard, checkpoint: () async throws -> Void
    ) async throws -> ConvertedChapterSource {
        let input = try await limits.readInput(fileURL, checkpoint: checkpoint)
        try await checkpoint()
        var converter = try makeConverter(input, limits: limits, textOnly: true)
        try await checkpoint()
        let plans = try converter.chapterPlans()
        return ConvertedChapterSource(count: plans.count) { try converter.chapter(plans[$0], at: $0, sectionIDs: [:]) }
    }

    private static func makeConverter(_ data: Data, limits: ConvertedBookLimits, textOnly: Bool) throws -> FB2Converter {
        guard UInt64(data.count) <= limits.maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        let document: MarkupElement
        do {
            document = try limits.parseMarkup(ConvertedTextDecoding.xmlUTF8(data), discardingTextIn: textOnly ? ["binary"] : [])
        } catch is MarkupElement.BudgetExceeded {
            throw ConvertedBookError.limitExceeded("문서 구성 요소 수")
        } catch is MarkupElement.NotWellFormed {
            throw ConvertedBookError.damaged("FB2 XML")
        }
        guard let book = document.firstChild("fictionbook") else { throw ConvertedBookError.notRecognized }
        return FB2Converter(book: book, limits: limits, textOnly: textOnly)
    }
}

private struct FB2Converter {
    let book: MarkupElement
    let limits: ConvertedBookLimits
    let textOnly: Bool
    private var resources: ConvertedResourceSet
    private var binaries: [String: MarkupElement] = [:]
    private var chapterByID: [String: Int] = [:]
    private var toc: [ConvertedBook.TOCEntry] = []
    private var generatedIDs = 0
    /// The chapter `render` is producing; section ids are keyed per chapter.
    private var currentChapter = 0

    init(book: MarkupElement, limits: ConvertedBookLimits, textOnly: Bool) {
        self.book = book
        self.limits = limits
        self.textOnly = textOnly
        resources = ConvertedResourceSet(limits: limits)
        for binary in book.childElements where binary.localName == "binary" {
            if let id = binary.attribute("id"), binaries[id] == nil { binaries[id] = binary }
        }
    }

    /// A chapter before rendering: its root nodes, title, and heading level of its own title.
    struct Plan {
        var title: String
        var nodes: [MarkupElement]
        /// The section rendered as the chapter itself (its title becomes `<h1>`), if any.
        var isSection: Bool
    }

    mutating func convert() throws -> ConvertedBook {
        let info = book.firstChild("description")?.firstChild("title-info")
        let title = info?.firstChild("book-title").map { XHTMLText.collapsed($0.textContent) } ?? ""
        let authors = (info?.childElements ?? []).filter { $0.localName == "author" }.map(Self.authorName).filter { !$0.isEmpty }
        let language = info?.firstChild("lang").map { XHTMLText.collapsed($0.textContent) }.flatMap { $0.isEmpty ? nil : $0 }
        let coverHref = info?.firstChild("coverpage")?.firstChild("image").flatMap(Self.href)
        let coverPath = coverHref.flatMap { image(for: $0) }

        let plans = try chapterPlans()

        // First pass: ids (for note links) and the table of contents.
        var sectionIDs: [ObjectKey: String] = [:]
        for (index, plan) in plans.enumerated() {
            if !plan.isSection {
                toc.append(ConvertedBook.TOCEntry(title: plan.title.isEmpty ? "\(index + 1)장" : plan.title, depth: 0, chapterIndex: index))
            }
            for (offset, node) in plan.nodes.enumerated() {
                // Notes and comments are one TOC entry; their many small sections are not listed.
                self.index(node, chapter: index, depth: 0, path: [offset], addsTOC: plan.isSection, sectionIDs: &sectionIDs)
            }
        }
        var chapters: [ConvertedBook.Chapter] = []
        for (index, plan) in plans.enumerated() {
            chapters.append(try chapter(plan, at: index, sectionIDs: sectionIDs))
        }
        guard chapters.contains(where: { !$0.body.isEmpty }) else { throw ConvertedBookError.empty }
        return ConvertedBook(
            title: title, authors: authors, language: language, chapters: chapters, toc: toc,
            resources: resources.resources, coverPath: coverPath
        )
    }

    func chapterPlans() throws -> [Plan] {
        let title = book.firstChild("description")?.firstChild("title-info")?.firstChild("book-title")
            .map { XHTMLText.collapsed($0.textContent) } ?? ""
        var plans: [Plan] = []
        let bodies = book.childElements.filter { $0.localName == "body" }
        guard !bodies.isEmpty else { throw ConvertedBookError.damaged("FB2 본문") }
        for (bodyIndex, body) in bodies.enumerated() {
            try Task.checkCancellation()
            let sections = body.childElements.filter { $0.localName == "section" }
            let lead = body.childElements.prefix { $0.localName != "section" }
            let bodyTitle = body.firstChild("title").map(Self.titleText) ?? ""
            if sections.isEmpty || bodyIndex > 0 {
                let name = body.attribute("name")?.lowercased()
                let fallback = name == "notes" ? "주석" : (name == "comments" ? "해설" : title)
                plans.append(Plan(title: bodyTitle.isEmpty ? fallback : bodyTitle, nodes: body.childElements, isSection: false))
                continue
            }
            if !lead.isEmpty, lead.contains(where: { $0.localName != "title" || !bodyTitle.isEmpty }) {
                plans.append(Plan(title: bodyTitle.isEmpty ? title : bodyTitle, nodes: Array(lead), isSection: false))
            }
            for section in sections {
                plans.append(Plan(title: section.firstChild("title").map(Self.titleText) ?? "", nodes: [section], isSection: true))
            }
        }
        guard plans.count <= limits.maxChapters else { throw ConvertedBookError.limitExceeded("장 수") }
        return plans
    }

    mutating func chapter(_ plan: Plan, at index: Int, sectionIDs: [ObjectKey: String]) throws -> ConvertedBook.Chapter {
        currentChapter = index
        var body = ""
        for (offset, node) in plan.nodes.enumerated() {
            try Task.checkCancellation()
            render(node, depth: 0, headingLevel: plan.isSection ? 1 : 2, path: [offset], sectionIDs: sectionIDs, into: &body)
        }
        let title = plan.title.isEmpty ? "\(index + 1)장" : plan.title
        return ConvertedBook.Chapter(title: title, body: body)
    }

    /// Sections are value types; their position (path of child indices) identifies them.
    struct ObjectKey: Hashable {
        let chapter: Int
        let path: [Int]
    }

    /// `path`: the plan node's offset, then the offset of each nested section among its parent's
    /// sections; `render` walks the same way.
    private mutating func index(
        _ element: MarkupElement, chapter: Int, depth: Int, path: [Int], addsTOC: Bool,
        sectionIDs: inout [ObjectKey: String]
    ) {
        guard path.count < limits.maxDepth else { return }
        if let id = ConvertedHTMLSerializer.identifier(element.attribute("id")), chapterByID[id] == nil {
            chapterByID[id] = chapter
        }
        if element.localName == "section" {
            let key = ObjectKey(chapter: chapter, path: path)
            let id = ConvertedHTMLSerializer.identifier(element.attribute("id")) ?? nextID()
            sectionIDs[key] = id
            chapterByID[id] = chapterByID[id] ?? chapter
            let title = element.firstChild("title").map(Self.titleText) ?? ""
            if addsTOC, !title.isEmpty, toc.count < limits.maxTOCEntries, depth < limits.maxTOCDepth {
                toc.append(ConvertedBook.TOCEntry(title: title, depth: depth, chapterIndex: chapter, fragment: depth == 0 ? nil : id))
            }
            var sectionOffset = 0
            for child in element.childElements where child.localName == "section" {
                index(child, chapter: chapter, depth: depth + 1, path: path + [sectionOffset], addsTOC: addsTOC,
                      sectionIDs: &sectionIDs)
                sectionOffset += 1
            }
            for child in element.childElements where child.localName != "section" {
                indexIDs(child, chapter: chapter, depth: path.count + 1)
            }
        } else {
            indexIDs(element, chapter: chapter, depth: path.count)
        }
    }

    private mutating func indexIDs(_ element: MarkupElement, chapter: Int, depth: Int) {
        guard depth < limits.maxDepth else { return }
        if let id = ConvertedHTMLSerializer.identifier(element.attribute("id")), chapterByID[id] == nil {
            chapterByID[id] = chapter
        }
        for child in element.childElements { indexIDs(child, chapter: chapter, depth: depth + 1) }
    }

    private mutating func nextID() -> String {
        generatedIDs += 1
        return "tv-section-\(generatedIDs)"
    }

    // MARK: Rendering

    private mutating func render(
        _ element: MarkupElement, depth: Int, headingLevel: Int, path: [Int], sectionIDs: [ObjectKey: String],
        into output: inout String
    ) {
        guard depth < limits.maxDepth else {
            output += "<p>" + XHTMLText.escape(element.textContent) + "</p>"
            return
        }
        let idAttribute = ConvertedHTMLSerializer.identifier(element.attribute("id")).map { " id=\"\(XHTMLText.escape($0))\"" } ?? ""
        switch element.localName {
        case "section":
            let id = sectionIDs[ObjectKey(chapter: currentChapter, path: path)]
            output += "<section" + (id.map { " id=\"\(XHTMLText.escape($0))\"" } ?? "") + ">"
            var sectionOffset = 0
            for child in element.childElements {
                if child.localName == "section" {
                    render(child, depth: depth + 1, headingLevel: headingLevel + 1, path: path + [sectionOffset],
                           sectionIDs: sectionIDs, into: &output)
                    sectionOffset += 1
                } else {
                    render(child, depth: depth + 1, headingLevel: headingLevel, path: path, sectionIDs: sectionIDs, into: &output)
                }
            }
            output += "</section>"
        case "title":
            let level = min(max(headingLevel, 1), 6)
            let lines = element.childElements.filter { $0.localName == "p" }
            output += "<h\(level)\(idAttribute)>"
            if lines.isEmpty {
                renderInline(element.children, depth: depth + 1, into: &output)
            } else {
                for (offset, line) in lines.enumerated() {
                    if offset > 0 { output += "<br/>" }
                    Self.anchor(for: line, into: &output)
                    renderInline(line.children, depth: depth + 1, into: &output)
                }
            }
            output += "</h\(level)>"
        case "p":
            output += "<p\(idAttribute)>"
            renderInline(element.children, depth: depth + 1, into: &output)
            output += "</p>"
        case "subtitle":
            output += "<p class=\"tv-subtitle\"\(idAttribute)>"
            renderInline(element.children, depth: depth + 1, into: &output)
            output += "</p>"
        case "text-author", "date":
            output += "<p class=\"tv-text-author\"\(idAttribute)>"
            renderInline(element.children, depth: depth + 1, into: &output)
            output += "</p>"
        case "v":
            output += "<p\(idAttribute)>"
            renderInline(element.children, depth: depth + 1, into: &output)
            output += "</p>"
        case "empty-line":
            output += "<p class=\"tv-empty-line\"\(idAttribute)>&#160;</p>"
        case "epigraph", "annotation", "cite", "poem", "stanza":
            let tag: String, cls: String
            switch element.localName {
            case "epigraph": (tag, cls) = ("blockquote", "tv-epigraph")
            case "annotation": (tag, cls) = ("div", "tv-annotation")
            case "cite": (tag, cls) = ("blockquote", "tv-cite")
            case "poem": (tag, cls) = ("div", "tv-poem")
            default: (tag, cls) = ("div", "tv-stanza")
            }
            output += "<\(tag) class=\"\(cls)\"\(idAttribute)>"
            for child in element.childElements {
                if child.localName == "title" {
                    Self.anchors(in: child, into: &output)
                    output += "<p class=\"tv-subtitle\">" + XHTMLText.escape(Self.titleText(child)) + "</p>"
                } else {
                    render(child, depth: depth + 1, headingLevel: headingLevel, path: path, sectionIDs: sectionIDs, into: &output)
                }
            }
            output += "</\(tag)>"
        case "image":
            let tag = imageTag(element) ?? ""
            output += "<div class=\"tv-center\"\(idAttribute)>\(tag)</div>"
        case "table":
            renderTable(element, depth: depth, into: &output)
        default:
            // Unknown block containers keep their content.
            Self.anchor(for: element, into: &output)
            for child in element.childElements {
                render(child, depth: depth + 1, headingLevel: headingLevel, path: path, sectionIDs: sectionIDs, into: &output)
            }
        }
    }

    private mutating func renderTable(_ table: MarkupElement, depth: Int, into output: inout String) {
        output += "<table\(Self.idAttribute(table))>"
        for row in table.childElements where row.localName == "tr" {
            output += "<tr\(Self.idAttribute(row))>"
            for cell in row.childElements where cell.localName == "td" || cell.localName == "th" {
                var attributes = Self.idAttribute(cell)
                for key in ["colspan", "rowspan"] {
                    if let value = cell.attribute(key).flatMap({ Int($0) }), (1...1_000).contains(value) {
                        attributes += " \(key)=\"\(value)\""
                    }
                }
                switch cell.attribute("align")?.lowercased() {
                case "center": attributes += " class=\"tv-center\""
                case "right": attributes += " class=\"tv-right\""
                default: break
                }
                output += "<\(cell.localName)\(attributes)>"
                renderInline(cell.children, depth: depth + 2, into: &output)
                output += "</\(cell.localName)>"
            }
            output += "</tr>"
        }
        output += "</table>"
    }

    private mutating func renderInline(_ nodes: [MarkupElement.Node], depth: Int, into output: inout String) {
        for node in nodes {
            switch node {
            case let .text(text):
                output += XHTMLText.escape(text)
            case let .element(element):
                guard depth < limits.maxDepth else {
                    output += XHTMLText.escape(element.textContent)
                    continue
                }
                let tag: String?
                switch element.localName {
                case "strong": tag = "strong"
                case "emphasis": tag = "em"
                case "strikethrough": tag = "s"
                case "sub": tag = "sub"
                case "sup": tag = "sup"
                case "code": tag = "code"
                case "style": tag = "span"
                case "image":
                    Self.anchor(for: element, into: &output)
                    if let image = imageTag(element) { output += image }
                    continue
                case "a":
                    if let href = linkHref(element) {
                        let note = element.attribute("type")?.lowercased() == "note"
                        output += "<a href=\"\(XHTMLText.escape(href))\"\(Self.idAttribute(element))" + (note ? " epub:type=\"noteref\"" : "") + ">"
                        renderInline(element.children, depth: depth + 1, into: &output)
                        output += "</a>"
                    } else {
                        Self.anchor(for: element, into: &output)
                        renderInline(element.children, depth: depth + 1, into: &output)
                    }
                    continue
                default: tag = nil
                }
                if let tag { output += "<\(tag)\(Self.idAttribute(element))>" }
                else { Self.anchor(for: element, into: &output) }
                renderInline(element.children, depth: depth + 1, into: &output)
                if let tag { output += "</\(tag)>" }
            }
        }
    }

    private static func idAttribute(_ element: MarkupElement) -> String {
        ConvertedHTMLSerializer.identifier(element.attribute("id")).map { " id=\"\(XHTMLText.escape($0))\"" } ?? ""
    }

    private static func anchor(for element: MarkupElement, into output: inout String) {
        let attribute = idAttribute(element)
        if !attribute.isEmpty { output += "<span\(attribute)></span>" }
    }

    private static func anchors(in element: MarkupElement, into output: inout String) {
        anchor(for: element, into: &output)
        for child in element.childElements { anchors(in: child, into: &output) }
    }

    private func linkHref(_ element: MarkupElement) -> String? {
        guard let href = Self.href(element)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if href.hasPrefix("#") {
            let id = String(href.dropFirst())
            return chapterByID[id].map { ConvertedBook.chapterHref($0, fragment: id) }
        }
        let lower = href.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") ? href : nil
    }

    private mutating func imageTag(_ element: MarkupElement) -> String? {
        guard !textOnly else { return nil }
        guard let href = Self.href(element), let path = image(for: href) else { return nil }
        let alt = element.attribute("alt") ?? element.attribute("title") ?? ""
        return "<img src=\"\(XHTMLText.escape(ConvertedBook.resourceHref(path)))\" alt=\"\(XHTMLText.escape(alt))\"/>"
    }

    /// The package path of the `<binary>` an `#id` href names.
    private mutating func image(for href: String) -> String? {
        guard href.hasPrefix("#") else { return nil }
        let id = String(href.dropFirst())
        if let existing = resources.path(forKey: id) { return existing }
        guard !resources.hasAttempted(id), let binary = binaries[id] else { return nil }
        // FB2 <binary> has a text payload. Count its raw bytes without allocating a decoded
        // buffer and reserve the attempt before joining or base64 decoding.
        let rawBytes = binary.children.reduce(0) { sum, node in
            if case let .text(text) = node { return sum + text.utf8.count }
            return sum
        }
        let cap = min(limits.maxResourceBytes, Int.max / 8) / 3 * 4 + 4_096
        return resources.image(key: id, inputBytes: rawBytes, maxInputPerImage: cap) {
            let encoded = binary.children.compactMap { node -> String? in
                if case let .text(text) = node { return text }
                return nil
            }.joined()
            return Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)
        }
    }

    /// `l:href` / `xlink:href` (any prefix).
    private static func href(_ element: MarkupElement) -> String? {
        element.attribute("href")
    }

    private static func titleText(_ title: MarkupElement) -> String {
        let lines = title.childElements.filter { $0.localName == "p" }.map { XHTMLText.collapsed($0.textContent) }
        let text = lines.isEmpty ? XHTMLText.collapsed(title.textContent) : lines.filter { !$0.isEmpty }.joined(separator: " ")
        return XHTMLText.shortTitle(text, limit: 120)
    }

    private static func authorName(_ author: MarkupElement) -> String {
        let parts = ["first-name", "middle-name", "last-name"].compactMap { author.firstChild($0) }
            .map { XHTMLText.collapsed($0.textContent) }.filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: " ") }
        return author.firstChild("nickname").map { XHTMLText.collapsed($0.textContent) } ?? ""
    }
}
