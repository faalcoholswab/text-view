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
        fragmentID: String, fromHTML html: String, sourceHref: String, label: String = "", maxCharacters: Int = 1800
    ) -> EPUBFootnotePreview? {
        var tokenizer = MarkupTokenizer(bytes: Array(html.utf8), rawTextElements: rawElements)
        return extract(fragmentID: fragmentID, tokenizer: &tokenizer, sourceHref: sourceHref,
                       label: label, maxCharacters: maxCharacters)
    }

    public static func extract(
        fragmentID: String, fromHTML data: Data, sourceHref: String, label: String = "", maxCharacters: Int = 1800
    ) -> EPUBFootnotePreview? {
        var tokenizer = MarkupTokenizer(data: data, rawTextElements: rawElements)
        return extract(fragmentID: fragmentID, tokenizer: &tokenizer, sourceHref: sourceHref,
                       label: label, maxCharacters: maxCharacters)
    }

    private static func extract(
        fragmentID: String, tokenizer: inout MarkupTokenizer, sourceHref: String, label: String, maxCharacters: Int
    ) -> EPUBFootnotePreview? {
        guard !fragmentID.isEmpty, maxCharacters > 0 else { return nil }
        let entityDecoded = MarkupEntities.decode(Array(fragmentID.utf8)[...])
        let decoded = EPUBPath.percentDecode(entityDecoded[...]) ?? entityDecoded
        let ids = Set([decoded, entityDecoded, fragmentID])
        let folded = Set(ids.map { $0.lowercased() })
        var scan = Scan()
        do {
            while let token = try tokenizer.next() {
                scan.consume(token, ids: ids, folded: folded)
                if let best = scan.best, best.exact, best.range != nil { break }
            }
        } catch {
            return nil
        }
        while !scan.stack.isEmpty { scan.closeFrame() }
        guard let best = scan.best, let range = best.range else { return nil }
        let body = scan.body(in: range)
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

    private final class Match {
        let id: String
        let exact: Bool
        var range: Range<Int>?

        init(id: String, exact: Bool) {
            self.id = id
            self.exact = exact
        }
    }

    private struct Frame {
        let name: String
        let start: Int
        let match: Match?
        let isDefinition: Bool
        var childDefinitions = 0
        var promotedAnchor: (match: Match, originalRange: Range<Int>)?
    }

    private struct Scan {
        var best: Match?
        var stack: [Frame] = []
        private var bytes: [UInt8] = []
        private var separator = 0
        private var overflow = 0
        private var backlinkDepth = 0
        private var rawElement: String?

        mutating func consume(_ token: MarkupToken, ids: Set<String>, folded: Set<String>) {
            if let rawElement {
                if case .endTag(let name) = token, name == rawElement { self.rawElement = nil }
                return
            }
            if case .startTag(let tag) = token, rawElements.contains(tag.localName) {
                if !tag.selfClosing { rawElement = tag.localName }
                return
            }
            if backlinkDepth > 0 {
                switch token {
                case .startTag(let tag) where tag.localName == "a" && !tag.selfClosing: backlinkDepth += 1
                case .endTag("a"): backlinkDepth -= 1
                default: break
                }
                return
            }
            switch token {
            case .startTag(let tag):
                let name = tag.localName
                if overflow == 0 { closeImplied(by: name) }
                if blocks.contains(name) { separator = 2 }
                let isEmpty = tag.selfClosing || MarkupElement.htmlVoidElements.contains(name)
                guard stack.count < 256 else {
                    if !isEmpty { overflow += 1 }
                    return
                }
                let frame = Frame(
                    name: name, start: bytes.count, match: match(tag, ids: ids, folded: folded),
                    isDefinition: (name == "a" || noteContainers.contains(name) || fallbackContainers.contains(name))
                        && (tag.attribute("id") != nil || tag.attribute("name") != nil)
                )
                if name == "a", Self.isBacklink(tag) {
                    finish(frame)
                    if !tag.selfClosing { backlinkDepth = 1 }
                } else if isEmpty {
                    finish(frame)
                } else {
                    stack.append(frame)
                }
            case .endTag(let name):
                if overflow > 0 {
                    if !MarkupElement.htmlVoidElements.contains(name) { overflow -= 1 }
                } else if let index = stack.lastIndex(where: { $0.name == name }) {
                    while stack.count > index { closeFrame() }
                }
                if blocks.contains(name) { separator = 2 }
            case .text(let text):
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
            finish(frame)
            if blocks.contains(frame.name) { separator = 2 }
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
            let range = frame.start..<bytes.count
            if let parent = stack.indices.last {
                let definitions = max(frame.childDefinitions, frame.isDefinition ? 1 : 0)
                stack[parent].childDefinitions = min(2, stack[parent].childDefinitions + definitions)
            }
            if let anchor = frame.promotedAnchor {
                anchor.match.range = fallbackContainers.contains(frame.name) && frame.childDefinitions > 1
                    ? anchor.originalRange : range
            }
            guard let match = frame.match else { return }
            if frame.name == "a",
               let container = stack.lastIndex(where: { noteContainers.contains($0.name) })
                   ?? stack.lastIndex(where: { fallbackContainers.contains($0.name) }) {
                stack[container].promotedAnchor = (match, range)
            } else {
                match.range = range
            }
        }

        private mutating func match(_ tag: MarkupTag, ids: Set<String>, folded: Set<String>) -> Match? {
            guard best?.exact != true else { return nil }
            let candidates = [tag.attribute("id"), tag.attribute("name")].compactMap { $0 }
            let match: Match
            if let id = candidates.first(where: ids.contains) {
                match = Match(id: id, exact: true)
            } else if best == nil, let id = candidates.first(where: { folded.contains($0.lowercased()) }) {
                match = Match(id: id, exact: false)
            } else {
                return nil
            }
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

        private static func isBacklink(_ tag: MarkupTag) -> Bool {
            tag.attributes.contains { attribute in
                let tokens = attribute.value.lowercased().split(whereSeparator: \.isWhitespace)
                switch attribute.name {
                case "role": return tokens.contains("doc-backlink")
                case "epub:type": return tokens.contains("backlink")
                case "class": return tokens.contains { $0.contains("backlink") }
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
