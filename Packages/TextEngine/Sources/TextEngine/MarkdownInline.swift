import Foundation

indirect enum MDInline {
    case text(String)
    case code(String)
    case softBreak
    case hardBreak
    case emphasis([MDInline])
    case strong([MDInline])
    case strike([MDInline])
    /// `href` is the raw destination; the writer decides whether it stays a link.
    case link(href: String, title: String?, [MDInline])
    case image(src: String, alt: [MDInline], title: String?)
}

/// CommonMark / GFM inline syntax: code spans, emphasis and strong (delimiter runs with the
/// flanking and rule-of-three checks), `~~strikethrough~~`, inline and reference links and
/// images, `<autolinks>`, bare `http(s)://` and `www.` links, backslash escapes, entity
/// references and line breaks. Raw HTML stays text.
struct MDInlineParser {
    let references: [String: MDReference]
    let limits: MarkdownLimits
    var textOnly = false

    /// Allowed external schemes; the reader shows them as links but never opens them.
    static let externalSchemes: Set<String> = ["http", "https", "mailto"]

    // MARK: Output

    /// XHTML for `text`; `fragment(id)` resolves an in-document `#id` link to its chapter href.
    func render(_ text: String, fragment: (String) -> String?, into html: inout MDOutput) {
        guard !html.exceeded else { return }
        write(parse(text), fragment: fragment, into: &html)
    }

    func plainText(_ text: String) -> String {
        var result = ""
        Self.plain(parse(text), into: &result)
        return result.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func plain(_ nodes: [MDInline], into result: inout String) {
        for node in nodes {
            switch node {
            case let .text(text), let .code(text): result += text
            case .softBreak, .hardBreak: result += " "
            case let .emphasis(children), let .strong(children), let .strike(children), let .link(_, _, children):
                plain(children, into: &result)
            case let .image(_, alt, _): plain(alt, into: &result)
            }
        }
    }

    private func write(_ nodes: [MDInline], fragment: (String) -> String?, into html: inout MDOutput) {
        for node in nodes {
            guard !html.exceeded else { return }
            switch node {
            case let .text(text): html.escaped(text)
            case let .code(text):
                html += "<code>"
                html.escaped(text)
                html += "</code>"
            case .softBreak: html += "\n"
            case .hardBreak: html += "<br/>\n"
            case let .emphasis(children):
                html += "<em>"
                write(children, fragment: fragment, into: &html)
                html += "</em>"
            case let .strong(children):
                html += "<strong>"
                write(children, fragment: fragment, into: &html)
                html += "</strong>"
            case let .strike(children):
                html += "<del>"
                write(children, fragment: fragment, into: &html)
                html += "</del>"
            case let .link(href, title, children):
                let titleAttribute = title.map { " title=\"\(MDText.escape($0))\"" } ?? ""
                if let target = Self.linkTarget(href, fragment: fragment) {
                    html += "<a href=\"\(MDText.escape(target))\"\(titleAttribute)>"
                    write(children, fragment: fragment, into: &html)
                    html += "</a>"
                } else {
                    html += "<span class=\"tv-link\"\(titleAttribute)>"
                    write(children, fragment: fragment, into: &html)
                    html += "</span>"
                }
            case let .image(src, alt, title):
                let safeImage = Self.isSafeImage(src)
                if textOnly, safeImage {
                    html += "<img/>"
                    continue
                }
                var altText = ""
                Self.plain(alt, into: &altText)
                if safeImage {
                    html += "<img src=\""
                    html.escaped(src)
                    html += "\" alt=\""
                    html.escaped(altText)
                    html += "\""
                    html += title.map { " title=\"\(MDText.escape($0))\"" } ?? ""
                    html += "/>"
                } else {
                    html += "<span class=\"tv-image-alt\">"
                    html.escaped(altText.isEmpty ? "이미지" : altText)
                    html += "</span>"
                }
            }
        }
    }

    /// The href a link keeps, or nil when it must not be a link. Whitespace and control
    /// characters are ignored when reading the scheme, as browsers do (`java\tscript:`).
    static func linkTarget(_ raw: String, fragment: (String) -> String?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            let id = String(trimmed.dropFirst())
            return fragment(id.removingPercentEncoding ?? id)
        }
        let compact = String(String.UnicodeScalarView(trimmed.unicodeScalars.filter { $0.value > 0x20 && $0.value != 0x7F }))
        guard let colon = compact.firstIndex(of: ":") else { return nil }
        let scheme = compact[..<colon]
        guard let first = scheme.unicodeScalars.first, CharacterSet.letters.contains(first),
              scheme.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "." || $0 == "-" }),
              externalSchemes.contains(scheme.lowercased()) else { return nil }
        return compact
    }

    /// Only inline raster `data:` images: nothing is ever fetched.
    static func isSafeImage(_ src: String) -> Bool {
        let lower = src.prefix(32).lowercased()
        guard ["data:image/png;base64,", "data:image/jpeg;base64,", "data:image/jpg;base64,", "data:image/gif;base64,",
               "data:image/webp;base64,"].contains(where: { lower.hasPrefix($0) }),
              src.utf8.count <= 16 * 1_024 * 1_024, let comma = src.firstIndex(of: ",") else { return false }
        return src[src.index(after: comma)...].unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "+" || $0 == "/" || $0 == "="
        }
    }

    // MARK: Parsing

    private enum Piece {
        case inline(MDInline, depth: Int = 0)
        case delimiter(Delimiter)
        case bracket(Bracket)

        var depth: Int {
            if case let .inline(_, depth) = self { return depth }
            return 0
        }
    }

    private struct Delimiter {
        let character: Unicode.Scalar
        var count: Int
        let canOpen: Bool
        let canClose: Bool
    }

    private struct Bracket {
        let image: Bool
        /// Scalar index just after `[`.
        let start: Int
    }

    private struct InlineBudget {
        static let maxDepth = 32
        static let maxNodes = 2_048
        var constructed = 0
        var lookahead: Int
        var emphasisWork = maxNodes * 12
        var exhausted = false

        mutating func wrap(depth: Int) -> Bool {
            guard depth <= Self.maxDepth, constructed < Self.maxNodes else {
                exhausted = true
                return false
            }
            constructed += 1
            return true
        }
    }

    func parse(_ text: String) -> [MDInline] {
        let s = Array(text.unicodeScalars)
        let backticks = BacktickIndex(s)
        var budget = InlineBudget(lookahead: s.count * 4 + 4_096)
        var pieces: [Piece] = []
        var tokensSpent = 0
        var openBrackets: [Int] = []
        var firstActiveLinkOpener = 0
        var buffer = String.UnicodeScalarView()
        var delimiters = 0
        func append(_ piece: Piece) {
            pieces.append(piece)
            tokensSpent += 1
        }
        func flush() {
            guard !buffer.isEmpty else { return }
            append(.inline(.text(String(buffer))))
            buffer = String.UnicodeScalarView()
        }
        var index = 0
        while index < s.count {
            // Do not build an unbounded token array. Preserve the unparsed suffix verbatim.
            if tokensSpent + budget.constructed >= InlineBudget.maxNodes - 3 {
                buffer.append(contentsOf: s[index...])
                break
            }
            if budget.exhausted { return [.text(text)] }
            let c = s[index]
            switch c {
            case "\\":
                if index + 1 < s.count, MDText.isASCIIPunctuation(s[index + 1]) {
                    buffer.append(s[index + 1])
                    index += 2
                } else if index + 1 < s.count, s[index + 1] == "\n" {
                    flush()
                    append(.inline(.hardBreak))
                    index += 2
                    while index < s.count, s[index] == " " { index += 1 }
                } else {
                    buffer.append(c)
                    index += 1
                }
            case "`":
                let run = Self.runLength(s, at: index)
                if let close = backticks.next(from: index + run, length: run) {
                    flush()
                    var content = String(String.UnicodeScalarView(s[(index + run)..<close])).replacingOccurrences(of: "\n", with: " ")
                    if content.count >= 2, content.first == " ", content.last == " ", content.contains(where: { $0 != " " }) {
                        content = String(content.dropFirst().dropLast())
                    }
                    append(.inline(.code(content)))
                    index = close + run
                } else {
                    buffer.append(contentsOf: s[index..<(index + run)])
                    index += run
                }
            case "*", "_", "~":
                let run = Self.runLength(s, at: index)
                let before: Unicode.Scalar = index > 0 ? s[index - 1] : " "
                let after: Unicode.Scalar = index + run < s.count ? s[index + run] : " "
                let left = !Self.isWhitespace(after) && (!Self.isPunctuation(after) || Self.isWhitespace(before) || Self.isPunctuation(before))
                let right = !Self.isWhitespace(before) && (!Self.isPunctuation(before) || Self.isWhitespace(after) || Self.isPunctuation(after))
                let canOpen = c == "_" ? left && (!right || Self.isPunctuation(before)) : left
                let canClose = c == "_" ? right && (!left || Self.isPunctuation(after)) : right
                if run <= 12, delimiters < limits.maxDelimitersPerParagraph, (canOpen || canClose), c != "~" || run <= 2 {
                    delimiters += run
                    flush()
                    append(.delimiter(Delimiter(character: c, count: run, canOpen: canOpen, canClose: canClose)))
                } else {
                    buffer.append(contentsOf: s[index..<(index + run)])
                }
                index += run
            case "!" where index + 1 < s.count && s[index + 1] == "[":
                flush()
                openBrackets.append(pieces.count)
                append(.bracket(Bracket(image: true, start: index + 2)))
                index += 2
            case "[":
                flush()
                openBrackets.append(pieces.count)
                append(.bracket(Bracket(image: false, start: index + 1)))
                index += 1
            case "]":
                guard !openBrackets.isEmpty else {
                    buffer.append(c)
                    index += 1
                    continue
                }
                flush()
                tokensSpent += 1
                index = closeBracket(
                    s, at: index, pieces: &pieces, opener: openBrackets.popLast(),
                    firstActiveLinkOpener: &firstActiveLinkOpener, budget: &budget
                )
            case "<":
                if let (node, end) = Self.autolink(s, at: index) {
                    flush()
                    tokensSpent += 1 // Autolinks also create their text child.
                    append(.inline(node, depth: 1))
                    index = end
                } else {
                    buffer.append(c)
                    index += 1
                }
            case "&":
                if let (decoded, length) = MDText.entity(s, at: index) {
                    buffer.append(contentsOf: decoded.unicodeScalars)
                    index += length
                } else {
                    buffer.append(c)
                    index += 1
                }
            case "\n":
                var spaces = 0
                while let last = buffer.last, last == " " {
                    buffer.removeLast()
                    spaces += 1
                }
                flush()
                append(.inline(spaces >= 2 ? .hardBreak : .softBreak))
                index += 1
                while index < s.count, s[index] == " " { index += 1 }
            case "h", "H", "w", "W":
                let before: Unicode.Scalar = index > 0 ? s[index - 1] : " "
                if Self.isWhitespace(before) || "*_~(".unicodeScalars.contains(before),
                   let (node, end) = Self.bareLink(s, at: index) {
                    flush()
                    tokensSpent += 1
                    append(.inline(node, depth: 1))
                    index = end
                } else {
                    buffer.append(c)
                    index += 1
                }
            default:
                buffer.append(c)
                index += 1
            }
        }
        flush()
        let result = Self.resolveEmphasis(pieces[...], budget: &budget)
        return budget.exhausted ? [.text(text)] : Self.inlines(result[...])
    }

    /// Handles `]` at `index`; returns the index after what it consumed.
    private func closeBracket(
        _ s: [Unicode.Scalar], at index: Int, pieces: inout [Piece],
        opener: Int?, firstActiveLinkOpener: inout Int, budget: inout InlineBudget
    ) -> Int {
        guard let opener,
              case let .bracket(bracket) = pieces[opener] else {
            pieces.append(.inline(.text("]")))
            return index + 1
        }
        let literal = MDInline.text(bracket.image ? "![" : "[")
        guard bracket.image || bracket.start >= firstActiveLinkOpener else {
            pieces[opener] = .inline(literal)
            pieces.append(.inline(.text("]")))
            return index + 1
        }
        var destination: (href: String, title: String?)?
        var end = index + 1
        if end < s.count, s[end] == "(", let (href, title, after) = Self.inlineDestination(s, from: end + 1, fuel: &budget.lookahead) {
            destination = (href, title)
            end = after
        } else if !references.isEmpty, index - bracket.start <= 1_000 {
            let span = max(1, index - bracket.start)
            if budget.lookahead >= span {
                budget.lookahead -= span
                var label = MDText.normalizedLabel(String(String.UnicodeScalarView(s[bracket.start..<index])))
                if end < s.count, s[end] == "[", budget.lookahead > 0 {
                    let scanLimit = min(s.count, end + 1 + min(1_000, budget.lookahead))
                    if let close = s[(end + 1)..<scanLimit].firstIndex(of: "]") {
                        budget.lookahead -= min(budget.lookahead, max(1, close - end))
                        let explicit = MDText.normalizedLabel(String(String.UnicodeScalarView(s[(end + 1)..<close])))
                        if !explicit.isEmpty { label = explicit }
                        if references[label] != nil { end = close + 1 }
                    } else {
                        budget.lookahead -= min(budget.lookahead, max(1, scanLimit - end))
                    }
                }
                if let reference = references[label] { destination = (reference.url, reference.title) }
            }
        }
        guard let destination else {
            pieces[opener] = .inline(literal)
            pieces.append(.inline(.text("]")))
            return index + 1
        }
        let resolved = Self.resolveEmphasis(pieces[(opener + 1)...], budget: &budget)
        let depth = 1 + (resolved.lazy.map(\.depth).max() ?? 0)
        guard !budget.exhausted, budget.wrap(depth: depth) else { return end }
        let children = Self.inlines(resolved[...])
        pieces.removeSubrange(opener...)
        if bracket.image {
            pieces.append(.inline(.image(src: destination.href, alt: children, title: destination.title), depth: depth))
        } else {
            pieces.append(.inline(.link(href: destination.href, title: destination.title, children), depth: depth))
            // Links cannot contain links: earlier `[` openers are now literal.
            firstActiveLinkOpener = index + 1
        }
        return end
    }

    /// `dest "title")` after `(`; returns the destination, title and the index after `)`.
    private static func inlineDestination(_ s: [Unicode.Scalar], from start: Int, fuel: inout Int) -> (String, String?, Int)? {
        let end = min(s.count, start + min(4_096, fuel))
        var index = start
        defer { fuel -= min(fuel, max(1, index - start)) }
        func skipSpace() { while index < end, s[index] == " " || s[index] == "\n" { index += 1 } }
        skipSpace()
        var destination = String.UnicodeScalarView()
        if index < end, s[index] == "<" {
            index += 1
            while index < end, s[index] != ">" {
                if s[index] == "\n" || s[index] == "<" { return nil }
                if s[index] == "\\", index + 1 < end { destination.append(s[index]); index += 1 }
                destination.append(s[index])
                index += 1
            }
            guard index < end else { return nil }
            index += 1
        } else {
            var depth = 0
            while index < end {
                let c = s[index]
                if c == " " || c == "\n" || c.value < 0x20 { break }
                if c == "\\", index + 1 < end {
                    destination.append(c)
                    destination.append(s[index + 1])
                    index += 2
                    continue
                }
                if c == "(" { depth += 1; guard depth <= 32 else { return nil } }
                if c == ")" { if depth == 0 { break }; depth -= 1 }
                destination.append(c)
                index += 1
            }
        }
        skipSpace()
        var title: String?
        if index < end, s[index] == "\"" || s[index] == "'" || s[index] == "(" {
            let close: Unicode.Scalar = s[index] == "(" ? ")" : s[index]
            index += 1
            var value = String.UnicodeScalarView()
            while index < end, s[index] != close {
                if s[index] == "\\", index + 1 < end { value.append(s[index]); index += 1 }
                value.append(s[index])
                index += 1
            }
            guard index < end else { return nil }
            index += 1
            title = MDText.unescaped(String(value))
            skipSpace()
        }
        guard index < end, s[index] == ")" else { return nil }
        return (MDText.unescaped(String(destination)), title, index + 1)
    }

    /// `<scheme:…>` or `<user@host>`.
    private static func autolink(_ s: [Unicode.Scalar], at index: Int) -> (MDInline, Int)? {
        var end = index + 1
        while end < s.count, end - index < 2_048, s[end] != ">" {
            if s[end] == "<" || s[end] == " " || s[end].value < 0x20 { return nil }
            end += 1
        }
        guard end < s.count, s[end] == ">", end > index + 1 else { return nil }
        let content = String(String.UnicodeScalarView(s[(index + 1)..<end]))
        if let colon = content.firstIndex(of: ":"), content.distance(from: content.startIndex, to: colon) >= 2,
           content[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }),
           content.first?.isLetter == true {
            return (.link(href: content, title: nil, [.text(content)]), end + 1)
        }
        let parts = content.split(separator: "@")
        if parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
           content.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".!#$%&'*+/=?^_`{|}~-@".contains($0)) }) {
            return (.link(href: "mailto:" + content, title: nil, [.text(content)]), end + 1)
        }
        return nil
    }

    /// GFM extended autolinks: `http://…`, `https://…`, `www.…`, trailing punctuation excluded.
    private static func bareLink(_ s: [Unicode.Scalar], at index: Int) -> (MDInline, Int)? {
        let rest = String(String.UnicodeScalarView(s[index..<min(s.count, index + 8)])).lowercased()
        let prefix: String
        if rest.hasPrefix("https://") { prefix = "" } else if rest.hasPrefix("http://") { prefix = "" }
        else if rest.hasPrefix("www.") { prefix = "http://" } else { return nil }
        var end = index
        while end < s.count, !isWhitespace(s[end]), s[end] != "<", end - index < 2_048 { end += 1 }
        var parentheses = 0
        for position in index..<end {
            if s[position] == "(" { parentheses += 1 } else if s[position] == ")" { parentheses -= 1 }
        }
        while end > index {
            let last = s[end - 1]
            if "?!.,:*_~'\"".unicodeScalars.contains(last) {
                end -= 1
            } else if last == ")", parentheses < 0 {
                parentheses += 1
                end -= 1
            } else {
                break
            }
        }
        let text = String(String.UnicodeScalarView(s[index..<end]))
        guard text.count > (prefix.isEmpty ? 8 : 4) else { return nil }
        return (.link(href: prefix + text, title: nil, [.text(text)]), end)
    }

    private static func runLength(_ s: [Unicode.Scalar], at index: Int) -> Int {
        var end = index
        while end < s.count, s[end] == s[index] { end += 1 }
        return end - index
    }

    private struct BacktickIndex {
        private var positions: [Int: [Int]] = [:]

        init(_ scalars: [Unicode.Scalar]) {
            var index = 0
            while index < scalars.count {
                if scalars[index] == "`" {
                    let size = MDInlineParser.runLength(scalars, at: index)
                    positions[size, default: []].append(index)
                    index += size
                } else {
                    index += 1
                }
            }
        }

        func next(from start: Int, length: Int) -> Int? {
            guard let matches = positions[length] else { return nil }
            var low = 0, high = matches.count
            while low < high {
                let mid = low + (high - low) / 2
                if matches[mid] < start { low = mid + 1 } else { high = mid }
            }
            return low < matches.count ? matches[low] : nil
        }
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        MDText.isASCIIPunctuation(scalar) || CharacterSet.punctuationCharacters.contains(scalar)
            || CharacterSet.symbols.contains(scalar)
    }

    // MARK: Emphasis

    /// CommonMark's "process emphasis": each closer meets the nearest compatible opener.
    private static func resolveEmphasis(_ input: ArraySlice<Piece>, budget: inout InlineBudget) -> [Piece] {
        var items = Array(input)
        var closerIndex = 0
        while closerIndex < items.count {
            guard case let .delimiter(closer) = items[closerIndex], closer.canClose else {
                closerIndex += 1
                continue
            }
            var openerIndex: Int?
            var search = closerIndex - 1
            while search >= 0 {
                guard budget.emphasisWork > 0 else { budget.exhausted = true; return items }
                budget.emphasisWork -= 1
                if case let .delimiter(opener) = items[search], opener.character == closer.character, opener.canOpen {
                    if closer.character == "~" {
                        if opener.count == closer.count { openerIndex = search; break }
                    } else {
                        let ruleOfThree = (opener.canClose || closer.canOpen) && (opener.count + closer.count) % 3 == 0
                            && !(opener.count % 3 == 0 && closer.count % 3 == 0)
                        if !ruleOfThree { openerIndex = search; break }
                    }
                }
                search -= 1
            }
            guard let openerIndex, case var .delimiter(opener) = items[openerIndex] else {
                closerIndex += 1
                continue
            }
            var remaining = closer
            let used = closer.character == "~" ? closer.count : (opener.count >= 2 && closer.count >= 2 ? 2 : 1)
            let range = (openerIndex + 1)..<closerIndex
            let cost = items.count - openerIndex
            guard budget.emphasisWork >= cost else { budget.exhausted = true; return items }
            budget.emphasisWork -= cost
            let depth = 1 + (items[range].lazy.map(\.depth).max() ?? 0)
            guard budget.wrap(depth: depth) else { return items }
            let inner = inlines(items[range])
            let node: MDInline = closer.character == "~" ? .strike(inner) : (used == 2 ? .strong(inner) : .emphasis(inner))
            opener.count -= used
            remaining.count -= used
            var replacement: [Piece] = []
            if opener.count > 0 { replacement.append(.delimiter(opener)) }
            replacement.append(.inline(node, depth: depth))
            if remaining.count > 0 { replacement.append(.delimiter(remaining)) }
            items.replaceSubrange(openerIndex...closerIndex, with: replacement)
            closerIndex = openerIndex + replacement.count - (remaining.count > 0 ? 1 : 0)
        }
        return items
    }

    private static func inlines(_ pieces: ArraySlice<Piece>) -> [MDInline] {
        pieces.map { piece in
            switch piece {
            case let .inline(node, _): return node
            case let .delimiter(delimiter): return .text(String(repeating: String(delimiter.character), count: delimiter.count))
            case let .bracket(bracket): return .text(bracket.image ? "![" : "[")
            }
        }
    }
}
