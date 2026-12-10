import Foundation

indirect enum MDInline {
    case text(String)
    case code(String)
    case softBreak
    case hardBreak
    case emphasis([MDInline])
    case strong([MDInline])
    case strike([MDInline])
    case link(href: String, title: String?, [MDInline])
    case image(src: String, alt: [MDInline], title: String?)
}

struct MDInlineParser {
    let references: [String: MDReference]
    let limits: MarkdownLimits
    var textOnly = false

    static let externalSchemes: Set<String> = ["http", "https", "mailto"]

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

    // Browsers can ignore whitespace and controls in a scheme; check the normalized scheme.
    static func linkTarget(_ raw: String, fragment: (String) -> String?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            let id = String(trimmed.dropFirst())
            return fragment(id.removingPercentEncoding ?? id)
        }
        let compact = MDText.string(trimmed.unicodeScalars.filter { $0.value > 0x20 && $0.value != 0x7F })
        guard let colon = compact.firstIndex(of: ":") else { return nil }
        let scheme = compact[..<colon]
        guard let first = scheme.unicodeScalars.first, CharacterSet.letters.contains(first),
              scheme.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "." || $0 == "-" }),
              externalSchemes.contains(scheme.lowercased()) else { return nil }
        return compact
    }

    static func isSafeImage(_ src: String) -> Bool {
        let lower = src.prefix(32).lowercased()
        guard ["data:image/png;base64,", "data:image/jpeg;base64,", "data:image/jpg;base64,", "data:image/gif;base64,",
               "data:image/webp;base64,"].contains(where: { lower.hasPrefix($0) }),
              src.utf8.count <= 16 * 1_024 * 1_024, let comma = src.firstIndex(of: ",") else { return false }
        return src[src.index(after: comma)...].unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "+" || $0 == "/" || $0 == "="
        }
    }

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
        var scanner = InlineScanner(parser: self, scalars: Array(text.unicodeScalars))
        guard scanner.scan() else { return [.text(text)] }
        guard let result = Self.resolveEmphasis(scanner.pieces[...], budget: &scanner.budget), !scanner.budget.exhausted else {
            return [.text(text)]
        }
        return Self.inlines(result[...])
    }

    private struct InlineScanner {
        let parser: MDInlineParser
        let s: [Unicode.Scalar]
        let backticks: BacktickIndex
        var budget: InlineBudget
        var pieces: [Piece] = []
        var tokensSpent = 0
        var openBrackets: [Int] = []
        var firstActiveLinkOpener = 0
        var buffer = String.UnicodeScalarView()
        var delimiters = 0
        var index = 0

        init(parser: MDInlineParser, scalars: [Unicode.Scalar]) {
            self.parser = parser
            s = scalars
            backticks = BacktickIndex(scalars)
            budget = InlineBudget(lookahead: scalars.count * 4 + 4_096)
        }

        mutating func scan() -> Bool {
            while index < s.count {
                if tokensSpent + budget.constructed >= InlineBudget.maxNodes - 3 {
                    literal(s.count - index)
                    break
                }
                if budget.exhausted { return false }
                step(s[index])
            }
            flush()
            return true
        }

        private mutating func step(_ c: Unicode.Scalar) {
            switch c {
            case "\\": backslash()
            case "`": codeSpan()
            case "*", "_", "~": delimiterRun(c)
            case "!" where index + 1 < s.count && s[index + 1] == "[": openBracket(image: true)
            case "[": openBracket(image: false)
            case "]": closeBracket()
            case "<": insertLink(MDInlineParser.autolink(s, at: index))
            case "&": entity()
            case "\n": lineBreak()
            case "h", "H", "w", "W":
                let before: Unicode.Scalar = index > 0 ? s[index - 1] : " "
                let boundary = MDInlineParser.isWhitespace(before) || "*_~(".unicodeScalars.contains(before)
                insertLink(boundary ? MDInlineParser.bareLink(s, at: index) : nil)
            default: literal()
            }
        }

        private mutating func append(_ piece: Piece) {
            pieces.append(piece)
            tokensSpent += 1
        }

        private mutating func flush() {
            guard !buffer.isEmpty else { return }
            append(.inline(.text(String(buffer))))
            buffer = String.UnicodeScalarView()
        }

        private mutating func literal(_ count: Int = 1) {
            for scalar in s[index..<(index + count)] { buffer.append(scalar) }
            index += count
        }

        private mutating func skipSpaces() {
            while index < s.count, s[index] == " " { index += 1 }
        }

        private mutating func backslash() {
            if index + 1 < s.count, MDText.isASCIIPunctuation(s[index + 1]) {
                buffer.append(s[index + 1])
                index += 2
            } else if index + 1 < s.count, s[index + 1] == "\n" {
                flush()
                append(.inline(.hardBreak))
                index += 2
                skipSpaces()
            } else {
                literal()
            }
        }

        private mutating func codeSpan() {
            let run = MDInlineParser.runLength(s, at: index)
            guard let close = backticks.next(from: index + run, length: run) else {
                literal(run)
                return
            }
            flush()
            var content = MDText.string(s[(index + run)..<close]).replacingOccurrences(of: "\n", with: " ")
            if content.count >= 2, content.first == " ", content.last == " ", content.contains(where: { $0 != " " }) {
                content = String(content.dropFirst().dropLast())
            }
            append(.inline(.code(content)))
            index = close + run
        }

        private mutating func delimiterRun(_ c: Unicode.Scalar) {
            let run = MDInlineParser.runLength(s, at: index)
            let (canOpen, canClose) = MDInlineParser.flanking(s, at: index, run: run)
            guard run <= 12, delimiters < parser.limits.maxDelimitersPerParagraph, canOpen || canClose,
                  c != "~" || run <= 2 else {
                literal(run)
                return
            }
            delimiters += run
            flush()
            append(.delimiter(Delimiter(character: c, count: run, canOpen: canOpen, canClose: canClose)))
            index += run
        }

        private mutating func openBracket(image: Bool) {
            let width = image ? 2 : 1
            flush()
            openBrackets.append(pieces.count)
            append(.bracket(Bracket(image: image, start: index + width)))
            index += width
        }

        private mutating func closeBracket() {
            guard let opener = openBrackets.popLast() else {
                literal()
                return
            }
            flush()
            tokensSpent += 1
            index = parser.closeBracket(
                s, at: index, pieces: &pieces, opener: opener,
                firstActiveLinkOpener: &firstActiveLinkOpener, budget: &budget
            )
        }

        private mutating func insertLink(_ link: (MDInline, Int)?) {
            guard let (node, end) = link else {
                literal()
                return
            }
            flush()
            tokensSpent += 1
            append(.inline(node, depth: 1))
            index = end
        }

        private mutating func entity() {
            guard let (decoded, length) = MDText.entity(s, at: index) else {
                literal()
                return
            }
            for scalar in decoded.unicodeScalars { buffer.append(scalar) }
            index += length
        }

        private mutating func lineBreak() {
            var spaces = 0
            while let last = buffer.last, last == " " {
                buffer.removeLast()
                spaces += 1
            }
            flush()
            append(.inline(spaces >= 2 ? .hardBreak : .softBreak))
            index += 1
            skipSpaces()
        }
    }

    private static func flanking(_ s: [Unicode.Scalar], at index: Int, run: Int) -> (canOpen: Bool, canClose: Bool) {
        let before: Unicode.Scalar = index > 0 ? s[index - 1] : " "
        let after: Unicode.Scalar = index + run < s.count ? s[index + run] : " "
        let left = !isWhitespace(after) && (!isPunctuation(after) || isWhitespace(before) || isPunctuation(before))
        let right = !isWhitespace(before) && (!isPunctuation(before) || isWhitespace(after) || isPunctuation(after))
        guard s[index] == "_" else { return (left, right) }
        return (left && (!right || isPunctuation(before)), right && (!left || isPunctuation(after)))
    }

    private func closeBracket(
        _ s: [Unicode.Scalar], at index: Int, pieces: inout [Piece],
        opener: Int, firstActiveLinkOpener: inout Int, budget: inout InlineBudget
    ) -> Int {
        guard case let .bracket(bracket) = pieces[opener] else {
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
            destination = referenceDestination(s, labelStart: bracket.start, at: index, end: &end, fuel: &budget.lookahead)
        }
        guard let destination else {
            pieces[opener] = .inline(literal)
            pieces.append(.inline(.text("]")))
            return index + 1
        }
        guard let resolved = Self.resolveEmphasis(pieces[(opener + 1)...], budget: &budget) else { return end }
        let depth = 1 + (resolved.lazy.map(\.depth).max() ?? 0)
        guard !budget.exhausted, budget.wrap(depth: depth) else { return end }
        let children = Self.inlines(resolved[...])
        pieces.removeSubrange(opener...)
        if bracket.image {
            pieces.append(.inline(.image(src: destination.href, alt: children, title: destination.title), depth: depth))
        } else {
            pieces.append(.inline(.link(href: destination.href, title: destination.title, children), depth: depth))
            firstActiveLinkOpener = index + 1
        }
        return end
    }

    private func referenceDestination(
        _ s: [Unicode.Scalar], labelStart: Int, at index: Int, end: inout Int, fuel: inout Int
    ) -> (href: String, title: String?)? {
        let span = max(1, index - labelStart)
        guard fuel >= span else { return nil }
        fuel -= span
        var label = MDText.normalizedLabel(MDText.string(s[labelStart..<index]))
        if end < s.count, s[end] == "[", fuel > 0 {
            let scanLimit = min(s.count, end + 1 + min(1_000, fuel))
            if let close = s[(end + 1)..<scanLimit].firstIndex(of: "]") {
                fuel -= min(fuel, max(1, close - end))
                let explicit = MDText.normalizedLabel(MDText.string(s[(end + 1)..<close]))
                if !explicit.isEmpty { label = explicit }
                if references[label] != nil { end = close + 1 }
            } else {
                fuel -= min(fuel, max(1, scanLimit - end))
            }
        }
        return references[label].map { ($0.url, $0.title) }
    }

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

    private static func autolink(_ s: [Unicode.Scalar], at index: Int) -> (MDInline, Int)? {
        var end = index + 1
        while end < s.count, end - index < 2_048, s[end] != ">" {
            if s[end] == "<" || s[end] == " " || s[end].value < 0x20 { return nil }
            end += 1
        }
        guard end < s.count, s[end] == ">", end > index + 1 else { return nil }
        let content = MDText.string(s[(index + 1)..<end])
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

    private static func bareLink(_ s: [Unicode.Scalar], at index: Int) -> (MDInline, Int)? {
        let rest = MDText.string(s[index..<min(s.count, index + 8)]).lowercased()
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
        let text = MDText.string(s[index..<end])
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

    private static func resolveEmphasis(_ input: ArraySlice<Piece>, budget: inout InlineBudget) -> [Piece]? {
        var processed: [Piece] = []
        processed.reserveCapacity(input.count)
        scan: for index in input.indices {
            var piece = input[index]
            while case let .delimiter(closer) = piece, closer.canClose {
                var openerIndex: Int?
                var search = processed.count - 1
                while search >= 0 {
                    guard budget.emphasisWork > 0 else { budget.exhausted = true; return nil }
                    budget.emphasisWork -= 1
                    if case let .delimiter(opener) = processed[search], opener.character == closer.character, opener.canOpen {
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
                guard let openerIndex, case var .delimiter(opener) = processed[openerIndex] else { break }
                var remaining = closer
                let used = closer.character == "~" ? closer.count : (opener.count >= 2 && closer.count >= 2 ? 2 : 1)
                let range = (openerIndex + 1)..<processed.count
                // The work budget still includes the closer and the unprocessed suffix.
                let cost = processed.count - openerIndex + (input.endIndex - index)
                guard budget.emphasisWork >= cost else { budget.exhausted = true; return nil }
                budget.emphasisWork -= cost
                let depth = 1 + (processed[range].lazy.map(\.depth).max() ?? 0)
                guard budget.wrap(depth: depth) else { return nil }
                let inner = inlines(processed[range])
                let node: MDInline = closer.character == "~" ? .strike(inner) : (used == 2 ? .strong(inner) : .emphasis(inner))
                opener.count -= used
                remaining.count -= used
                processed.removeSubrange(openerIndex...)
                if opener.count > 0 { processed.append(.delimiter(opener)) }
                processed.append(.inline(node, depth: depth))
                guard remaining.count > 0 else { continue scan }
                piece = .delimiter(remaining)
            }
            processed.append(piece)
        }
        return processed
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
