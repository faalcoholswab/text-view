import Foundation

public enum EPUBTextExtractor {
    /// Tolerant HTML/XHTML → text: drops script/style/head/template/noscript…, decodes named and
    /// numeric entities, block elements and <br> become paragraph breaks ("\n"), whitespace collapsed.
    /// Checks Task cancellation; stops at maxCharacters.
    public static func plainText(fromMarkup data: Data, maxCharacters: Int = 4_000_000) throws -> String {
        var tokenizer = MarkupTokenizer(data: data, rawTextElements: rawTextElements)
        return try extract(&tokenizer, maxCharacters: maxCharacters).joined(separator: "\n")
    }

    public static func plainText(fromMarkup markup: String, maxCharacters: Int = 4_000_000) throws -> String {
        var tokenizer = MarkupTokenizer(bytes: Array(markup.utf8), rawTextElements: rawTextElements)
        return try extract(&tokenizer, maxCharacters: maxCharacters).joined(separator: "\n")
    }

    public static func paragraphs(fromMarkup data: Data, maxCharacters: Int = 4_000_000) throws -> [String] {
        var tokenizer = MarkupTokenizer(data: data, rawTextElements: rawTextElements)
        return try extract(&tokenizer, maxCharacters: maxCharacters)
    }

    public static func paragraphs(fromMarkup markup: String, maxCharacters: Int = 4_000_000) throws -> [String] {
        var tokenizer = MarkupTokenizer(bytes: Array(markup.utf8), rawTextElements: rawTextElements)
        return try extract(&tokenizer, maxCharacters: maxCharacters)
    }

    private static let rawTextElements: Set<String> = ["script", "style"]

    private static let skippedElements: Set<String> = [
        "script", "style", "head", "template", "noscript", "iframe", "title", "object", "embed", "audio", "video",
        "canvas", "select", "button", "math",
    ]

    private static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "caption", "dd", "details", "dialog", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup",
        "hr", "html", "legend", "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "td",
        "tfoot", "th", "thead", "tr", "ul",
    ]

    private struct Builder {
        let maxCharacters: Int
        var paragraphs: [String] = []
        var current = ""
        var pendingSpace = false
        /// Characters emitted so far, counting one separator between paragraphs.
        var count = 0
        var steps = 0
        var isFull: Bool { count >= maxCharacters }

        mutating func append(_ text: String, preformatted: Bool) throws {
            if try MarkupText.isIsolatedText(text, checkpoint: { try Task.checkCancellation() }) {
                try appendIsolatedScalars(text, preformatted: preformatted)
                return
            }
            for character in text {
                guard !isFull else { return }
                steps += 1
                if steps & 0xFFFF == 0 { try Task.checkCancellation() }
                if preformatted, character.unicodeScalars.contains(where: { $0 == "\n" }) {
                    breakParagraph()
                } else if MarkupText.isCollapsibleSpace(character) {
                    pendingSpace = !current.isEmpty
                } else {
                    if current.isEmpty, !paragraphs.isEmpty { count += 1 }
                    if pendingSpace, count < maxCharacters {
                        current.append(" ")
                        count += 1
                    }
                    pendingSpace = false
                    guard count < maxCharacters else { return }
                    current.append(character)
                    count += 1
                }
            }
        }

        /// `append` for text whose every scalar is a `Character` of its own (a CR LF pair, both
        /// collapsible, acts the same either way), without grapheme segmentation; kept runs are
        /// copied whole. Their bounds sit at spaces, so they are `Character` boundaries.
        private mutating func appendIsolatedScalars(_ text: String, preformatted: Bool) throws {
            let scalars = text.unicodeScalars
            var run: String.Index?
            var index = scalars.startIndex
            defer { if let run { current += text[run..<index] } }
            while index < scalars.endIndex {
                guard !isFull else { return }
                steps += 1
                if steps & 0xFFFF == 0 { try Task.checkCancellation() }
                let scalar = scalars[index]
                let breaks = preformatted && scalar == "\n"
                if !breaks, !MarkupText.isCollapsibleSpace(scalar) {
                    if run == nil {
                        if current.isEmpty, !paragraphs.isEmpty { count += 1 }
                        if pendingSpace, count < maxCharacters {
                            current.append(" ")
                            count += 1
                        }
                        pendingSpace = false
                        guard count < maxCharacters else { return }
                        run = index
                    }
                    count += 1
                } else {
                    if let start = run {
                        current += text[start..<index]
                        run = nil
                    }
                    if breaks { breakParagraph() } else { pendingSpace = !current.isEmpty }
                }
                index = scalars.index(after: index)
            }
        }

        mutating func breakParagraph() {
            pendingSpace = false
            guard !current.isEmpty else { return }
            paragraphs.append(current)
            current = ""
        }
    }

    /// Open skipped elements. The stack is bounded; deeper skipped starts only raise
    /// `overflow`, which their end tags consume, so hidden content never leaks early.
    /// Per-name counts make an end tag that closes nothing O(1).
    private struct SkipStack {
        static let maxDepth = 256
        private var names: [String] = []
        private var open: [String: Int] = [:]
        private var overflow = 0

        var isEmpty: Bool { names.isEmpty }

        mutating func push(_ name: String) {
            guard names.count < Self.maxDepth else {
                overflow += 1
                return
            }
            names.append(name)
            open[name, default: 0] += 1
        }

        /// Closes `name` and everything opened inside it; false when nothing was closed.
        mutating func close(_ name: String) -> Bool {
            if overflow > 0, skippedElements.contains(name) {
                overflow -= 1
                return true
            }
            guard open[name, default: 0] > 0 else { return false }
            overflow = 0
            while let top = names.popLast() {
                open[top, default: 1] -= 1
                if top == name { break }
            }
            return true
        }
    }

    private static func extract(_ tokenizer: inout MarkupTokenizer, maxCharacters: Int) throws -> [String] {
        try Task.checkCancellation()
        var builder = Builder(maxCharacters: max(0, maxCharacters))
        var skipped = SkipStack()
        var preDepth = 0
        var tokens = 0
        while !builder.isFull, let token = try tokenizer.next() {
            tokens += 1
            if tokens & 0x3FF == 0 { try Task.checkCancellation() }
            switch token {
            case .startTag(let tag):
                let name = tag.localName
                if name == "body" { _ = skipped.close("head") }  // tolerate an unclosed <head>
                if skippedElements.contains(name) || tag.attributes.contains(where: { $0.localName == "data-tv-image-alt" }) {
                    if !tag.selfClosing, !MarkupElement.htmlVoidElements.contains(name) { skipped.push(name) }
                    continue
                }
                guard skipped.isEmpty else { continue }
                if name == "br" || blockElements.contains(name) { builder.breakParagraph() }
                if name == "pre", !tag.selfClosing { preDepth += 1 }
            case .endTag(let name):
                if skipped.close(name) { continue }
                guard skipped.isEmpty else { continue }
                if blockElements.contains(name) || name == "br" { builder.breakParagraph() }
                if name == "pre" { preDepth = max(0, preDepth - 1) }
            case .text(let text):
                guard skipped.isEmpty else { continue }
                try builder.append(text, preformatted: preDepth > 0)
            }
        }
        builder.breakParagraph()
        try Task.checkCancellation()
        return builder.paragraphs
    }
}
