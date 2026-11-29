import Foundation

/// Re-serializes a tolerant `MarkupElement` tree of book HTML (MOBI, KF8) as well-formed, inert
/// XHTML: an allow-list of text elements and attributes; scripts, styles, forms, embedded
/// objects and event handlers are dropped; unknown elements keep only their content. Image
/// sources and link targets are rewritten by the caller, and anything else is removed.
struct ConvertedHTMLSerializer {
    /// Package-relative image href for an `<img>`, or nil to drop it (its `alt` stays as text).
    var image: (MarkupElement) -> String?
    /// Safe href for an `<a>`, or nil to keep only its text.
    var link: (MarkupElement) -> String?
    var maxDepth: Int

    /// Elements dropped together with their content.
    static let dropped: Set<String> = [
        "script", "style", "head", "title", "meta", "link", "base", "object", "embed", "iframe", "frame", "frameset",
        "form", "input", "button", "select", "textarea", "option", "noscript", "template", "guide", "applet", "audio",
        "video", "source", "track", "canvas", "svg", "math", "param", "map", "area",
    ]

    /// Kept as is (with the allowed attributes).
    static let kept: Set<String> = [
        "p", "div", "span", "br", "hr", "h1", "h2", "h3", "h4", "h5", "h6", "b", "strong", "i", "em", "u", "s",
        "del", "ins", "sub", "sup", "small", "blockquote", "pre", "code", "kbd", "samp", "var", "cite", "q", "abbr",
        "dfn", "mark", "ul", "ol", "li", "dl", "dt", "dd", "table", "thead", "tbody", "tfoot", "tr", "td", "th",
        "caption", "figure", "figcaption", "section", "article", "aside", "header", "footer", "ruby", "rt", "rp", "rb",
        "a", "img",
    ]

    /// Renamed elements.
    static let renamed: [String: String] = [
        "strike": "s", "tt": "code", "big": "span", "font": "span", "center": "div", "nav": "div", "main": "div",
        "listing": "pre", "xmp": "pre", "blink": "span",
    ]

    static let void: Set<String> = ["br", "hr", "img"]

    func serialize(_ nodes: [MarkupElement.Node]) -> String {
        var output = ""
        for node in nodes { append(node, depth: 0, into: &output) }
        return output
    }

    private func append(_ node: MarkupElement.Node, depth: Int, into output: inout String) {
        switch node {
        case let .text(text):
            output += XHTMLText.escape(text)
        case let .element(element):
            appendElement(element, depth: depth, into: &output)
        }
    }

    private func appendChildren(_ element: MarkupElement, depth: Int, into output: inout String) {
        for child in element.children { append(child, depth: depth + 1, into: &output) }
    }

    private func appendElement(_ element: MarkupElement, depth: Int, into output: inout String) {
        let source = element.localName
        guard !Self.dropped.contains(source) else { return }
        guard depth < maxDepth else {
            // Beyond the nesting budget only the text survives.
            output += XHTMLText.escape(element.textContent)
            return
        }
        let name: String
        var classes: [String] = []
        if Self.kept.contains(source) {
            name = source
        } else if let target = Self.renamed[source] {
            name = target
            if source == "center" { classes.append("tv-center") }
        } else {
            appendChildren(element, depth: depth, into: &output)
            return
        }
        var attributes = ""
        if let id = Self.identifier(element.attribute("id") ?? (name == "a" ? element.attribute("name") : nil)) {
            attributes += " id=\"\(XHTMLText.escape(id))\""
        }
        for key in ["title", "lang", "dir"] {
            if let value = element.attribute(key), !value.isEmpty {
                attributes += " \(key)=\"\(XHTMLText.escape(value))\""
            }
        }
        if name == "td" || name == "th" {
            for key in ["colspan", "rowspan"] {
                if let value = element.attribute(key).flatMap({ Int($0) }), (1...1_000).contains(value) {
                    attributes += " \(key)=\"\(value)\""
                }
            }
        }
        switch element.attribute("align")?.lowercased() {
        case "center": classes.append("tv-center")
        case "right": classes.append("tv-right")
        default: break
        }
        if !classes.isEmpty { attributes += " class=\"\(classes.joined(separator: " "))\"" }
        switch name {
        case "img":
            guard let src = image(element) else {
                if let alt = element.attribute("alt"), !alt.isEmpty {
                    output += "<span data-tv-image-alt=\"\">" + XHTMLText.escape(alt) + "</span>"
                }
                return
            }
            output += "<img src=\"\(XHTMLText.escape(src))\" alt=\"\(XHTMLText.escape(element.attribute("alt") ?? ""))\"\(attributes)/>"
            return
        case "a":
            if let href = link(element) {
                attributes += " href=\"\(XHTMLText.escape(href))\""
            } else if attributes.isEmpty {
                // A link to nowhere keeps only its text.
                appendChildren(element, depth: depth, into: &output)
                return
            }
        default:
            break
        }
        if Self.void.contains(name) {
            output += "<\(name)\(attributes)/>"
            return
        }
        output += "<\(name)\(attributes)>"
        appendChildren(element, depth: depth, into: &output)
        output += "</\(name)>"
    }

    /// An id usable in XHTML: no whitespace, at most 200 characters.
    static func identifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200, !trimmed.contains(where: { $0.isWhitespace }) else { return nil }
        return trimmed
    }

    /// Every id (and `<a name>`) in `nodes`, in document order.
    static func identifiers(in nodes: [MarkupElement.Node], maxDepth: Int) -> [String] {
        var result: [String] = []
        func visit(_ element: MarkupElement, depth: Int) {
            guard depth < maxDepth, !dropped.contains(element.localName) else { return }
            if let id = identifier(element.attribute("id") ?? (element.localName == "a" ? element.attribute("name") : nil)) {
                result.append(id)
            }
            for case let .element(child) in element.children { visit(child, depth: depth + 1) }
        }
        for case let .element(element) in nodes { visit(element, depth: 0) }
        return result
    }

    /// Text of the first heading in `nodes` (h1–h4), for a chapter title.
    static func firstHeading(in nodes: [MarkupElement.Node]) -> String? {
        for case let .element(element) in nodes {
            if ["h1", "h2", "h3", "h4"].contains(element.localName) {
                let text = XHTMLText.shortTitle(element.textContent(limit: 1_024))
                if !text.isEmpty { return text }
            }
            if dropped.contains(element.localName) { continue }
            if let nested = firstHeading(in: element.children) { return nested }
        }
        return nil
    }

    /// Whether `nodes` hold visible text or an image.
    static func hasContent(_ nodes: [MarkupElement.Node]) -> Bool {
        for node in nodes {
            switch node {
            case let .text(text):
                if text.contains(where: { !$0.isWhitespace }) { return true }
            case let .element(element):
                if dropped.contains(element.localName) { continue }
                if element.localName == "img" || hasContent(element.children) { return true }
            }
        }
        return false
    }

    /// The nodes a reader shows: `html`, `body` unwrapped and `head` dropped, at any position
    /// (KF8 places fragments after the skeleton's closing tags).
    static func contentNodes(_ document: MarkupElement) -> [MarkupElement.Node] {
        var result: [MarkupElement.Node] = []
        func collect(_ nodes: [MarkupElement.Node]) {
            for node in nodes {
                if case let .element(element) = node, element.localName == "html" || element.localName == "body" {
                    collect(element.children)
                } else if case let .element(element) = node, element.localName == "head" {
                    continue
                } else {
                    result.append(node)
                }
            }
        }
        collect(document.children)
        return result
    }

    /// Approximate serialized size of `node`, used to split long chapters.
    static func approximateBytes(_ node: MarkupElement.Node) -> Int {
        switch node {
        case let .text(text): return text.utf8.count
        case let .element(element): return element.children.reduce(16) { $0 + approximateBytes($1) }
        }
    }
}
