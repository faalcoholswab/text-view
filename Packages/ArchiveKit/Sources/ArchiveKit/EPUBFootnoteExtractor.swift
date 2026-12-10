import Foundation

public struct EPUBFootnotePreview: Sendable, Equatable {
    public let id: String
    public let label: String
    public let bodyText: String
    public let isTruncated: Bool
    public let sourceHref: String

    public init(id: String, label: String, bodyText: String, isTruncated: Bool, sourceHref: String) {
        self.id = id
        self.label = label
        self.bodyText = bodyText
        self.isTruncated = isTruncated
        self.sourceHref = sourceHref
    }
}

public enum EPUBFootnoteExtractor {
    public static func extract(
        fragmentID: String, fromHTML html: String, sourceHref: String, label: String, maxCharacters: Int
    ) -> EPUBFootnotePreview? {
        extract(fragmentID: fragmentID, fromHTML: html, sourceHref: sourceHref, label: label,
                maxCharacters: maxCharacters, requiresFootnoteContext: false)
    }

    public static func extract(
        fragmentID: String, fromHTML data: Data, sourceHref: String, label: String, maxCharacters: Int
    ) -> EPUBFootnotePreview? {
        extract(fragmentID: fragmentID, fromHTML: data, sourceHref: sourceHref, label: label,
                maxCharacters: maxCharacters, requiresFootnoteContext: false)
    }

    public static func extract(
        fragmentID: String, fromHTML html: String, sourceHref: String, label: String = "", maxCharacters: Int = 1800,
        requiresFootnoteContext: Bool = false
    ) -> EPUBFootnotePreview? {
        var tokenizer = MarkupTokenizer(bytes: Array(html.utf8), rawTextElements: rawElements)
        return extract(fragmentID: fragmentID, tokenizer: &tokenizer, sourceHref: sourceHref,
                       label: label, maxCharacters: maxCharacters, requiresFootnoteContext: requiresFootnoteContext)
    }

    public static func extract(
        fragmentID: String, fromHTML data: Data, sourceHref: String, label: String = "", maxCharacters: Int = 1800,
        requiresFootnoteContext: Bool = false
    ) -> EPUBFootnotePreview? {
        var tokenizer = MarkupTokenizer(data: data, rawTextElements: rawElements)
        return extract(fragmentID: fragmentID, tokenizer: &tokenizer, sourceHref: sourceHref,
                       label: label, maxCharacters: maxCharacters, requiresFootnoteContext: requiresFootnoteContext)
    }

    private static func extract(
        fragmentID: String, tokenizer: inout MarkupTokenizer, sourceHref: String, label: String, maxCharacters: Int,
        requiresFootnoteContext: Bool
    ) -> EPUBFootnotePreview? {
        guard !fragmentID.isEmpty, maxCharacters > 0 else { return nil }
        let entityDecoded = MarkupEntities.decode(Array(fragmentID.utf8)[...])
        let decoded = EPUBPath.percentDecode(entityDecoded[...]) ?? entityDecoded
        let ids = Set([decoded, entityDecoded, fragmentID])
        let folded = Set(ids.map { $0.lowercased() })
        var scan = Scan(requiresFootnoteContext: requiresFootnoteContext)
        do {
            while let token = try tokenizer.next() {
                scan.consume(token, ids: ids, folded: folded)
                if let best = scan.best, best.exact, best.selection != nil { break }
            }
        } catch {
            return nil
        }
        while !scan.stack.isEmpty { scan.closeFrame() }
        guard let best = scan.best, let selection = best.selection,
              !requiresFootnoteContext || best.hasFootnoteSemantics || selection.containsBacklink else { return nil }
        let body = scan.body(in: selection.range)
        guard !body.isEmpty else { return nil }
        let end = body.index(body.startIndex, offsetBy: maxCharacters, limitedBy: body.endIndex)
        let text = String(body[..<(end ?? body.endIndex)])
        return EPUBFootnotePreview(
            id: best.id, label: label, bodyText: text, isTruncated: end.map { $0 != body.endIndex } ?? false,
            sourceHref: sourceHref
        )
    }

    private static let rawElements: Set<String> = ["script", "style"]
    private static let noteContainers: Set<String> = ["p", "li", "aside", "dd"]
    private static let fallbackContainers: Set<String> = ["div", "section"]
    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "br", "caption", "dd", "details", "dialog", "div",
        "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hgroup", "hr", "html", "legend", "li", "main", "nav", "ol", "p", "pre", "section", "summary",
        "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
    ]

    private struct Selection {
        let range: Range<Int>
        let containsBacklink: Bool
    }

    private final class Match {
        let id: String
        let exact: Bool
        let isAnchor: Bool
        let hasFootnoteSemantics: Bool
        var selection: Selection?

        init(id: String, exact: Bool, isAnchor: Bool, hasFootnoteSemantics: Bool) {
            self.id = id
            self.exact = exact
            self.isAnchor = isAnchor
            self.hasFootnoteSemantics = hasFootnoteSemantics
        }
    }

    private struct AnchorPromotion {
        let match: Match
        let original: Selection
        let definitionCountAtTargetEnd: Int
    }

    private struct Frame {
        let name: String
        let start: Int
        let match: Match?
        let isDefinition: Bool
        let definitionCountAtStart: Int
        let hasFootnoteSemantics: Bool
        let isBacklink: Bool
        let opsPrefixes: Set<String>
        var containsBacklink: Bool
        var promotedAnchor: AnchorPromotion?
    }

    private struct Scan {
        var best: Match?
        var stack: [Frame] = []
        private let requiresFootnoteContext: Bool
        private var bytes: [UInt8] = []
        private var definitionCount = 0
        private var separator = 0
        private var overflow = 0
        private var backlinkDepth = 0
        private var rawElement: String?

        init(requiresFootnoteContext: Bool) {
            self.requiresFootnoteContext = requiresFootnoteContext
        }

        mutating func consume(_ token: MarkupToken, ids: Set<String>, folded: Set<String>) {
            if let rawElement {
                if case .endTag(let name) = token, name == rawElement { self.rawElement = nil }
                return
            }
            if case .startTag(let tag) = token, rawElements.contains(tag.localName) {
                if !tag.selfClosing { rawElement = tag.localName }
                return
            }
            switch token {
            case .startTag(let tag):
                let name = tag.localName
                if overflow == 0 { closeImplied(by: name) }
                if backlinkDepth == 0, blocks.contains(name) { separator = 2 }
                let isEmpty = tag.selfClosing || MarkupElement.htmlVoidElements.contains(name)
                let isDefinition = Self.isDefinition(tag)
                let definitionCountAtStart = definitionCount
                if isDefinition { definitionCount += 1 }
                guard stack.count < 256 else {
                    if !isEmpty { overflow += 1 }
                    return
                }
                let opsPrefixes = Self.opsPrefixes(declaredBy: tag, inheriting: stack.last?.opsPrefixes ?? [])
                let hasFootnoteSemantics = requiresFootnoteContext && (stack.last?.hasFootnoteSemantics == true
                    || Self.hasFootnoteSemantics(tag, opsPrefixes: opsPrefixes))
                let isBacklink = name == "a" && Self.isBacklink(tag, opsPrefixes: opsPrefixes)
                let containsBacklink = requiresFootnoteContext && isBacklink
                    && (tag.attribute("href")?.utf8.contains(where: { !MarkupTokenizer.isSpace($0) }) == true)
                let frame = Frame(
                    name: name, start: bytes.count,
                    match: match(tag, ids: ids, folded: folded, hasFootnoteSemantics: hasFootnoteSemantics),
                    isDefinition: isDefinition, definitionCountAtStart: definitionCountAtStart,
                    hasFootnoteSemantics: hasFootnoteSemantics, isBacklink: isBacklink, opsPrefixes: opsPrefixes,
                    containsBacklink: containsBacklink
                )
                if isEmpty {
                    finish(frame)
                } else {
                    stack.append(frame)
                    if isBacklink { backlinkDepth += 1 }
                }
            case .endTag(let name):
                if overflow > 0 {
                    if !MarkupElement.htmlVoidElements.contains(name) { overflow -= 1 }
                } else if let index = stack.lastIndex(where: { $0.name == name }) {
                    while stack.count > index { closeFrame() }
                }
                if backlinkDepth == 0, blocks.contains(name) { separator = 2 }
            case .text(let text):
                guard backlinkDepth == 0 else { return }
                for scalar in text.unicodeScalars {
                    if MarkupText.isCollapsibleSpace(scalar) {
                        separator = max(1, separator)
                    } else {
                        if !bytes.isEmpty {
                            if separator == 1 { bytes.append(0x20) }
                            if separator == 2 { bytes.append(contentsOf: [0x0A, 0x0A]) }
                        }
                        separator = 0
                        bytes.append(contentsOf: scalar.utf8)
                    }
                }
            }
        }

        mutating func closeFrame() {
            let frame = stack.removeLast()
            if frame.isBacklink { backlinkDepth -= 1 }
            finish(frame)
            if backlinkDepth == 0, blocks.contains(frame.name) { separator = 2 }
        }

        func body(in range: Range<Int>) -> String {
            let text = String(decoding: bytes[range], as: UTF8.self)
            return text
                .split(separator: "\n")
                .map { paragraph in
                    paragraph.split(separator: " ").compactMap { word -> String? in
                        let clean = word.replacingReturnArrows()
                        return clean.isEmpty || clean.allSatisfy { $0 == "^" } ? nil : clean
                    }.joined(separator: " ")
                }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        }

        private mutating func finish(_ frame: Frame) {
            let selection = Selection(range: frame.start..<bytes.count, containsBacklink: frame.containsBacklink)
            if frame.containsBacklink, let parent = stack.indices.last {
                stack[parent].containsBacklink = true
            }
            if let anchor = frame.promotedAnchor {
                anchor.match.selection = definitionCount > anchor.definitionCountAtTargetEnd ? anchor.original : selection
            }
            guard let match = frame.match else { return }
            guard match.isAnchor, let container = stack.lastIndex(where: { noteContainers.contains($0.name) })
                    ?? stack.lastIndex(where: { fallbackContainers.contains($0.name) }) else {
                match.selection = selection
                return
            }
            let precedingDefinitions = frame.definitionCountAtStart - stack[container].definitionCountAtStart
            let ancestorDefinitions = stack[container...].lazy.filter(\.isDefinition).count
            guard precedingDefinitions == ancestorDefinitions else {
                match.selection = selection
                return
            }
            stack[container].promotedAnchor = AnchorPromotion(
                match: match, original: selection, definitionCountAtTargetEnd: definitionCount
            )
        }

        private mutating func match(
            _ tag: MarkupTag, ids: Set<String>, folded: Set<String>, hasFootnoteSemantics: Bool
        ) -> Match? {
            guard best?.exact != true else { return nil }
            let elementID = tag.attribute("id")
            let candidates = [elementID, tag.attribute("name")].compactMap { $0 }
            let exactID = candidates.first(where: ids.contains)
            let id = exactID ?? (best == nil ? candidates.first(where: { folded.contains($0.lowercased()) }) : nil)
            guard let id else { return nil }
            let isAnchor = tag.localName == "a" || (tag.localName == "span" && id == elementID)
            let match = Match(id: id, exact: exactID != nil, isAnchor: isAnchor, hasFootnoteSemantics: hasFootnoteSemantics)
            best = match
            return match
        }

        private mutating func closeImplied(by name: String) {
            if blocks.contains(name), name != "br",
               let index = stack.lastIndex(where: { $0.name == "p" }) {
                while stack.count > index { closeFrame() }
            }
            let scope: Set<String>
            let peers: Set<String>
            switch name {
            case "li": scope = ["ul", "ol"]; peers = ["li"]
            case "dd", "dt": scope = ["dl"]; peers = ["dd", "dt"]
            default: return
            }
            if let index = stack.lastIndex(where: { scope.contains($0.name) || peers.contains($0.name) }),
               peers.contains(stack[index].name) {
                while stack.count > index { closeFrame() }
            }
        }

        private static func isDefinition(_ tag: MarkupTag) -> Bool {
            let name = tag.localName
            if name == "span" { return tag.attribute("id") != nil }
            return (name == "a" || noteContainers.contains(name) || fallbackContainers.contains(name))
                && (tag.attribute("id") != nil || tag.attribute("name") != nil)
        }

        private static let noteClasses: Set<String> = ["footnote", "footnotes", "endnote", "endnotes"]
        private static let noteTypes = noteClasses.union(["rearnote", "rearnotes"])
        private static let noteRoles: Set<String> = ["doc-footnote", "doc-endnote", "doc-rearnote"]

        private static let opsNamespace = "http://www.idpf.org/2007/ops"

        private static func opsPrefixes(declaredBy tag: MarkupTag, inheriting inherited: Set<String>) -> Set<String> {
            var prefixes = inherited
            for attribute in tag.attributes where attribute.name.hasPrefix("xmlns:") {
                let prefix = String(attribute.name.dropFirst("xmlns:".count))
                if attribute.value == opsNamespace { prefixes.insert(prefix) } else { prefixes.remove(prefix) }
            }
            return prefixes
        }

        // `epub:type` is matched by name, as the bridge's `getAttribute` does, and by any prefix in scope for OPS.
        private static func isEPUBType(_ attribute: MarkupAttribute, opsPrefixes: Set<String>) -> Bool {
            if attribute.name.lowercased() == "epub:type" { return true }
            guard attribute.localName == "type", let colon = attribute.name.firstIndex(of: ":") else { return false }
            return opsPrefixes.contains(String(attribute.name[..<colon]))
        }

        private static func tokens(_ value: String) -> [String] {
            value.utf8.split(whereSeparator: MarkupTokenizer.isSpace).map { String(decoding: $0, as: UTF8.self).lowercased() }
        }

        private static func hasFootnoteSemantics(_ tag: MarkupTag, opsPrefixes: Set<String>) -> Bool {
            tag.attributes.contains { attribute in
                let accepted: Set<String>
                if isEPUBType(attribute, opsPrefixes: opsPrefixes) {
                    accepted = noteTypes
                } else {
                    switch attribute.name.lowercased() {
                    case "role": accepted = noteRoles
                    case "class": accepted = noteClasses
                    default: return false
                    }
                }
                return tokens(attribute.value).contains(where: accepted.contains)
            }
        }

        private static func isBacklink(_ tag: MarkupTag, opsPrefixes: Set<String>) -> Bool {
            tag.attributes.contains { attribute in
                if isEPUBType(attribute, opsPrefixes: opsPrefixes) { return tokens(attribute.value).contains("backlink") }
                switch attribute.name.lowercased() {
                case "role": return tokens(attribute.value).contains("doc-backlink")
                case "class": return attribute.value.lowercased().contains("backlink")
                default: return false
                }
            }
        }
    }
}

private extension Substring {
    func replacingReturnArrows() -> String {
        String(filter { !$0.unicodeScalars.contains { $0 == "↩" || $0 == "↑" } })
    }
}
